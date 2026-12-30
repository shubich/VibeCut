import AVFoundation
import SwiftUI
import VibeCutCore

private struct PlayerSurface: NSViewRepresentable {
    final class Surface: NSView {
        let videoLayer = AVPlayerLayer()

        override func makeBackingLayer() -> CALayer { videoLayer }
    }

    let player: AVPlayer

    func makeNSView(context: Context) -> Surface {
        let view = Surface()
        view.wantsLayer = true
        view.videoLayer.videoGravity = .resizeAspect
        return view
    }

    func updateNSView(_ view: Surface, context: Context) {
        if view.videoLayer.player !== player { view.videoLayer.player = player }
    }
}

private struct WorkspaceSplit<Preview: View, Timeline: View>: NSViewRepresentable {
    let preview: Preview
    let timeline: Timeline

    @MainActor final class Coordinator: NSObject, NSSplitViewDelegate {
        let preview: NSHostingView<Preview>
        let timeline: NSHostingView<Timeline>
        private let previewMinimum: CGFloat = 350
        private let timelineMinimum: CGFloat = 140
        private var fraction: CGFloat = 0.78
        private var lastAutomaticHeight: CGFloat?

        init(preview: Preview, timeline: Timeline) {
            self.preview = NSHostingView(rootView: preview)
            self.timeline = NSHostingView(rootView: timeline)
            self.preview.sizingOptions = []
            self.timeline.sizingOptions = []
        }

        func splitView(_ split: NSSplitView, resizeSubviewsWithOldSize oldSize: NSSize) {
            let bounds = split.bounds
            let available = max(0, bounds.height - split.dividerThickness)
            let previous = preview.frame.height + timeline.frame.height
            // Keep the user's split, not a temporary clamp from a smaller window.
            if let lastAutomaticHeight, preview.frame.height != lastAutomaticHeight, previous > 0 {
                fraction = preview.frame.height / previous
            }
            let top = min(max(previewMinimum, (available * fraction).rounded()),
                          max(0, available - timelineMinimum))
            lastAutomaticHeight = top
            let bottom = available - top
            preview.frame = NSRect(x: 0, y: split.isFlipped ? 0 : bottom + split.dividerThickness,
                                   width: bounds.width, height: top)
            timeline.frame = NSRect(x: 0, y: split.isFlipped ? top + split.dividerThickness : 0,
                                    width: bounds.width, height: bottom)
        }

        func splitView(_ split: NSSplitView, constrainMinCoordinate position: CGFloat,
                       ofSubviewAt index: Int) -> CGFloat {
            max(position, previewMinimum)
        }

        func splitView(_ split: NSSplitView, constrainMaxCoordinate position: CGFloat,
                       ofSubviewAt index: Int) -> CGFloat {
            min(position, split.bounds.height - split.dividerThickness - timelineMinimum)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(preview: preview, timeline: timeline) }

    func makeNSView(context: Context) -> NSSplitView {
        let split = NSSplitView()
        split.isVertical = false
        split.dividerStyle = .thin
        split.addArrangedSubview(context.coordinator.preview)
        split.addArrangedSubview(context.coordinator.timeline)
        split.delegate = context.coordinator
        return split
    }

    func updateNSView(_ split: NSSplitView, context: Context) {
        context.coordinator.preview.rootView = preview
        context.coordinator.timeline.rootView = timeline
    }
}

struct EditorView: View {
    @ObservedObject var editor: Editor
    @State private var remuxClip: Clip?
    @State private var showingHistory = false
    @State private var dropTargeted = false
    @State private var tab = InspectorTab.clip

    var body: some View {
        VStack(spacing: 0) {
            HSplitView {
                WorkspaceSplit(
                    preview: preview.frame(maxWidth: .infinity, maxHeight: .infinity),
                    timeline: timeline.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                )
                .frame(minWidth: 580, maxWidth: .infinity, minHeight: 491, maxHeight: .infinity)
                inspector.frame(minWidth: 320, idealWidth: 345, maxWidth: 420, maxHeight: .infinity, alignment: .top)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                if let busy = editor.busy {
                    ProgressView().controlSize(.small)
                    Text(busy).lineLimit(1).truncationMode(.middle).help(busy)
                    Button("Отменить", action: editor.cancelOperation)
                } else {
                    Text(editor.status).lineLimit(1).truncationMode(.middle)
                }
                Spacer()
                Text("\(editor.project.clips.count) видео · \(editor.project.layers.count) аудио")
                    .monospacedDigit()
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .frame(height: 34)
        }
        .toolbar { toolbar }
        .dropDestination(for: URL.self) { urls, _ in
            guard !urls.isEmpty, editor.busy == nil else { return false }
            editor.importFiles(urls, kind: .drop)
            return true
        } isTargeted: { dropTargeted = $0 }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8]))
                    .padding(6)
                    .allowsHitTesting(false)
            }
        }
        .alert(item: $editor.notice) { notice in
            Alert(title: Text("VibeCut"), message: Text(notice.message), dismissButton: .default(Text("OK")))
        }
        .sheet(item: $remuxClip) { clip in
            RemuxSheet(clip: clip) { editor.remux(clip.media, keeping: $0) }
        }
        .sheet(isPresented: $showingHistory) { history }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Button(action: editor.importVideo) { Label("Видео", systemImage: "film.badge.plus") }
                .help("Добавить видео (⌘I)")
                .disabled(editor.busy != nil)
            Menu {
                Button("Наложить аудио…") { editor.importAudio(replace: false) }
                Button("Заменить звук проекта…") { editor.importAudio(replace: true) }
            } label: { Label("Аудио", systemImage: "waveform") }
            .disabled(editor.busy != nil)
            Button(action: editor.undo) { Label("Отменить", systemImage: "arrow.uturn.backward") }
                .disabled(!editor.canUndo)
            Button(action: editor.redo) { Label("Повторить", systemImage: "arrow.uturn.forward") }
                .disabled(!editor.canRedo)
            Button { showingHistory = true } label: { Label("История", systemImage: "clock.arrow.circlepath") }
            Menu {
                Button("MP4 · видео…") { editor.export(.mp4) }
                Button("MP3 · извлечь аудио…") { editor.export(.mp3) }
                Button("WAV · извлечь аудио…") { editor.export(.wav) }
                Divider()
                Button("Удалить дорожки из исходника…") { remuxClip = editor.clip }
                    .disabled(editor.clip?.media.audio.isEmpty != false)
            } label: { Label("Экспорт", systemImage: "square.and.arrow.up") }
            .disabled(editor.project.clips.isEmpty || editor.busy != nil)
        }
    }

    private var preview: some View {
        VStack(spacing: 10) {
            HStack {
                Picker("Превью", selection: Binding(get: { editor.previewMode }, set: editor.usePreview)) {
                    ForEach(Editor.PreviewMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 240)
                Spacer()
                if !editor.project.clips.isEmpty {
                    let status = editor.previewMode == .timeline
                        ? editor.previewStatus : (editor.clip?.media.url.lastPathComponent ?? "")
                    Text(status).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).help(status)
                    Button { editor.refreshPreview(force: true) } label: {
                        Label("Собрать прокси", systemImage: "arrow.clockwise")
                    }
                    .help("Пересобрать таймлайн для просмотра со звуком и эффектами")
                    .opacity(editor.previewMode == .timeline ? 1 : 0)
                    .disabled(editor.previewMode != .timeline)
                    .accessibilityHidden(editor.previewMode != .timeline)
                }
            }
            .frame(height: 28)
            Color.black
                .frame(maxWidth: .infinity, minHeight: 220, maxHeight: .infinity)
                .overlay { previewContent }
                .clipShape(.rect(cornerRadius: 8))
            previewControls
                .frame(height: 28)
        }
        .padding(12)
    }

    @ViewBuilder
    private var previewContent: some View {
        if editor.project.clips.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "film.stack").font(.system(size: 34))
                Text("Перетащите видео и аудио").font(.title3.weight(.semibold))
                Button("Добавить видео…", action: editor.importVideo)
                    .buttonStyle(.borderedProminent)
                    .disabled(editor.busy != nil)
                Text("MP4 · MOV · MKV · AVI · WebM · M4V · FLV · TS · MPEG")
                    .font(.caption).foregroundStyle(.white.opacity(0.65))
            }
            .foregroundStyle(.white)
        } else if editor.previewMode == .source {
            if let still = editor.still {
                Image(nsImage: still).resizable().scaledToFit()
                    .accessibilityLabel("Исходный кадр")
                    .overlay(alignment: .topTrailing) {
                        if editor.loadingStill {
                            ProgressView().controlSize(.small).colorScheme(.dark)
                                .padding(8).background(.black.opacity(0.75), in: .rect(cornerRadius: 6)).padding(8)
                        }
                    }
            } else if let error = editor.stillError {
                Label(error, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.white.opacity(0.8)).padding()
            } else {
                ProgressView("Чтение исходного кадра…").colorScheme(.dark)
            }
        } else if editor.previewReady {
            PlayerSurface(player: editor.player)
        } else {
            Text(editor.previewStatus)
                .foregroundStyle(.white.opacity(0.75)).multilineTextAlignment(.center).padding()
        }
    }

    private var previewControls: some View {
        HStack(spacing: 10) {
            Button(action: editor.togglePlayback) {
                Image(systemName: editor.playing ? "pause.fill" : "play.fill")
            }
            .accessibilityLabel(editor.playing ? "Пауза" : "Воспроизвести")
            .help(editor.previewMode == .source ? "Воспроизвести таймлайн (Space)" : "Воспроизвести / пауза (Space)")
            .disabled(!editor.previewReady)
            Button { editor.step(-1) } label: { Image(systemName: "backward.frame") }
                .accessibilityLabel("Предыдущий кадр")
                .help("Предыдущий кадр (←)")
            Button { editor.step(1) } label: { Image(systemName: "forward.frame") }
                .accessibilityLabel("Следующий кадр")
                .help("Следующий кадр (→)")
            if editor.previewMode == .source, let clip = editor.clip {
                Slider(value: Binding(get: { Double(editor.sourceFrame) }, set: { editor.selectFrame(Int($0)) }),
                       in: 0...Double(max(1, clip.media.frameTimes.count - 1)), step: 1)
                    .accessibilityLabel("Кадр исходника")
                TextField("Кадр", value: Binding(get: { editor.sourceFrame + 1 }, set: { value in
                    editor.selectFrame(min(max(1, value), clip.media.frameTimes.count) - 1)
                }), format: .number.grouping(.never))
                .frame(width: 70)
                .monospacedDigit()
                Text("/ \(clip.media.frameTimes.count)").monospacedDigit().foregroundStyle(.secondary)
            } else {
                Slider(value: Binding(get: { min(editor.playhead, editor.project.duration) }, set: editor.seek),
                       in: 0...max(0.001, editor.project.duration))
                    .accessibilityLabel("Позиция на таймлайне")
                Text("\(timecode(editor.playhead)) / \(timecode(editor.project.duration))")
                    .monospacedDigit().foregroundStyle(.secondary)
            }
            Button("In") { editor.mark(true) }.help("Поставить точку входа (I)")
            Button("Out") { editor.mark(false) }.help("Поставить точку выхода (O)")
        }
        .disabled(editor.project.clips.isEmpty)
    }

    private var timeline: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Таймлайн", systemImage: "rectangle.split.3x1")
                    .font(.headline)
                Spacer()
                Text(timecode(editor.project.duration)).monospacedDigit().foregroundStyle(.secondary)
            }
            if editor.project.clips.isEmpty && editor.project.layers.isEmpty {
                emptyPane("Таймлайн пуст", icon: "film", detail: "Добавьте первый клип.")
            } else {
                if !editor.project.clips.isEmpty { timelineOverview }
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ScrollView(.horizontal) {
                            HStack(spacing: 6) {
                                ForEach(Array(editor.project.clips.enumerated()), id: \.element.id) { index, clip in
                                    Button {
                                        tab = .clip
                                        editor.select(clip)
                                    } label: {
                                        timelineCard("\(index + 1). \(clip.media.url.lastPathComponent)", detail: timecode(clip.duration),
                                                     icon: "film", color: .blue, selected: editor.selectedClip == clip.id && editor.selectedLayer == nil)
                                    }
                                    .buttonStyle(.plain)
                                    .contextMenu {
                                        Button("Сдвинуть влево") { editor.moveClip(clip.id, by: -1) }.disabled(index == 0)
                                        Button("Сдвинуть вправо") { editor.moveClip(clip.id, by: 1) }
                                            .disabled(index == editor.project.clips.count - 1)
                                        Divider()
                                        Button("Удалить клип", role: .destructive) { editor.removeClip(clip.id) }
                                    }
                                    .draggable(clip.id.uuidString)
                                    .dropDestination(for: String.self) { ids, _ in
                                        guard let id = ids.first.flatMap(UUID.init(uuidString:)),
                                              id != clip.id, let source = editor.project.clips.firstIndex(where: { $0.id == id }),
                                              let target = editor.project.clips.firstIndex(where: { $0.id == clip.id }) else { return false }
                                        editor.edit("Изменён порядок клипов") { $0.clips.move(fromOffsets: IndexSet(integer: source),
                                                toOffset: source < target ? target + 1 : target) }
                                        return true
                                    }
                                }
                            }
                            .padding(.vertical, 2)
                        }
                        ForEach(editor.project.layers) { layer in
                            Button {
                                tab = .layer
                                editor.select(layer)
                            } label: {
                                timelineCard(layer.media.url.lastPathComponent, detail: "Начало \(timecode(layer.offset))",
                                             icon: layer.mix.muted ? "speaker.slash" : "waveform", color: .green,
                                             selected: editor.selectedLayer == layer.id)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button("Удалить дорожку", role: .destructive) {
                                    editor.edit("Удалена аудиодорожка") { $0.layers.removeAll { $0.id == layer.id } }
                                }
                            }
                        }
                    }
                    .padding(.bottom, 4)
                }
            }
        }
        .padding(12)
    }

    private var timelineOverview: some View {
        SwiftUI.Canvas { context, size in
            let total = editor.project.duration
            let unit = size.width / total
            let bandHeight = editor.project.layers.isEmpty ? size.height : size.height * 0.65
            var position = 0.0
            for clip in editor.project.clips {
                let duration = editor.project.timelineDuration(of: clip)
                let rect = CGRect(x: position * unit, y: 0, width: max(1, duration * unit - 1), height: bandHeight)
                context.fill(Path(roundedRect: rect, cornerRadius: 3), with: .color(.blue.opacity(editor.selectedClip == clip.id ? 0.8 : 0.35)))
                position += duration
            }
            for layer in editor.project.layers where layer.offset < total {
                let length = min(layer.media.duration, total - layer.offset)
                let rect = CGRect(x: layer.offset * unit, y: bandHeight + 2, width: length * unit,
                                  height: size.height - bandHeight - 2)
                context.fill(Path(roundedRect: rect, cornerRadius: 3), with: .color(.green.opacity(layer.mix.muted ? 0.18 : 0.5)))
            }
            let x = min(size.width - 1, editor.playhead * unit)
            context.fill(Path(CGRect(x: max(0, x), y: 0, width: 1.5, height: size.height)), with: .color(.primary))
        }
        .frame(height: 23)
        .accessibilityHidden(true)
        .contentShape(Rectangle())
        .overlay {
            GeometryReader { geometry in
                Color.clear.contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).onChanged { gesture in
                        guard geometry.size.width > 0 else { return }
                        editor.usePreview(.timeline)
                        editor.player.pause()
                        editor.seek(gesture.location.x / geometry.size.width * editor.project.duration)
                    })
            }
            .accessibilityHidden(true)
        }
    }

    private func timelineCard(_ title: String, detail: String, icon: String, color: Color, selected: Bool) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).lineLimit(1).truncationMode(.middle).fontWeight(.medium)
                Text(detail).monospacedDigit().font(.caption).foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: icon).foregroundStyle(color)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(minWidth: 130, maxWidth: 235, alignment: .leading)
        .background(color.opacity(selected ? 0.2 : 0.07), in: .rect(cornerRadius: 7))
        .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(color.opacity(selected ? 0.9 : 0.2)) }
    }

    private enum InspectorTab: String, CaseIterable { case clip = "Клип", layer = "Аудио", project = "Проект" }

    private func emptyPane(_ title: String, icon: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: icon).font(.subheadline.weight(.semibold))
            Text(detail).font(.callout).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var inspector: some View {
        VStack(spacing: 0) {
            Picker("Инспектор", selection: $tab) {
                ForEach(InspectorTab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .padding(12)
            Divider()
            Color.clear.overlay(alignment: .topLeading) { inspectorContent }
        }
        .background(.background)
    }

    @ViewBuilder
    private var inspectorContent: some View {
        switch tab {
        case .clip:
            if let clip = editor.clip { ClipInspector(editor: editor, clip: clip).id(clip.id) }
            else { emptyPane("Нет клипа", icon: "scissors", detail: "Выберите видео на таймлайне.").padding(16) }
        case .layer:
            if let layer = editor.layer { AudioInspector(editor: editor, layer: layer).id(layer.id) }
            else {
                emptyPane("Нет выбранной дорожки", icon: "waveform", detail: "Добавьте или выберите наложенный звук.")
                    .padding(16)
            }
        case .project:
            ProjectInspector(editor: editor)
        }
    }

    private var history: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("История операций").font(.title2.weight(.semibold))
            if editor.project.history.isEmpty {
                ContentUnavailableView("Операций пока нет", systemImage: "clock")
            } else {
                List(editor.project.history.reversed()) { entry in
                    HStack {
                        Text(entry.title)
                        Spacer()
                        Text(entry.date, format: .dateTime.day().month().hour().minute())
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Button("Закрыть") { showingHistory = false }.keyboardShortcut(.cancelAction)
        }
        .padding()
        .frame(width: 510, height: 390)
    }
}

private struct RemuxSheet: View {
    @Environment(\.dismiss) private var dismiss
    let clip: Clip
    let onExport: (Set<Int>) -> Void
    @State private var tracks: Set<Int>

    init(clip: Clip, onExport: @escaping (Set<Int>) -> Void) {
        self.clip = clip
        self.onExport = onExport
        _tracks = State(initialValue: Set(clip.media.audio.map(\.id)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Какие дорожки оставить?").font(.title2.weight(.semibold))
            Text(clip.media.url.lastPathComponent)
            Text("Сохранит копию исходника в MKV без перекодирования. Изменения таймлайна не применяются.")
                .font(.caption).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading) {
                    ForEach(clip.media.audio) { track in
                        Toggle(track.name, isOn: Binding(get: { tracks.contains(track.id) }, set: { keep in
                            if keep { tracks.insert(track.id) } else { tracks.remove(track.id) }
                        }))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 70, maxHeight: 210)
            HStack {
                Button("Снять все") { tracks.removeAll() }
                Spacer()
                Button("Отмена") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Сохранить MKV…") {
                    dismiss()
                    onExport(tracks)
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 470)
    }
}

private func timecode(_ seconds: Double) -> String {
    let ms = Int((max(0, seconds) * 1000).rounded())
    return String(format: "%02d:%02d:%02d.%03d", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
}
