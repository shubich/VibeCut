import SwiftUI
import VibeCutCore

struct ExportSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var editor: Editor
    @AppStorage(Feature.advancedEncoding.key) private var advanced = Feature.advancedEncoding.defaultValue
    @AppStorage("export.format") private var format = Output.mp4.rawValue
    @State private var encoders: Set<String>?
    @State private var sources: [URL: MediaDetails] = [:]

    private static let qualities = [(16, "Максимальное"), (18, "Высокое"), (21, "Хорошее"), (26, "Среднее"), (30, "Низкое")]
    private static let bitrates = [64, 96, 128, 160, 192, 256, 320]

    var body: some View {
        let output = Output(rawValue: format) ?? .mp4
        let project = editor.project
        let size = project.canvas.size(project.resolution)
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Экспорт").font(.title2.weight(.semibold))
                Text(output == .mp4
                     ? "\(size.width) × \(size.height) · \(project.outputFPS.formatted(.number.precision(.fractionLength(0...2)))) fps · "
                        + timecode(project.duration, fps: project.outputFPS)
                     : "Только звук · " + timecode(project.duration, fps: project.outputFPS))
                    .font(.callout).foregroundStyle(.secondary).monospacedDigit()
            }
            .padding([.horizontal, .top], 20)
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
                case .mp4: video
                case .mp3:
                    Section("Звук") { bitrate }
                case .wav:
                    Section { Text("PCM 16 бит, 48 кГц, стерео. Без сжатия.").foregroundStyle(.secondary) }
                }
                if let problem = problem(output) {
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
                    DispatchQueue.main.async { editor.export(output) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(problem(output) != nil)
            }
            .padding(20)
        }
        .frame(width: 520, height: 660)
        .task {
            let tools = MediaTools()
            encoders = await Task.detached { try? tools.encoders() }.value
        }
        .task {
            for url in Set(editor.project.clips.map(\.media.url) + editor.project.layers.map(\.media.url)) {
                sources[url] = await MediaPreviews.shared.details(url)
            }
        }
    }

    @ViewBuilder
    private var video: some View {
        let settings = editor.project.encoding
        Section("Видео") {
            Menu("Пресет") {
                ForEach(Preset.allCases.filter { advanced || $0 != .lossless }, id: \.self) { preset in
                    Button(preset.rawValue) { editor.edit("Пресет: \(preset.rawValue)") { $0.apply(preset) } }
                }
            }
            .help("Меняет формат кадра, разрешение, частоту кадров и сжатие")
            if advanced || settings.lossless {
                Toggle("Без потерь после обработки", isOn: encoding(\.lossless, "Изменён режим без потерь"))
            }
            if settings.lossless {
                Text("H.264 + ALAC. Без потерь на этапе кодирования, после эффектов и преобразования в YUV420 / стерео.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Picker("Кодек", selection: Binding(get: { settings.codec }, set: { codec in
                    editor.edit("Изменён кодек", rebuild: false) {
                        $0.encoding.codec = codec
                        if codec != .h264 && codec != .hevc { $0.encoding.hardware = false }
                        if codec == .av1 { $0.encoding.twoPass = false }
                    }
                })) {
                    ForEach(Codec.allCases, id: \.self) { codec in
                        Text(available(MediaTools.encoder(for: codec, hardware: false)) ? codec.rawValue : codec.rawValue + " (нет в FFmpeg)")
                            .tag(codec)
                    }
                }
                if settings.codec == .h264 || settings.codec == .hevc {
                    Toggle("Аппаратное кодирование (VideoToolbox)", isOn: Binding(get: { settings.hardware }, set: { useHardware in
                        editor.edit("Изменено аппаратное кодирование", rebuild: false) {
                            $0.encoding.hardware = useHardware
                            if useHardware { $0.encoding.twoPass = false }
                        }
                    }))
                    .help("Быстрее и меньше нагружает процессор, но файл обычно больше при том же качестве")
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
                    Picker("Качество", selection: encoding(\.quality, "Изменено качество")) {
                        ForEach(Self.qualities, id: \.0) { Text($0.1).tag($0.0) }
                        if !Self.qualities.contains(where: { $0.0 == settings.quality }) {
                            Text("Своё (CRF \(settings.quality))").tag(settings.quality)
                        }
                    }
                    if advanced {
                        IntegerControl(label: "CRF", value: encoding(\.quality, "Изменено сжатие видео"), range: 0...51)
                        Text("Меньше число — выше качество и больше файл.").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if let hint = videoHint { Text(hint).font(.caption).foregroundStyle(.secondary) }
        }
        if !settings.lossless {
            Section("Звук") { bitrate }
        }
    }

    @ViewBuilder
    private var bitrate: some View {
        let current = editor.project.encoding.audioKbps
        Picker("Битрейт AAC / MP3", selection: encoding(\.audioKbps, "Изменён битрейт аудио")) {
            ForEach(Self.bitrates, id: \.self) { Text("\($0) кбит/с").tag($0) }
            if !Self.bitrates.contains(current) { Text("\(current) кбит/с").tag(current) }
        }
        let audio = usedAudio
        if !audio.isEmpty {
            let names = Array(Set(audio.map(Format.audioShort))).sorted()
            Text("В исходниках: " + names.joined(separator: ", ") + ". Битрейт выше исходного звук не улучшит.")
                .font(.caption).foregroundStyle(.secondary)
            if let peak = audio.compactMap(\.bitrate).max() {
                // The smallest offered bitrate that keeps the best source, capped at 320.
                let match = Self.bitrates.first { $0 * 1000 >= peak } ?? Self.bitrates.last!
                if match != current {
                    Button("Как в исходнике: \(match) кбит/с") {
                        editor.edit("Изменён битрейт аудио", rebuild: false) { $0.encoding.audioKbps = match }
                    }
                }
            }
        }
    }

    /// Audio streams that are heard in the edit, with their source details.
    private var usedAudio: [MediaDetails.Audio] {
        let project = editor.project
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
        let videos = Set(editor.project.clips.compactMap { sources[$0.media.url]?.video.first }.map { video in
            [video.codec.uppercased(), video.width.flatMap { w in video.height.map { "\(w)×\($0)" } }, video.bitrate.map(Format.bitrate)]
                .compactMap { $0 }.joined(separator: " ")
        })
        return videos.isEmpty ? nil : "В исходниках: " + videos.sorted().joined(separator: ", ") + "."
    }

    private func available(_ encoder: String) -> Bool { encoders?.contains(encoder) ?? true }

    /// What would make FFmpeg fail before it starts, so the user can pick something else.
    private func problem(_ output: Output) -> String? {
        let settings = editor.project.encoding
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

    private func encoding<T>(_ key: WritableKeyPath<Encoding, T>, _ title: String) -> Binding<T> {
        Binding(get: { editor.project.encoding[keyPath: key] }, set: { value in
            editor.edit(title, rebuild: false) { $0.encoding[keyPath: key] = value }
        })
    }
}
