import SwiftUI
import VibeCutCore

struct ExportSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var editor: Editor
    @AppStorage(Feature.advancedEncoding.key) private var advanced = Feature.advancedEncoding.defaultValue
    @AppStorage("export.format") private var format = Output.mp4.rawValue
    @State private var encoders: Set<String>?
    @State private var sources: [URL: MediaDetails] = [:]
    @State private var estimate: Int64?
    @State private var estimating = false
    @State private var comparing = false

    private var output: Output { Output(rawValue: format) ?? .mp4 }
    private var project: Project { editor.project }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding([.horizontal, .top], 20).padding(.bottom, 4)
            Form {
                Section {
                    Picker("Формат", selection: $format) {
                        Text("Видео MP4").tag(Output.mp4.rawValue)
                        Text("Аудио MP3").tag(Output.mp3.rawValue)
                        Text("Аудио WAV").tag(Output.wav.rawValue)
                    }
                    .pickerStyle(.segmented)
                }
                switch output {
                case .mp4:
                    presetSection
                    adviceSection
                    videoSection
                    if !project.encoding.lossless { Section("Звук") { bitrate } }
                case .mp3:
                    Section("Звук") { bitrate }
                case .wav:
                    Section { Text("PCM 16 бит, 48 кГц, стерео. Без сжатия.").foregroundStyle(.secondary) }
                }
                if let problem {
                    Section { Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Экспортировать…") {
                    dismiss()
                    // The save panel can't open while the sheet is still on screen.
                    let output = output
                    DispatchQueue.main.async { editor.export(output) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(problem != nil)
            }
            .padding(20)
        }
        .frame(width: 580, height: 740)
        .task {
            let tools = MediaTools()
            encoders = await Task.detached { try? tools.encoders() }.value
        }
        .task {
            for url in Set(project.clips.map(\.media.url) + project.layers.map(\.media.url)) {
                sources[url] = await MediaPreviews.shared.details(url)
            }
        }
        .task(id: estimateKey) { await updateEstimate() }
        .sheet(isPresented: $comparing) { ComparisonView(project: project, start: editor.playhead) }
    }

    // MARK: Header

    /// What will come out: frame, rate, codec, length and expected size, next to what went in.
    private var header: some View {
        let size = project.frameSize()
        let fps = project.outputFPS.formatted(.number.precision(.fractionLength(0...2)))
        let length = timecode(project.duration, fps: project.outputFPS)
        let settings = project.encoding
        let codec = settings.lossless ? "H.264 без потерь" : settings.codec.rawValue + (settings.hardware ? " (VideoToolbox)" : "")
        return VStack(alignment: .leading, spacing: 6) {
            Text("Экспорт").font(.title2.weight(.semibold))
            Text(output == .mp4 ? "\(size.width) × \(size.height) · \(fps) fps · \(codec) · \(length)"
                                : "Только звук · \(output.rawValue.uppercased()) · \(length)")
                .font(.callout.monospacedDigit())
            HStack(spacing: 6) {
                if estimating {
                    ProgressView().controlSize(.mini)
                    Text("Оцениваю размер…")
                } else if let estimate {
                    Image(systemName: "doc").foregroundStyle(.secondary)
                    Text("≈ " + Format.size(estimate) + " · " + Format.bitrate(Int(Double(estimate) * 8 / max(0.1, project.duration))))
                        .monospacedDigit()
                }
                if let input = sourceBytes, !estimating, estimate != nil {
                    Text("· исходники ≈ " + Format.size(input)).foregroundStyle(.secondary)
                }
            }
            .font(.callout)
            if output == .mp4 {
                Button { comparing = true } label: { Label("Сравнить фрагмент с оригиналом…", systemImage: "rectangle.split.2x1") }
                    .controlSize(.small)
                    .help("Кодирует 4 секунды от плейхеда с этими настройками и показывает рядом с исходником")
                    .disabled(project.clips.isEmpty || problem != nil)
            }
            if let estimate, let input = sourceBytes, output == .mp4, Double(estimate) > Double(input) * 1.15, !project.encoding.lossless {
                Label("Файл получится больше исходников, а качество выше исходного не станет. Попробуйте рекомендацию «Компактно».",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
    }

    // MARK: Preset

    private var presetSection: some View {
        let current = project.matchingPreset
        let untouched = project.canvas == .source && project.resolution == .source && project.fps == 0 && project.encoding == Encoding()
        return Section("Пресет") {
            Picker("Пресет", selection: Binding(get: { current?.rawValue ?? "" }, set: { value in
                guard let preset = Preset(rawValue: value) else { return }
                editor.edit("Пресет: \(preset.rawValue)") { $0.apply(preset) }
            })) {
                Text(untouched ? "По исходнику" : "Свои настройки").tag("")
                ForEach(Preset.allCases.filter { advanced || $0 != .lossless || current == .lossless }, id: \.self) {
                    Text($0.rawValue).tag($0.rawValue)
                }
            }
            Text(current?.summary ?? (untouched
                ? "Кадр, разрешение и FPS как у первого клипа, H.264 высокого качества. Пресет меняет и формат кадра."
                : "Настройки изменены вручную. Пресет меняет формат кадра, разрешение, FPS, качество и звук."))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    // MARK: Advice

    @ViewBuilder
    private var adviceSection: some View {
        Section {
            if project.clips.allSatisfy({ sources[$0.media.url] != nil }) {
                ForEach(ExportGoal.allCases, id: \.self) { goal in advice(goal) }
            } else {
                HStack { ProgressView().controlSize(.small); Text("Читаю исходники…").foregroundStyle(.secondary) }
            }
        } header: {
            Text("Рекомендации по исходникам")
        } footer: {
            Text("Учитывают разрешение, FPS и битрейт исходников. Формат кадра и монтаж не меняются.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func advice(_ goal: ExportGoal) -> some View {
        let next = project.recommended(goal, sources: sources, encoders: encoders)
        let applied = next.resolution == project.resolution && next.fps == project.fps && next.encoding == project.encoding
        return HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 3) {
                Text(goal.title).fontWeight(.medium)
                ForEach(reasons(for: next), id: \.self) { Text("• " + $0) }
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if applied {
                Label("Применено", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.callout)
            } else {
                Button("Применить") {
                    editor.edit("Рекомендация: \(goal.title)") { project in
                        project.resolution = next.resolution
                        project.fps = next.fps
                        project.encoding = next.encoding
                    }
                }
            }
        }
    }

    /// Why the recommendation differs from the current settings, in the user's terms.
    private func reasons(for next: Project) -> [String] {
        var lines: [String] = []
        let sharpest = sourceSize
        let from = project.frameSize(), to = next.frameSize()
        if from != to {
            let why = min(to.width, to.height) < min(from.width, from.height)
                ? "исходники \(sharpest), увеличение добавит вес, а не детали" : "сохранит детали исходников \(sharpest)"
            let target = next.resolution == .source ? "как в исходнике \(to.width)×\(to.height)" : "\(to.width)×\(to.height)"
            lines.append("Разрешение \(from.width)×\(from.height) → \(target): \(why)")
        } else if next.resolution != project.resolution, next.resolution == .source {
            lines.append("Разрешение «как в исходнике»: при смене первого клипа кадр не станет больше исходника")
        }
        if next.fps != project.fps { lines.append("FPS как у исходников: лишние кадры были бы копиями") }
        let level = QualityLevel.exact(next.encoding.quality, codec: next.encoding.codec)?.title.lowercased() ?? "CRF \(next.encoding.quality)"
        if next.encoding.codec != project.encoding.codec {
            lines.append("\(next.encoding.codec.rawValue), \(level): вид тот же, а файл обычно на 30–50% меньше, чем у H.264")
        } else {
            lines.append("\(next.encoding.codec.rawValue), качество «\(level)»")
        }
        if next.encoding.mono && !project.encoding.mono {
            lines.append("Моно: каналы в исходниках одинаковые, звук не изменится, а места нужно вдвое меньше")
        }
        if next.encoding.audioKbps != project.encoding.audioKbps {
            lines.append("Звук \(next.encoding.audioKbps) кбит/с: " + (next.encoding.audioKbps < project.encoding.audioKbps
                ? "больше исходного битрейта звук лучше не станет" : "не хуже исходников"))
        }
        if project.encoding.hardware || project.encoding.twoPass || project.encoding.lossless {
            lines.append("Программное кодирование по качеству: меньше файл при том же виде")
        }
        return lines
    }

    // MARK: Video

    @ViewBuilder
    private var videoSection: some View {
        let settings = project.encoding
        Section("Видео") {
            Picker("Формат кадра", selection: projectBinding(\.canvas, "Изменён формат кадра")) {
                ForEach(Canvas.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .help("«Как у клипа» повторяет пропорции первого клипа; вместе с разрешением «Как в исходнике» — его точный размер")
            Picker("Разрешение", selection: projectBinding(\.resolution, "Изменено разрешение")) {
                ForEach(Resolution.allCases, id: \.self) { Text(project.resolutionTitle($0)).tag($0) }
            }
            if let warning = upscaleWarning {
                Text(warning).font(.caption).foregroundStyle(.orange)
            }
            Picker("Частота кадров", selection: projectBinding(\.fps, "Изменён FPS")) {
                Text("Как у первого клипа (\(project.outputFPS.formatted(.number.precision(.fractionLength(0...2)))))").tag(0)
                ForEach([24, 25, 30, 50, 60], id: \.self) { Text("\($0) fps").tag($0) }
            }
            if advanced || settings.lossless {
                Toggle("Без потерь после обработки", isOn: encoding(\.lossless, "Изменён режим без потерь"))
            }
            if settings.lossless {
                Text("H.264 + ALAC. Без потерь на этапе кодирования, после эффектов и преобразования в YUV420 / стерео.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Picker("Кодек", selection: Binding(get: { settings.codec }, set: { codec in
                    // Keep the quality step: CRF scales differ between codecs.
                    let level = QualityLevel.nearest(settings.quality, codec: settings.codec)
                    editor.edit("Изменён кодек", rebuild: false) {
                        $0.encoding.codec = codec
                        $0.encoding.quality = level.crf(for: codec)
                        if codec != .h264 && codec != .hevc { $0.encoding.hardware = false }
                        if codec == .av1 { $0.encoding.twoPass = false }
                    }
                })) {
                    ForEach(Codec.allCases, id: \.self) { codec in
                        Text(codecTitle(codec)).tag(codec)
                    }
                }
                if settings.codec == .h264 || settings.codec == .hevc {
                    Toggle(isOn: Binding(get: { settings.hardware }, set: { useHardware in
                        editor.edit("Изменено аппаратное кодирование", rebuild: false) {
                            $0.encoding.hardware = useHardware
                            if useHardware { $0.encoding.twoPass = false }
                        }
                    })) {
                        Text("Аппаратное кодирование (VideoToolbox)")
                        Text("В несколько раз быстрее, но при том же качестве файл обычно больше.")
                    }
                }
                if (advanced || settings.twoPass) && !settings.hardware && settings.codec != .av1 {
                    Toggle("Два прохода с целевым размером", isOn: encoding(\.twoPass, "Изменено число проходов"))
                }
                if settings.twoPass {
                    NumberControl(label: "Целевой размер, МиБ", value: encoding(\.targetMiB, "Изменён целевой размер"),
                                  range: 0.01...1_000_000)
                    Text("Размер приблизительный и зависит от кодека и материала.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    quality(settings)
                }
            }
            if let hint = videoHint { Text(hint).font(.caption).foregroundStyle(.secondary) }
        }
    }

    @ViewBuilder
    private func quality(_ settings: Encoding) -> some View {
        let level = QualityLevel.exact(settings.quality, codec: settings.codec)
        Picker("Качество", selection: Binding(get: { level?.rawValue ?? -1 }, set: { value in
            guard let level = QualityLevel(rawValue: value) else { return }
            editor.edit("Изменено качество", rebuild: false) { $0.encoding.quality = level.crf(for: $0.encoding.codec) }
        })) {
            ForEach(QualityLevel.allCases, id: \.self) { level in
                Text("\(level.title) · CRF \(level.crf(for: settings.codec))").tag(level.rawValue)
            }
            if level == nil { Text("Своё · CRF \(settings.quality)").tag(-1) }
        }
        CRFSlider(codec: settings.codec, value: settings.quality) { crf in
            editor.edit("Изменено качество", rebuild: false) { $0.encoding.quality = crf }
        }
        Text((level?.detail ?? QualityLevel.nearest(settings.quality, codec: settings.codec).detail) + (settings.hardware
            ? " VideoToolbox не знает CRF: значение переводится в его шкалу качества."
            : " CRF — постоянное качество: меньше число — лучше картинка и больше файл; +6 примерно вдвое уменьшают размер."))
            .font(.caption).foregroundStyle(.secondary)
    }

    // MARK: Audio

    @ViewBuilder
    private var bitrate: some View {
        let current = project.encoding.audioKbps
        let audio = usedAudio
        let fakeStereo = !audio.isEmpty && audio.allSatisfy { $0.channels == 1 || $0.identicalChannels == true }
        Picker("Каналы", selection: encoding(\.mono, "Изменено число каналов")) {
            Text("Стерео").tag(false)
            Text("Моно").tag(true)
        }
        .pickerStyle(.segmented)
        if fakeStereo && !project.encoding.mono {
            HStack(alignment: .top) {
                Text("В исходниках левый и правый каналы одинаковые: это моно, записанное как стерео. "
                     + "В моно звук тот же, а места нужно вдвое меньше.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Сделать моно") {
                    editor.edit("Звук в моно", rebuild: false) { project in
                        project.encoding.mono = true
                        // Half the bits carry the same single channel.
                        let half = max(96, project.encoding.audioKbps / 2)
                        project.encoding.audioKbps = Project.audioBitrates.first { $0 >= half } ?? 128
                    }
                }
            }
        } else if project.encoding.mono && !fakeStereo && !audio.isEmpty {
            Text("В исходниках настоящее стерео: при сведении в моно пропадёт разница между левым и правым каналом.")
                .font(.caption).foregroundStyle(.orange)
        }
        Picker("Битрейт AAC / MP3", selection: encoding(\.audioKbps, "Изменён битрейт аудио")) {
            ForEach(Project.audioBitrates, id: \.self) { Text("\($0) кбит/с").tag($0) }
            if !Project.audioBitrates.contains(current) { Text("\(current) кбит/с").tag(current) }
        }
        if !audio.isEmpty {
            let names = Array(Set(audio.map(Format.audioShort))).sorted()
            Text("В исходниках: " + names.joined(separator: ", ") + ". Битрейт выше исходного звук не улучшит.")
                .font(.caption).foregroundStyle(.secondary)
            if let peak = audio.compactMap(\.bitrate).max() {
                // The smallest offered bitrate that keeps the best source, capped at 320.
                let match = Project.audioBitrates.first { $0 * 1000 >= peak } ?? Project.audioBitrates.last!
                if match != current {
                    Button("Как в исходнике: \(match) кбит/с") {
                        editor.edit("Изменён битрейт аудио", rebuild: false) { $0.encoding.audioKbps = match }
                    }
                }
            }
        }
    }

    // MARK: Sources

    /// Audio streams that are heard in the edit, with their source details.
    private var usedAudio: [MediaDetails.Audio] {
        let clips = project.clips.flatMap { clip in
            clip.audio.enumerated().filter { !$0.element.muted && $0.element.volume > 0 }.compactMap { track in
                sources[clip.media.url]?.audio.first { $0.id == track.offset }
            }
        }
        let layers = project.layers.filter { !$0.mix.muted && $0.mix.volume > 0 }.compactMap { layer in
            sources[layer.media.url]?.audio.first { $0.id == layer.stream }
        }
        return clips + layers
    }

    private var videoHint: String? {
        let videos = Set(project.clips.compactMap { sources[$0.media.url]?.video.first }.map { video in
            [video.codec.uppercased(), video.width.flatMap { w in video.height.map { "\(w)×\($0)" } }, video.bitrate.map(Format.bitrate)]
                .compactMap { $0 }.joined(separator: " ")
        })
        return videos.isEmpty ? nil : "В исходниках: " + videos.sorted().joined(separator: ", ") + "."
    }

    /// The largest cropped source picture, as "1280×720".
    private var sourceSize: String {
        let sizes = project.clips.map { clip in
            ((clip.media.width ?? 0) - clip.crop.left - clip.crop.right, (clip.media.height ?? 0) - clip.crop.top - clip.crop.bottom)
        }
        guard let largest = sizes.max(by: { $0.0 * $0.1 < $1.0 * $1.1 }) else { return "—" }
        return "\(largest.0)×\(largest.1)"
    }

    private var upscaleWarning: String? {
        let frame = project.frameSize()
        guard let edge = project.sharpestSourceEdge, Double(min(frame.width, frame.height)) > Double(edge) * 1.05 else { return nil }
        return "Больше исходников (\(sourceSize)): картинка будет растянута, файл тяжелее, а деталей не прибавится. "
            + "Выберите «Как в исходнике»."
    }

    /// Bytes of the source material the edit actually uses, prorated by the used length of each file.
    private var sourceBytes: Int64? {
        var total = 0.0
        for clip in project.clips {
            guard let size = sources[clip.media.url]?.size, clip.media.duration > 0 else { return nil }
            total += Double(size) * clip.sourceDuration / clip.media.duration
        }
        for layer in project.layers {
            guard let size = sources[layer.media.url]?.size, layer.media.duration > 0 else { return nil }
            total += Double(size) * min(layer.length, project.duration) / layer.media.duration
        }
        return total > 0 ? Int64(total) : nil
    }

    // MARK: Estimate

    private var estimateKey: String {
        let project = project
        return "\(format)|\(project.encoding)|\(project.resolution)|\(project.fps)|\(project.canvas)|\(project.duration)|"
            + project.clips.map { "\($0.id)\($0.crop)\($0.speed)" }.joined()
    }

    /// Re-encodes a few seconds of the edit with the current settings; restarts whenever they change.
    private func updateEstimate() async {
        estimating = true
        estimate = nil
        do {
            try await Task.sleep(for: .milliseconds(500))
            let snapshot = project
            let output = output
            let tools = MediaTools()
            let task = Task.detached(priority: .utility) { try tools.estimateSize(snapshot, as: output) }
            let bytes = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            estimate = bytes > 0 ? bytes : nil
            estimating = false
        } catch {
            if !Task.isCancelled { estimating = false }
        }
    }

    // MARK: Helpers

    private func codecTitle(_ codec: Codec) -> String {
        let note: String
        switch codec {
        case .h264: note = "играет везде"
        case .hevc: note = "меньше файл, iPhone, Mac, YouTube"
        case .vp9: note = "для веба"
        case .av1: note = "самый компактный, медленный"
        }
        let missing = encoders.map { !$0.contains(MediaTools.encoder(for: codec, hardware: false)) } ?? false
        return codec.rawValue + " — " + (missing ? "нет в FFmpeg" : note)
    }

    private func available(_ encoder: String) -> Bool { encoders?.contains(encoder) ?? true }

    /// What would make FFmpeg fail before it starts, so the user can pick something else.
    private var problem: String? {
        let settings = project.encoding
        switch output {
        case .mp4:
            let video = settings.lossless ? "libx264" : MediaTools.encoder(for: settings.codec, hardware: settings.hardware)
            if !available(video) { return "В этой сборке FFmpeg нет кодировщика \(video). Выберите другой кодек." }
            if !available(settings.lossless ? "alac" : "aac") { return "В этой сборке FFmpeg нет аудиокодировщика AAC." }
        case .mp3:
            if !available("libmp3lame") { return "В этой сборке FFmpeg нет libmp3lame. Экспортируйте в WAV." }
        case .wav:
            break
        }
        return nil
    }

    private func projectBinding<T>(_ key: WritableKeyPath<Project, T>, _ title: String) -> Binding<T> {
        Binding(get: { editor.project[keyPath: key] }, set: { value in editor.edit(title) { $0[keyPath: key] = value } })
    }

    private func encoding<T>(_ key: WritableKeyPath<Encoding, T>, _ title: String) -> Binding<T> {
        Binding(get: { editor.project.encoding[keyPath: key] }, set: { value in
            editor.edit(title, rebuild: false) { $0.encoding[keyPath: key] = value }
        })
    }
}

/// Any CRF in the useful range, one step at a time; commits on release so the size estimate restarts once.
private struct CRFSlider: View {
    let codec: Codec
    let value: Int
    let commit: (Int) -> Void
    @State private var draft: Double?

    var body: some View {
        let range = QualityLevel.range(for: codec)
        let shown = Int((draft ?? Double(value)).rounded())
        let level = QualityLevel.exact(shown, codec: codec)
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text("CRF \(shown)").monospacedDigit().fontWeight(.medium)
                Text("· " + (level?.title ?? "≈ " + QualityLevel.nearest(shown, codec: codec).title).lowercased())
                    .foregroundStyle(.secondary)
            }
            Slider(value: Binding(get: { draft ?? Double(min(max(value, range.lowerBound), range.upperBound)) },
                                  set: { draft = $0.rounded() }),
                   in: Double(range.lowerBound)...Double(range.upperBound), step: 1) {
                Text("CRF")
            } minimumValueLabel: {
                Text("Лучше").font(.caption)
            } maximumValueLabel: {
                Text("Меньше файл").font(.caption)
            } onEditingChanged: { editing in
                guard !editing, let draft else { return }
                self.draft = nil
                commit(Int(draft))
            }
            .labelsHidden()
        }
    }
}
