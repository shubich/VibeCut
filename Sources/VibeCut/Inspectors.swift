import AppKit
import SwiftUI
import VibeCutCore

/// Shows the selected clip or sound; with nothing selected, or on the second tab, the project.
struct InspectorView: View {
    @ObservedObject var editor: Editor

    private var showProject: Bool { editor.inspectingProject || !editor.hasSelection }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Инспектор", selection: Binding(get: { showProject }, set: { project in
                if project { editor.inspectingProject = true } else { editor.inspectSelection() }
            })) {
                Text(editor.layer != nil ? "Аудио" : "Клип").tag(false)
                Text("Проект").tag(true)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .padding(10)
            Divider()
            // A fixed frame keeps the split from jumping when the inspector content changes.
            Color.clear.overlay(alignment: .topLeading) { content }
        }
        .background(.background)
    }

    @ViewBuilder
    private var content: some View {
        if !showProject, let layer = editor.layer {
            AudioInspector(editor: editor, layer: layer).id(layer.id)
        } else if !showProject, let clip = editor.clip {
            ClipInspector(editor: editor, clip: clip).id(clip.id)
        } else {
            ProjectInspector(editor: editor)
        }
    }
}

struct ClipInspector: View {
    @ObservedObject var editor: Editor
    @AppStorage(Feature.stabilization.key) private var stabilization = Feature.stabilization.defaultValue
    let clip: Clip

    private static let speeds = [0.5, 0.75, 1, 1.25, 1.5, 2, 2.5, 3, 3.5, 4]

    var body: some View {
        let fps = editor.project.outputFPS
        Form {
            Section {
                ItemHeader(url: clip.media.url, detail: "\(clip.media.width ?? 0) × \(clip.media.height ?? 0) · "
                    + "\((clip.media.fps ?? 0).formatted(.number.precision(.fractionLength(0...2)))) fps · "
                    + "\(clip.media.frameTimes.count) кадров")
                LabeledContent("На таймлайне") {
                    Text(timecode(editor.project.timelineDuration(of: clip), fps: fps)).monospacedDigit()
                }
            }
            SourceInfo(url: clip.media.url,
                       usedAudio: Set(clip.audio.enumerated().filter { !$0.element.muted }.map(\.offset)))
            Section("Обрезка") {
                IntegerControl(label: "Первый кадр", value: Binding(get: { clip.inFrame + 1 }, set: {
                    editor.change(clip.id, \.inFrame, $0 - 1, title: "Изменён первый кадр")
                }), range: 1...clip.outFrame)
                IntegerControl(label: "Последний кадр", value: bind(\.outFrame, "Изменён последний кадр"),
                               range: (clip.inFrame + 1)...clip.media.frameTimes.count)
                if clip.inFrame != 0 || clip.outFrame != clip.media.frameTimes.count {
                    Button("Вернуть исходную длину") {
                        editor.trimClip(clip.id, in: 0, out: clip.media.frameTimes.count)
                    }
                }
            }
            Section("Скорость") {
                Picker("Скорость", selection: bind(\.speed, "Изменена скорость")) {
                    ForEach(Self.speeds, id: \.self) { Text("\($0.formatted())×").tag($0) }
                    if !Self.speeds.contains(clip.speed) { Text("\(clip.speed.formatted())×").tag(clip.speed) }
                }
                Text("Высота тона сохраняется.").font(.caption).foregroundStyle(.secondary)
            }
            Section("Изображение") {
                Picker("Поворот", selection: bind(\.rotation, "Поворот клипа")) {
                    ForEach(Rotation.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                if stabilization || clip.stabilization != .none {
                    Picker("Стабилизация", selection: bind(\.stabilization, "Изменена стабилизация")) {
                        ForEach(Stabilization.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                }
                LabeledContent("Кроп") {
                    Text(clip.crop == Crop() ? "нет" : CropOverlay.describe(clip.crop, of: clip)).monospacedDigit()
                }
                HStack {
                    Button(editor.cropping ? "Готово" : "Кадрировать в просмотре") {
                        editor.cropping ? editor.endCrop() : editor.beginCrop()
                    }
                    .help("Двигайте рамку и её края прямо на кадре (⇧C)")
                    if clip.crop != Crop() {
                        Button("Сбросить") { editor.setCrop(Crop()) }
                    }
                }
                DisclosureGroup("Точные значения, px") {
                    crop("Слева", \.crop.left, max: (clip.media.width ?? 2) - clip.crop.right - 2)
                    crop("Справа", \.crop.right, max: (clip.media.width ?? 2) - clip.crop.left - 2)
                    crop("Сверху", \.crop.top, max: (clip.media.height ?? 2) - clip.crop.bottom - 2)
                    crop("Снизу", \.crop.bottom, max: (clip.media.height ?? 2) - clip.crop.top - 2)
                }
                fade("Появление", \.videoFadeIn, "Fade in видео")
                fade("Затухание", \.videoFadeOut, "Fade out видео")
            }
            Section("Звук") {
                if clip.media.audio.isEmpty {
                    Text("В исходнике нет звука.").foregroundStyle(.secondary)
                }
                ForEach(clip.media.audio) { track in
                    if clip.audio.indices.contains(track.id) {
                        MixControls(title: track.name, mix: clip.audio[track.id]) {
                            editor.clipTrack(clip.id, index: track.id, mix: $0)
                        }
                    }
                }
                if !clip.media.audio.isEmpty {
                    fade("Появление звука", \.audioFadeIn, "Fade in звука клипа")
                    fade("Затухание звука", \.audioFadeOut, "Fade out звука клипа")
                }
            }
            Section {
                HStack {
                    Button { editor.moveClip(clip.id, by: -1) } label: { Label("Влево", systemImage: "arrow.left") }
                        .disabled(editor.project.clips.first?.id == clip.id)
                    Button { editor.moveClip(clip.id, by: 1) } label: { Label("Вправо", systemImage: "arrow.right") }
                        .disabled(editor.project.clips.last?.id == clip.id)
                    Spacer()
                    Button(role: .destructive) { editor.removeClip(clip.id) } label: { Label("Удалить", systemImage: "trash") }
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

    private func fade(_ label: String, _ key: WritableKeyPath<Clip, Double>, _ title: String) -> some View {
        CommitSlider(label: label, value: clip[keyPath: key], range: 0...max(0.1, min(5, clip.duration)),
                     format: seconds) { editor.change(clip.id, key, $0, title: title) }
    }
}

struct AudioInspector: View {
    @ObservedObject var editor: Editor
    let layer: AudioLayer

    var body: some View {
        let fps = editor.project.outputFPS
        Form {
            Section {
                ItemHeader(url: layer.media.url, detail: "Длительность файла " + timecode(layer.media.duration, fps: fps))
                if layer.media.audio.count > 1 {
                    Picker("Поток", selection: bind(\.stream, "Изменён аудиопоток")) {
                        ForEach(layer.media.audio) { Text($0.name).tag($0.id) }
                    }
                }
            }
            SourceInfo(url: layer.media.url, usedAudio: [layer.stream])
            Section("Положение") {
                NumberControl(label: "Начало на таймлайне, с", value: bind(\.offset, "Сдвинута дорожка"), range: 0...1_000_000)
                Button("Начать с плейхеда") { editor.change(layer.id, \.offset, editor.playhead, title: "Сдвинута дорожка") }
                NumberControl(label: "Начало в файле, с", value: Binding(get: { layer.trimStart }, set: {
                    editor.change(layer.id, \.trimStart, min($0, layer.trimEnd - 0.05), title: "Обрезка аудиодорожки")
                }), range: 0...layer.media.duration)
                NumberControl(label: "Конец в файле, с", value: Binding(get: { layer.trimEnd }, set: {
                    editor.change(layer.id, \.trimEnd, max($0, layer.trimStart + 0.05), title: "Обрезка аудиодорожки")
                }), range: 0...layer.media.duration)
                if layer.trimStart > 0 || layer.trimEnd < layer.media.duration {
                    Button("Вернуть исходную длину") {
                        editor.placeLayer(layer.id, offset: layer.offset, trimStart: 0, trimEnd: layer.media.duration,
                                          title: "Сброшена обрезка дорожки")
                    }
                }
            }
            Section("Звук") {
                MixControls(title: "Дорожка", mix: layer.mix) { editor.change(layer.id, \.mix, $0, title: "Настроен наложенный звук") }
                fade("Появление", \.fadeIn, "Fade in дорожки")
                fade("Затухание", \.fadeOut, "Fade out дорожки")
            }
            Section {
                Button(role: .destructive) { editor.removeLayer(layer.id) } label: { Label("Удалить дорожку", systemImage: "trash") }
            }
        }
        .formStyle(.grouped)
    }

    private func bind<T>(_ key: WritableKeyPath<AudioLayer, T>, _ title: String) -> Binding<T> {
        Binding(get: { layer[keyPath: key] }, set: { editor.change(layer.id, key, $0, title: title) })
    }

    private func fade(_ label: String, _ key: WritableKeyPath<AudioLayer, Double>, _ title: String) -> some View {
        CommitSlider(label: label, value: layer[keyPath: key], range: 0...max(0.1, min(10, layer.length)),
                     format: seconds) { editor.change(layer.id, key, $0, title: title) }
    }
}

struct ProjectInspector: View {
    @ObservedObject var editor: Editor
    @AppStorage(Feature.logo.key) private var logoEnabled = Feature.logo.defaultValue
    @AppStorage(Feature.advancedEncoding.key) private var advanced = Feature.advancedEncoding.defaultValue

    var body: some View {
        let project = editor.project
        Form {
            Section("Кадр проекта") {
                Picker("Формат", selection: bind(\.canvas, "Изменён формат кадра")) {
                    ForEach(Canvas.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                Picker("Разрешение", selection: bind(\.resolution, "Изменено разрешение")) {
                    ForEach(Resolution.allCases, id: \.self) { resolution in
                        let size = project.canvas.size(resolution)
                        Text("\(size.width) × \(size.height)").tag(resolution)
                    }
                }
                Picker("Частота кадров", selection: bind(\.fps, "Изменён FPS")) {
                    Text("Как у первого клипа").tag(0)
                    ForEach([24, 25, 30, 50, 60], id: \.self) { Text("\($0) fps").tag($0) }
                }
                if advanced || project.scaling != .lanczos {
                    Picker("Масштабирование", selection: bind(\.scaling, "Изменён алгоритм масштабирования")) {
                        ForEach(Scaling.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                }
                Text("Видео вписывается в кадр без растяжения. Чтобы заполнить кадр, обрежьте клип в его инспекторе.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if logoEnabled || project.logo != nil {
                Section("Логотип") {
                    if let logo = project.logo {
                        Text(logo.url.lastPathComponent).lineLimit(1).help(logo.url.path)
                        Picker("Позиция", selection: Binding(get: { logo.position }, set: { value in
                            editor.edit("Перемещён логотип") { $0.logo?.position = value }
                        })) {
                            ForEach(LogoPosition.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                        Button("Удалить логотип", role: .destructive) { editor.edit("Удалён логотип") { $0.logo = nil } }
                    }
                    Button(project.logo == nil ? "Добавить PNG…" : "Заменить PNG…", action: editor.chooseLogo)
                }
            }
            Section("Монтаж") {
                LabeledContent("Длительность") { Text(timecode(project.duration, fps: project.outputFPS)).monospacedDigit() }
                LabeledContent("Клипы") { Text("\(project.clips.count)") }
                LabeledContent("Аудиодорожки") { Text("\(project.layers.count)") }
                Button("Настройки экспорта…") { editor.sheet = .export }
                    .disabled(project.clips.isEmpty || editor.busy != nil)
            }
        }
        .formStyle(.grouped)
    }

    private func bind<T>(_ key: WritableKeyPath<Project, T>, _ title: String) -> Binding<T> {
        Binding(get: { editor.project[keyPath: key] }, set: { value in
            editor.edit(title) { $0[keyPath: key] = value }
        })
    }
}

private struct ItemHeader: View {
    let url: URL
    let detail: String

    var body: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 3) {
                Text(url.lastPathComponent).fontWeight(.semibold).lineLimit(2).help(url.path)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: { Image(systemName: "folder") }
                .buttonStyle(.borderless)
                .help("Показать в Finder")
        }
    }
}

private struct MixControls: View {
    let title: String
    let mix: TrackMix
    let onChange: (TrackMix) -> Void

    var body: some View {
        Toggle(title, isOn: Binding(get: { !mix.muted }, set: { on in
            var next = mix
            next.muted = !on
            onChange(next)
        }))
        CommitSlider(label: "Громкость", value: mix.volume * 100, range: 0...200, step: 1, reset: 100,
                     format: { "\(Int($0.rounded()))%" }) { value in
            var next = mix
            next.volume = (value / 100).rounded(toPlaces: 2)
            onChange(next)
        }
        .disabled(mix.muted)
    }
}

/// A slider that keeps a local value while dragging and commits once on release,
/// so one drag is one undo step and one preview rebuild.
struct CommitSlider: View {
    let label: String
    let value: Double
    let range: ClosedRange<Double>
    var step: Double?
    var reset = 0.0
    let format: (Double) -> String
    let commit: (Double) -> Void
    @State private var draft: Double?

    var body: some View {
        LabeledContent(label) {
            HStack(spacing: 8) {
                let binding = Binding(get: { draft ?? min(max(value, range.lowerBound), range.upperBound) }, set: { draft = $0 })
                Group {
                    if let step {
                        Slider(value: binding, in: range, step: step, onEditingChanged: finish)
                    } else {
                        Slider(value: binding, in: range, onEditingChanged: finish)
                    }
                }
                .labelsHidden()
                .frame(minWidth: 90)
                Text(format(draft ?? value)).monospacedDigit().foregroundStyle(.secondary)
                    .frame(width: 46, alignment: .trailing)
            }
        }
        .contextMenu {
            Button("Сбросить") { commit(reset) }
        }
    }

    private func finish(_ editing: Bool) {
        guard !editing, let draft else { return }
        self.draft = nil
        commit(draft)
    }
}

private func seconds(_ value: Double) -> String {
    value == 0 ? "выкл." : value.formatted(.number.precision(.fractionLength(1))) + " с"
}

private extension Double {
    func rounded(toPlaces places: Int) -> Double {
        let scale = pow(10, Double(places))
        return (self * scale).rounded() / scale
    }
}

struct IntegerControl: View {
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

struct NumberControl: View {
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
