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

/// Hands the hosting window to the editor so that it can route keys and drop text focus.
private struct WindowReader: NSViewRepresentable {
    let editor: Editor

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { editor.window = view.window }
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        if editor.window !== view.window { DispatchQueue.main.async { editor.window = view.window } }
    }
}

private struct WorkspaceSplit<Top: View, Bottom: View>: NSViewRepresentable {
    let top: Top
    let bottom: Bottom

    @MainActor final class Coordinator: NSObject, NSSplitViewDelegate {
        let top: NSHostingView<Top>
        let bottom: NSHostingView<Bottom>
        private let topMinimum: CGFloat = 300
        private let bottomMinimum: CGFloat = 190
        private var fraction: CGFloat = 0.62
        private var lastAutomaticHeight: CGFloat?

        init(top: Top, bottom: Bottom) {
            self.top = NSHostingView(rootView: top)
            self.bottom = NSHostingView(rootView: bottom)
            self.top.sizingOptions = []
            self.bottom.sizingOptions = []
        }

        func splitView(_ split: NSSplitView, resizeSubviewsWithOldSize oldSize: NSSize) {
            let bounds = split.bounds
            let available = max(0, bounds.height - split.dividerThickness)
            let previous = top.frame.height + bottom.frame.height
            // Keep the user's split, not a temporary clamp from a smaller window.
            if let lastAutomaticHeight, top.frame.height != lastAutomaticHeight, previous > 0 {
                fraction = top.frame.height / previous
            }
            let height = min(max(topMinimum, (available * fraction).rounded()),
                             max(0, available - bottomMinimum))
            lastAutomaticHeight = height
            let rest = available - height
            top.frame = NSRect(x: 0, y: split.isFlipped ? 0 : rest + split.dividerThickness,
                               width: bounds.width, height: height)
            bottom.frame = NSRect(x: 0, y: split.isFlipped ? height + split.dividerThickness : 0,
                                  width: bounds.width, height: rest)
        }

        func splitView(_ split: NSSplitView, constrainMinCoordinate position: CGFloat,
                       ofSubviewAt index: Int) -> CGFloat {
            max(position, topMinimum)
        }

        func splitView(_ split: NSSplitView, constrainMaxCoordinate position: CGFloat,
                       ofSubviewAt index: Int) -> CGFloat {
            min(position, split.bounds.height - split.dividerThickness - bottomMinimum)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(top: top, bottom: bottom) }

    func makeNSView(context: Context) -> NSSplitView {
        let split = NSSplitView()
        split.isVertical = false
        split.dividerStyle = .thin
        split.addArrangedSubview(context.coordinator.top)
        split.addArrangedSubview(context.coordinator.bottom)
        split.delegate = context.coordinator
        return split
    }

    func updateNSView(_ split: NSSplitView, context: Context) {
        context.coordinator.top.rootView = top
        context.coordinator.bottom.rootView = bottom
    }
}

struct EditorView: View {
    @ObservedObject var editor: Editor
    @AppStorage(Feature.remux.key) private var remuxEnabled = Feature.remux.defaultValue
    @AppStorage(Feature.history.key) private var historyEnabled = Feature.history.defaultValue
    @State private var dropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            WorkspaceSplit(
                top: HSplitView {
                    ViewerView(editor: editor)
                        .frame(minWidth: 480, maxWidth: .infinity, maxHeight: .infinity)
                    InspectorView(editor: editor)
                        .frame(minWidth: 300, idealWidth: 340, maxWidth: 440, maxHeight: .infinity, alignment: .top)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity),
                bottom: TimelineView(editor: editor)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            )
            .frame(minWidth: 800, maxWidth: .infinity, minHeight: 491, maxHeight: .infinity)
            Divider()
            StatusBar(editor: editor)
        }
        .background(WindowReader(editor: editor))
        .toolbar { toolbar }
        .dropDestination(for: URL.self) { urls, _ in
            guard !urls.isEmpty, editor.busy == nil else { return false }
            editor.importFiles(urls, kind: .auto)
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
        .sheet(item: $editor.sheet) { sheet in
            switch sheet {
            case .export: ExportSheet(editor: editor)
            case let .remux(clip): RemuxSheet(clip: clip) { editor.remux(clip.media, keeping: $0) }
            case .history: HistorySheet(entries: editor.project.history)
            }
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Menu {
                Button("Импорт медиа…", action: editor.importMedia)
                Button("Наложить аудио…") { editor.importAudio(replace: false) }
                Button("Заменить звук проекта…") { editor.importAudio(replace: true) }
            } label: {
                Label("Импорт", systemImage: "plus")
            } primaryAction: {
                editor.importMedia()
            }
            .help("Импорт видео и аудио (⌘I)")
            .disabled(editor.busy != nil)
        }
        ToolbarItemGroup(placement: .primaryAction) {
            Button(action: editor.undo) { Label("Отменить", systemImage: "arrow.uturn.backward") }
                .help("Отменить (⌘Z)")
                .disabled(!editor.canUndo || editor.busy != nil)
            Button(action: editor.redo) { Label("Повторить", systemImage: "arrow.uturn.forward") }
                .help("Повторить (⇧⌘Z)")
                .disabled(!editor.canRedo || editor.busy != nil)
            if historyEnabled {
                Button { editor.sheet = .history } label: { Label("Журнал", systemImage: "clock.arrow.circlepath") }
                    .help("Журнал операций")
            }
            if remuxEnabled {
                Button { editor.clip.map { editor.sheet = .remux($0) } } label: {
                    Label("Дорожки исходника", systemImage: "rectangle.stack.badge.minus")
                }
                .help("Удалить аудиодорожки из исходника выбранного клипа без перекодирования")
                .disabled(editor.clip?.media.audio.isEmpty != false || editor.busy != nil)
            }
            Button { editor.sheet = .export } label: { Label("Экспорт", systemImage: "square.and.arrow.up") }
                .help("Экспорт (⌘E)")
                .disabled(editor.project.clips.isEmpty || editor.busy != nil)
        }
    }
}

// MARK: - Viewer

private struct ViewerView: View {
    @ObservedObject var editor: Editor

    var body: some View {
        VStack(spacing: 8) {
            header
            Color.black.opacity(0.6)
                .overlay { canvas.padding(4) }
                .clipShape(.rect(cornerRadius: 6))
                .contentShape(Rectangle())
                .onTapGesture { editor.releaseFocus() }
            if editor.previewMode == .source, let clip = editor.clip {
                sourceScrubber(clip)
                if editor.cropping { CropBar(editor: editor, draft: editor.cropDraft, clip: clip) }
            }
            TransportBar(editor: editor, transport: editor.transport)
        }
        .padding(10)
    }

    private var header: some View {
        HStack {
            Picker("Превью", selection: Binding(get: { editor.previewMode }, set: editor.usePreview)) {
                ForEach(Editor.PreviewMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 190)
            .help("Таймлайн — монтаж со звуком. Исходник — точные кадры выбранного клипа без эффектов.")
            Spacer()
            if !editor.project.clips.isEmpty {
                let status = editor.previewMode == .timeline
                    ? editor.previewStatus
                    : editor.clip.map { (editor.cropping ? "Кадрирование: " : "Кадры без эффектов: ") + $0.media.url.lastPathComponent }
                        ?? "Выберите клип на таймлайне"
                Text(status).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(status)
                if editor.previewMode == .timeline && !editor.previewNative {
                    Button { editor.refreshPreview(force: true) } label: {
                        Label("Собрать прокси", systemImage: "arrow.clockwise")
                    }
                    .controlSize(.small)
                    .help("Пересобрать таймлайн через FFmpeg для просмотра со всеми эффектами")
                }
            }
        }
        .frame(height: 24)
    }

    /// The black frame has the project's aspect ratio, so 9:16 edits look like the result.
    private var canvas: some View {
        let size = editor.project.canvas.size(editor.project.resolution)
        return ZStack {
            Color.black
            content
        }
        .aspectRatio(CGFloat(size.width) / CGFloat(size.height), contentMode: .fit)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var content: some View {
        if editor.project.clips.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "film.stack").font(.system(size: 34))
                Text("Перетащите видео и аудио").font(.title3.weight(.semibold))
                Button("Импорт медиа…", action: editor.importMedia)
                    .buttonStyle(.borderedProminent)
                    .disabled(editor.busy != nil)
                Text("MP4 · MOV · MKV · AVI · WebM · M4V · FLV · TS · MPEG")
                    .font(.caption).foregroundStyle(.white.opacity(0.65))
            }
            .foregroundStyle(.white)
            .padding()
        } else if editor.previewMode == .source {
            if let still = editor.still {
                Image(nsImage: still).resizable().scaledToFit()
                    .accessibilityLabel("Исходный кадр")
                    .overlay {
                        if editor.cropping, let clip = editor.clip {
                            CropOverlay(editor: editor, draft: editor.cropDraft, clip: clip)
                        }
                    }
                    .overlay(alignment: .topTrailing) {
                        if editor.loadingStill {
                            ProgressView().controlSize(.small).colorScheme(.dark)
                                .padding(8).background(.black.opacity(0.75), in: .rect(cornerRadius: 6)).padding(8)
                        }
                    }
            } else if let error = editor.stillError {
                Label(error, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.white.opacity(0.8)).padding()
            } else if editor.clip == nil {
                Text("Выберите клип на таймлайне").foregroundStyle(.white.opacity(0.75))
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

    private func sourceScrubber(_ clip: Clip) -> some View {
        HStack(spacing: 8) {
            Slider(value: Binding(get: { Double(editor.sourceFrame) }, set: { editor.selectFrame(Int($0.rounded())) }),
                   in: 0...Double(max(1, clip.media.frameTimes.count - 1)))
                .accessibilityLabel("Кадр исходника")
            TextField("Кадр", value: Binding(get: { editor.sourceFrame + 1 }, set: { value in
                editor.selectFrame(min(max(1, value), clip.media.frameTimes.count) - 1)
            }), format: .number.grouping(.never))
            .frame(width: 70)
            .multilineTextAlignment(.trailing)
            .monospacedDigit()
            Text("/ \(clip.media.frameTimes.count)").monospacedDigit().foregroundStyle(.secondary)
        }
        .controlSize(.small)
    }
}

/// Observes the playhead on its own so that playback redraws only this row.
private struct TransportBar: View {
    @ObservedObject var editor: Editor
    @ObservedObject var transport: Transport

    var body: some View {
        let fps = editor.project.outputFPS
        let source = editor.previewMode == .source ? editor.clip : nil
        let current = source.map { $0.media.time(at: editor.sourceFrame) } ?? transport.playhead
        let total = source?.media.duration ?? editor.project.duration
        return HStack(spacing: 14) {
            Text(timecode(current, fps: source?.media.fps ?? fps))
                .font(.system(size: 15, weight: .medium).monospacedDigit())
                .foregroundStyle(source == nil ? Color.primary : Color.orange)
                .frame(minWidth: 110, alignment: .leading)
                .help(source == nil ? "Позиция на таймлайне" : "Время в исходнике")
            Spacer()
            Group {
                Button { editor.seekToEnd(false) } label: { Image(systemName: "backward.end.fill") }
                    .help("В начало (Home)")
                Button { editor.step(-1) } label: { Image(systemName: "backward.frame.fill") }
                    .help("Кадр назад (←)")
                Button(action: editor.togglePlayback) {
                    Image(systemName: transport.playing ? "pause.fill" : "play.fill").font(.system(size: 20))
                        .frame(width: 28)
                }
                .help("Воспроизвести / пауза (Space). J, K, L — назад, стоп, вперёд")
                .disabled(!editor.previewReady)
                Button { editor.step(1) } label: { Image(systemName: "forward.frame.fill") }
                    .help("Кадр вперёд (→)")
                Button { editor.seekToEnd(true) } label: { Image(systemName: "forward.end.fill") }
                    .help("В конец (End)")
            }
            .buttonStyle(.borderless)
            .font(.system(size: 14))
            Spacer()
            HStack(spacing: 6) {
                Button("In") { editor.mark(true) }.help("Начало клипа на текущий кадр (I)")
                Button("Out") { editor.mark(false) }.help("Конец клипа на текущем кадре (O)")
            }
            .controlSize(.small)
            Text(timecode(total, fps: source?.media.fps ?? fps))
                .font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary)
                .frame(minWidth: 86, alignment: .trailing)
        }
        .frame(height: 30)
        .disabled(editor.project.clips.isEmpty)
    }
}

// MARK: - Status bar

private struct StatusBar: View {
    @ObservedObject var editor: Editor

    var body: some View {
        HStack(spacing: 8) {
            if let busy = editor.busy {
                if let progress = editor.progress {
                    ProgressView(value: progress).frame(width: 160)
                    Text("\(busy) \(Int(progress * 100))%\(remaining(progress))").lineLimit(1).truncationMode(.middle)
                } else {
                    ProgressView().controlSize(.small)
                    Text(busy).lineLimit(1).truncationMode(.middle).help(busy)
                }
                Button("Отменить", action: editor.cancelOperation).controlSize(.small)
            } else {
                Text(editor.status).lineLimit(1).truncationMode(.middle).help(editor.status)
                if editor.lastExport != nil {
                    Button("Показать в Finder", action: editor.revealExport).controlSize(.small).buttonStyle(.link)
                }
            }
            Spacer()
            Text("\(editor.project.clips.count) видео · \(editor.project.layers.count) аудио")
                .monospacedDigit()
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .frame(height: 28)
    }

    private func remaining(_ progress: Double) -> String {
        guard let started = editor.progressStarted, progress > 0.03 else { return "" }
        let seconds = Int(Date().timeIntervalSince(started) * (1 - progress) / progress)
        return seconds < 60 ? " · осталось ~\(max(1, seconds)) с" : " · осталось ~\(seconds / 60) мин \(seconds % 60) с"
    }
}

// MARK: - Sheets

private struct HistorySheet: View {
    @Environment(\.dismiss) private var dismiss
    let entries: [HistoryEntry]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Журнал операций").font(.title2.weight(.semibold))
            if entries.isEmpty {
                ContentUnavailableView("Операций пока нет", systemImage: "clock")
            } else {
                List(entries.reversed()) { entry in
                    HStack {
                        Text(entry.title)
                        Spacer()
                        Text(entry.date, format: .dateTime.day().month().hour().minute())
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            HStack {
                Spacer()
                Button("Закрыть") { dismiss() }.keyboardShortcut(.cancelAction)
            }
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
