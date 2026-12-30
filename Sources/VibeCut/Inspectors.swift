import SwiftUI
import VibeCutCore

struct ClipInspector: View {
    @ObservedObject var editor: Editor
    let clip: Clip

    var body: some View {
        Form {
            Section("Клип") {
                Text(clip.media.url.lastPathComponent)
                    .fontWeight(.semibold)
                    .lineLimit(2)
                    .help(clip.media.url.path)
                Text("\(clip.media.width ?? 0) × \(clip.media.height ?? 0) · \(clip.media.frameTimes.count) кадров")
                    .foregroundStyle(.secondary).font(.caption)
                HStack {
                    Button { editor.moveClip(clip.id, by: -1) } label: { Label("Влево", systemImage: "arrow.left") }
                        .disabled(editor.project.clips.first?.id == clip.id)
                    Button { editor.moveClip(clip.id, by: 1) } label: { Label("Вправо", systemImage: "arrow.right") }
                        .disabled(editor.project.clips.last?.id == clip.id)
                    Spacer()
                    Button(role: .destructive) { editor.removeClip(clip.id) } label: { Image(systemName: "trash") }
                        .help("Удалить клип из проекта")
                }
            }
            Section("Обрезка по кадрам") {
                IntegerControl(label: "Первый кадр", value: Binding(get: { clip.inFrame + 1 }, set: {
                    editor.change(clip.id, \.inFrame, $0 - 1, title: "Изменён первый кадр")
                }), range: 1...clip.outFrame)
                IntegerControl(label: "Последний кадр", value: bind(\.outFrame, "Изменён последний кадр"),
                               range: (clip.inFrame + 1)...clip.media.frameTimes.count)
                Picker("Скорость", selection: bind(\.speed, "Изменена скорость")) {
                    ForEach([0.5, 0.75, 1, 1.25, 1.5, 2, 2.5, 3, 3.5, 4], id: \.self) { speed in
                        Text("\(speed.formatted())×").tag(speed)
                    }
                    if ![0.5, 0.75, 1, 1.25, 1.5, 2, 2.5, 3, 3.5, 4].contains(clip.speed) {
                        Text("\(clip.speed.formatted())×").tag(clip.speed)
                    }
                }
            }
            Section("Изображение") {
                Picker("Поворот", selection: bind(\.rotation, "Поворот клипа")) {
                    ForEach(Rotation.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                Picker("Стабилизация", selection: bind(\.stabilization, "Изменена стабилизация")) {
                    ForEach(Stabilization.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                crop("Кроп слева, px", \.crop.left, max: (clip.media.width ?? 2) - clip.crop.right - 2)
                crop("Кроп справа, px", \.crop.right, max: (clip.media.width ?? 2) - clip.crop.left - 2)
                crop("Кроп сверху, px", \.crop.top, max: (clip.media.height ?? 2) - clip.crop.bottom - 2)
                crop("Кроп снизу, px", \.crop.bottom, max: (clip.media.height ?? 2) - clip.crop.top - 2)
                NumberControl(label: "Появление видео, с", value: bind(\.videoFadeIn, "Fade in видео"), range: 0...1_000_000)
                NumberControl(label: "Затухание видео, с", value: bind(\.videoFadeOut, "Fade out видео"), range: 0...1_000_000)
            }
            Section("Звук клипа") {
                if clip.media.audio.isEmpty {
                    Text("В исходнике нет звука.").foregroundStyle(.secondary)
                }
                ForEach(clip.media.audio) { track in
                    if clip.audio.indices.contains(track.id) {
                        MixControls(title: track.name, mix: Binding(get: { clip.audio[track.id] }, set: {
                            editor.clipTrack(clip.id, index: track.id, mix: $0)
                        }))
                    }
                }
                if !clip.media.audio.isEmpty {
                    NumberControl(label: "Появление, с", value: bind(\.audioFadeIn, "Fade in звука клипа"), range: 0...1_000_000)
                    NumberControl(label: "Затухание, с", value: bind(\.audioFadeOut, "Fade out звука клипа"), range: 0...1_000_000)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func bind<T>(_ key: WritableKeyPath<Clip, T>, _ title: String) -> Binding<T> {
        Binding(get: { clip[keyPath: key] }, set: { editor.change(clip.id, key, $0, title: title) })
    }

    private func crop(_ label: String, _ key: WritableKeyPath<Clip, Int>, max: Int) -> some View {
        IntegerControl(label: label, value: bind(key, "Кроп клипа"), range: 0...max)
    }
}

struct AudioInspector: View {
    @ObservedObject var editor: Editor
    let layer: AudioLayer

    var body: some View {
        Form {
            Section("Наложенный звук") {
                Text(layer.media.url.lastPathComponent).fontWeight(.semibold).help(layer.media.url.path)
                if layer.media.audio.count > 1 {
                    Picker("Поток", selection: bind(\.stream, "Изменён аудиопоток")) {
                        ForEach(layer.media.audio) { Text($0.name).tag($0.id) }
                    }
                }
                NumberControl(label: "Начало на таймлайне, с", value: bind(\.offset, "Сдвинута дорожка"), range: 0...1_000_000)
                MixControls(title: "Аудиодорожка", mix: bind(\.mix, "Настроен наложенный звук"))
                NumberControl(label: "Появление, с", value: bind(\.fadeIn, "Fade in дорожки"), range: 0...1_000_000)
                NumberControl(label: "Затухание, с", value: bind(\.fadeOut, "Fade out дорожки"), range: 0...1_000_000)
                Button("Удалить дорожку", role: .destructive) {
                    editor.edit("Удалена аудиодорожка") { $0.layers.removeAll { $0.id == layer.id } }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func bind<T>(_ key: WritableKeyPath<AudioLayer, T>, _ title: String) -> Binding<T> {
        Binding(get: { layer[keyPath: key] }, set: { editor.change(layer.id, key, $0, title: title) })
    }
}

struct ProjectInspector: View {
    @ObservedObject var editor: Editor

    var body: some View {
        Form {
            Section("Кадр проекта") {
                Picker("Соотношение", selection: bind(\.canvas, "Изменён формат кадра")) {
                    ForEach(Canvas.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                Picker("Разрешение", selection: bind(\.resolution, "Изменено разрешение")) {
                    ForEach(Resolution.allCases, id: \.self) { resolution in
                        let size = editor.project.canvas.size(resolution)
                        Text("\(size.width) × \(size.height)").tag(resolution)
                    }
                }
                Picker("FPS", selection: bind(\.fps, "Изменён FPS")) {
                    Text("Как у первого клипа").tag(0)
                    ForEach([24, 25, 30, 50, 60], id: \.self) { Text("\($0)").tag($0) }
                }
                Picker("Масштабирование", selection: bind(\.scaling, "Изменён алгоритм масштабирования")) {
                    ForEach(Scaling.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
            }
            Section("Логотип") {
                if let logo = editor.project.logo {
                    Text(logo.url.lastPathComponent).lineLimit(1).help(logo.url.path)
                    Picker("Позиция", selection: Binding(get: { logo.position }, set: { value in
                        editor.edit("Перемещён логотип") { $0.logo?.position = value }
                    })) {
                        ForEach(LogoPosition.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    Button("Удалить логотип", role: .destructive) { editor.edit("Удалён логотип") { $0.logo = nil } }
                }
                Button(editor.project.logo == nil ? "Добавить PNG…" : "Заменить PNG…", action: editor.chooseLogo)
            }
            Section("Сжатие и экспорт") {
                Menu("Применить пресет") {
                    ForEach(Preset.allCases, id: \.self) { preset in
                        Button(preset.rawValue) { editor.edit("Пресет: \(preset.rawValue)") { $0.apply(preset) } }
                    }
                }
                Toggle("Без потерь после обработки", isOn: encoding(\.lossless, "Изменён режим без потерь"))
                if editor.project.encoding.lossless {
                    Text("H.264 + ALAC. Без потерь на этапе кодирования, после эффектов и преобразования в YUV420 / стерео.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    lossyControls
                }
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private var lossyControls: some View {
        let settings = editor.project.encoding
        let hardwareSupported = settings.codec == .h264 || settings.codec == .hevc
        Picker("Кодек видео", selection: Binding(get: { settings.codec }, set: { codec in
            editor.edit("Изменён кодек", rebuild: false) {
                $0.encoding.codec = codec
                if codec != .h264 && codec != .hevc { $0.encoding.hardware = false }
                if codec == .av1 { $0.encoding.twoPass = false }
            }
        })) {
            ForEach(Codec.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
        if hardwareSupported {
            Toggle("VideoToolbox", isOn: Binding(get: { settings.hardware }, set: { useHardware in
                editor.edit("Изменено аппаратное кодирование", rebuild: false) {
                    $0.encoding.hardware = useHardware
                    if useHardware { $0.encoding.twoPass = false }
                }
            }))
        }
        if !settings.hardware && settings.codec != .av1 {
            Toggle("Два прохода", isOn: encoding(\.twoPass, "Изменено число проходов"))
        }
        if settings.twoPass {
            NumberControl(label: "Целевой размер, МиБ", value: encoding(\.targetMiB, "Изменён целевой размер"),
                          range: 0.01...1_000_000)
            Text("Размер приблизительный и зависит от кодека и материала.")
                .font(.caption).foregroundStyle(.secondary)
        } else {
            IntegerControl(label: "Сжатие видео", value: encoding(\.quality, "Изменено сжатие видео"), range: 0...51)
            Text("Меньше число — выше качество и больше файл.")
                .font(.caption).foregroundStyle(.secondary)
        }
        IntegerControl(label: "Аудио, кбит/с", value: encoding(\.audioKbps, "Изменён битрейт аудио"),
                       range: 32...320, step: 16)
    }

    private func bind<T>(_ key: WritableKeyPath<Project, T>, _ title: String) -> Binding<T> {
        Binding(get: { editor.project[keyPath: key] }, set: { value in
            editor.edit(title) { $0[keyPath: key] = value }
        })
    }

    private func encoding<T>(_ key: WritableKeyPath<Encoding, T>, _ title: String) -> Binding<T> {
        Binding(get: { editor.project.encoding[keyPath: key] }, set: { value in
            editor.edit(title, rebuild: false) { $0.encoding[keyPath: key] = value }
        })
    }
}

private struct MixControls: View {
    let title: String
    @Binding var mix: TrackMix

    var body: some View {
        Toggle(title + " · Mute", isOn: $mix.muted)
        IntegerControl(label: "Громкость, %", value: Binding(get: { Int((mix.volume * 100).rounded()) }, set: {
            mix.volume = Double($0) / 100
        }), range: 0...200, step: 5)
        .disabled(mix.muted)
    }
}

private struct IntegerControl: View {
    let label: String
    @Binding var value: Int
    let range: ClosedRange<Int>
    var step = 1

    var body: some View {
        LabeledContent(label) {
            TextField(label, value: Binding(get: { value }, set: { value = min(range.upperBound, max(range.lowerBound, $0)) }),
                      format: .number.grouping(.never))
                .labelsHidden().multilineTextAlignment(.trailing).monospacedDigit()
                .frame(width: 72)
            Stepper(label, value: $value, in: range, step: step)
                .labelsHidden()
        }
    }
}

private struct NumberControl: View {
    let label: String
    @Binding var value: Double
    let range: ClosedRange<Double>

    var body: some View {
        LabeledContent(label) {
            TextField(label, value: Binding(get: { value }, set: {
                if $0.isFinite { value = min(range.upperBound, max(range.lowerBound, $0)) }
            }), format: .number.grouping(.never).precision(.fractionLength(0...3)))
            .labelsHidden().multilineTextAlignment(.trailing).monospacedDigit()
            .frame(width: 90)
        }
    }
}
