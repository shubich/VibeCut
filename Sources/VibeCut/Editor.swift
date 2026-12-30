import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers
import VibeCutCore

/// Playback position lives apart from the editor so that 30 updates per second
/// only redraw the playhead and timecode, not the inspector and timeline.
@MainActor
final class Transport: ObservableObject {
    @Published fileprivate(set) var playhead = 0.0
    @Published fileprivate(set) var playing = false
    @Published fileprivate(set) var rate: Float = 0
}

/// The crop frame while it is being dragged; kept apart so a drag redraws only the overlay.
@MainActor
final class CropDraft: ObservableObject {
    @Published var crop: Crop?
}

@MainActor
final class Editor: ObservableObject {
    enum PreviewMode: String, CaseIterable {
        case timeline = "Таймлайн", source = "Исходник"
    }

    enum Sheet: Identifiable {
        case export, remux(Clip), history

        var id: String {
            switch self {
            case .export: "export"
            case let .remux(clip): "remux-\(clip.id)"
            case .history: "history"
            }
        }
    }

    struct Notice: Identifiable {
        let id = UUID()
        let message: String
    }

    static let maximumZoom = 400.0

    @Published private(set) var project = Project()
    @Published private(set) var projectURL: URL?
    @Published private(set) var dirty = false
    @Published private(set) var busy: String?
    @Published private(set) var progress: Double?
    @Published private(set) var progressStarted: Date?
    @Published private(set) var lastExport: URL?
    @Published private(set) var status = "Перетащите видео сюда или нажмите «Импорт»."
    @Published var notice: Notice?
    @Published var sheet: Sheet?
    @Published private(set) var selectedClip: UUID?
    @Published private(set) var selectedLayer: UUID?
    @Published private(set) var previewMode = PreviewMode.timeline
    @Published private(set) var previewStatus = ""
    @Published private(set) var previewNative = false
    @Published private(set) var previewDuration = 0.0
    @Published private(set) var previewReady = false
    @Published private(set) var sourceFrame = 0
    @Published private(set) var still: NSImage?
    @Published private(set) var loadingStill = false
    @Published private(set) var stillError: String?
    /// Timeline scale as a multiple of "whole project fits the window".
    @Published var zoom = 1.0
    @Published var snapping = true
    /// The inspector shows project settings instead of the selection.
    @Published var inspectingProject = false
    /// The viewer shows the selected clip's source frame with a crop frame to drag.
    @Published private(set) var cropping = false

    let player = AVPlayer()
    let transport = Transport()
    let cropDraft = CropDraft()
    weak var window: NSWindow?
    private let tools = MediaTools()
    private var timeObserver: Any?
    private var playerObservation: NSKeyValueObservation?
    private var itemObservation: NSKeyValueObservation?
    private var undoStack: [(Project, String, Bool)] = []
    private var redoStack: [(Project, String, Bool)] = []
    private var operation: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?
    private var stillTask: Task<Void, Never>?
    private var autosaveTask: Task<Void, Never>?
    /// Bumped on every schedule and clear, so a write that finishes late can't bring back a cleared file.
    private var autosaveGeneration = 0
    private var stillURL: URL?
    private var pendingSeeks = 0
    private var previewURL: URL?

    init() {
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                // While the item is swapped or a seek is in flight, the player reports stale times.
                guard let self, self.previewMode == .timeline, self.previewReady, self.pendingSeeks == 0,
                      time.seconds.isFinite else { return }
                self.transport.playhead = min(max(0, time.seconds), self.previewDuration)
            }
        }
        playerObservation = player.observe(\.rate, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self else { return }
                self.transport.rate = self.player.rate
                self.transport.playing = self.player.rate != 0
            }
        }
    }

    var playhead: Double { transport.playhead }
    var playing: Bool { transport.playing }
    var clip: Clip? { project.clips.first { $0.id == selectedClip } }
    var layer: AudioLayer? { project.layers.first { $0.id == selectedLayer } }
    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }
    var hasSelection: Bool { clip != nil || layer != nil }
    /// Commands that change the edit or move the playhead stay off while a sheet is open.
    var canEdit: Bool { canNavigate && busy == nil }
    /// Bare-key transport shortcuts must not reach the editor while a sheet or alert takes input.
    var canNavigate: Bool { sheet == nil && notice == nil }

    // MARK: - Edits

    func edit(_ title: String, rebuild: Bool = true, _ update: (inout Project) -> Void) {
        var next = project
        update(&next)
        guard next != project else { return }
        do { try next.validate() }
        catch { show(error); return }
        undoStack.append((project, title, rebuild))
        if undoStack.count > 100 { undoStack.removeFirst() }
        redoStack.removeAll()
        commit(next, title: title, rebuild: rebuild)
    }

    func undo() {
        guard let (previous, title, rebuild) = undoStack.popLast() else { return }
        redoStack.append((project, title, rebuild))
        commit(previous, title: "Отмена: \(title)", rebuild: rebuild)
        status = "Отменено: \(title)"
    }

    func redo() {
        guard let (next, title, rebuild) = redoStack.popLast() else { return }
        undoStack.append((project, title, rebuild))
        commit(next, title: "Повтор: \(title)", rebuild: rebuild)
        status = "Повторено: \(title)"
    }

    private func commit(_ next: Project, title: String, rebuild: Bool) {
        var next = next
        next.history = project.history + [HistoryEntry(title)]
        project = next
        dirty = true
        if clip == nil { selectedClip = nil }
        if layer == nil { selectedLayer = nil }
        scheduleAutosave()
        if rebuild {
            refreshPreview()
            if previewMode == .source { selectFrame(sourceFrame) }
        }
    }

    func change<T>(_ id: UUID, _ key: WritableKeyPath<Clip, T>, _ value: T, title: String) {
        edit(title) { project in
            guard let index = project.clips.firstIndex(where: { $0.id == id }) else { return }
            project.clips[index][keyPath: key] = value
        }
    }

    func change<T>(_ id: UUID, _ key: WritableKeyPath<AudioLayer, T>, _ value: T, title: String) {
        edit(title) { project in
            guard let index = project.layers.firstIndex(where: { $0.id == id }) else { return }
            project.layers[index][keyPath: key] = value
        }
    }

    func clipTrack(_ id: UUID, index: Int, mix: TrackMix) {
        edit("Настроена дорожка клипа") { project in
            guard let clip = project.clips.firstIndex(where: { $0.id == id }),
                  project.clips[clip].audio.indices.contains(index) else { return }
            project.clips[clip].audio[index] = mix
        }
    }

    func trimClip(_ id: UUID, in inFrame: Int, out outFrame: Int) {
        edit("Обрезка клипа") { project in
            guard let index = project.clips.firstIndex(where: { $0.id == id }) else { return }
            project.clips[index].inFrame = inFrame
            project.clips[index].outFrame = outFrame
        }
    }

    func placeLayer(_ id: UUID, offset: Double, trimStart: Double, trimEnd: Double, title: String) {
        edit(title) { project in
            guard let index = project.layers.firstIndex(where: { $0.id == id }) else { return }
            project.layers[index].offset = max(0, offset)
            project.layers[index].trimStart = trimStart
            project.layers[index].trimEnd = trimEnd
        }
    }

    func toggleMute(_ layer: AudioLayer) {
        change(layer.id, \.mix.muted, !layer.mix.muted, title: layer.mix.muted ? "Включён звук дорожки" : "Выключен звук дорожки")
    }

    func removeClip(_ id: UUID) {
        edit("Удалён клип") { $0.clips.removeAll { $0.id == id } }
    }

    func removeLayer(_ id: UUID) {
        edit("Удалена аудиодорожка") { $0.layers.removeAll { $0.id == id } }
    }

    func moveClip(_ id: UUID, by offset: Int) {
        guard let index = project.clips.firstIndex(where: { $0.id == id }) else { return }
        moveClip(id, to: index + offset)
    }

    /// Moves a clip so that it ends up at `target` in the resulting order.
    func moveClip(_ id: UUID, to target: Int) {
        edit("Изменён порядок клипов") { project in
            guard let index = project.clips.firstIndex(where: { $0.id == id }),
                  project.clips.indices.contains(target), target != index else { return }
            project.clips.insert(project.clips.remove(at: index), at: target)
        }
    }

    func split() {
        if let layer {
            guard let (head, tail) = layer.split(at: playhead) else {
                status = "Поставьте плейхед внутрь выбранной аудиодорожки, чтобы разделить её."
                return
            }
            edit("Разделена аудиодорожка") { project in
                guard let index = project.layers.firstIndex(where: { $0.id == layer.id }) else { return }
                project.layers[index] = head
                project.layers.insert(tail, at: index + 1)
            }
            selectedLayer = tail.id
            return
        }
        // frameAtPlayhead clamps to the last frame; past the clip's real end there is nothing to cut.
        guard let (clip, frame) = frameAtPlayhead(),
              let start = zip(project.clips, project.clipStarts).first(where: { $0.0.id == clip.id })?.1,
              playhead < start + clip.duration - 0.000_001,
              let (head, tail) = clip.split(at: frame) else {
            status = "Поставьте плейхед внутрь клипа, чтобы разделить его."
            return
        }
        edit("Разделён клип") { project in
            guard let index = project.clips.firstIndex(where: { $0.id == clip.id }) else { return }
            project.clips[index] = head
            project.clips.insert(tail, at: index + 1)
        }
        selectedClip = tail.id
        selectedLayer = nil
    }

    func deleteSelection() {
        if let layer { removeLayer(layer.id) }
        else if let clip { removeClip(clip.id) }
    }

    func duplicateSelection() {
        if let layer {
            var copy = layer
            copy.id = UUID()
            copy.offset = layer.offset + layer.length
            edit("Дублирована аудиодорожка") { $0.layers.append(copy) }
            selectedLayer = copy.id
        } else if let clip, let index = project.clips.firstIndex(where: { $0.id == clip.id }) {
            var copy = clip
            copy.id = UUID()
            edit("Дублирован клип") { $0.clips.insert(copy, at: index + 1) }
            selectedClip = copy.id
        }
    }

    // MARK: - Selection

    func select(_ clip: Clip) {
        let changed = selectedClip != clip.id
        selectedClip = clip.id
        selectedLayer = nil
        inspectingProject = false
        if previewMode == .source, changed { selectFrame(frame(of: clip) ?? clip.inFrame) }
    }

    func select(_ layer: AudioLayer) {
        if cropping { endCrop() }
        selectedLayer = layer.id
        selectedClip = nil
        inspectingProject = false
        if previewMode == .source { usePreview(.timeline) }
    }

    /// Opens the selection tab; with nothing selected, picks the clip under the playhead.
    func inspectSelection() {
        if !hasSelection, let (clip, _) = frameAtPlayhead() { select(clip) }
        inspectingProject = !hasSelection
    }

    func deselect() {
        selectedClip = nil
        selectedLayer = nil
        if cropping { endCrop() }
    }

    // MARK: - Crop

    /// Crop happens on the source frame, before rotation and scaling, like in other editors.
    func beginCrop() {
        if clip == nil, let (current, _) = frameAtPlayhead() { select(current) }
        guard clip != nil, sheet == nil else { return }
        cropping = true
        inspectingProject = false
        usePreview(.source)
    }

    func endCrop() {
        guard cropping else { return }
        cropDraft.crop = nil
        cropping = false
        usePreview(.timeline)
    }

    func setCrop(_ crop: Crop) {
        guard let clip else { return }
        change(clip.id, \.crop, crop, title: crop == Crop() ? "Сброшен кроп" : "Кроп клипа")
    }

    /// Takes keyboard focus away from text fields so that editing shortcuts reach the timeline.
    func releaseFocus() {
        if window?.firstResponder is NSText { window?.makeFirstResponder(nil) }
    }

    // MARK: - Import

    enum ImportKind: Sendable { case audio, replace, auto }

    func importMedia() {
        let types = [UTType.movie, .audio] + Project.supportedVideo.compactMap { UTType(filenameExtension: $0) }
        importFiles(openFiles(title: "Импорт медиа", types: types, multiple: true), kind: .auto)
    }

    func importAudio(replace: Bool) {
        let types = [UTType.audio, .movie] + Project.supportedVideo.compactMap { UTType(filenameExtension: $0) }
        importFiles(openFiles(title: replace ? "Заменить звук" : "Добавить аудиодорожку", types: types,
                              multiple: !replace), kind: replace ? .replace : .audio)
    }

    func importFiles(_ urls: [URL], kind: ImportKind) {
        guard !urls.isEmpty, busy == nil else { return }
        let tools = tools
        busy = "Подготовка импорта…"
        operation = Task { [weak self] in
            defer { self?.finishOperation() }
            do {
                var media: [Media] = []
                var errors: [String] = []
                for (index, url) in urls.enumerated() {
                    try Task.checkCancellation()
                    let label = "Импорт \(index + 1)/\(urls.count): \(url.lastPathComponent)"
                    self?.busy = label
                    // Formats without a frame table are decoded once to find every frame; that can take a while.
                    let indexing: @Sendable (Double) -> Void = { [weak self] value in
                        let percent = Int(value * 100)
                        Task { @MainActor in
                            guard let self, self.busy?.hasPrefix(label) == true else { return }
                            self.busy = "\(label) — индексация кадров \(percent)%"
                        }
                    }
                    do {
                        let item = try await Self.background {
                            guard url.isFileURL else { throw MediaError.invalid("Поддерживаются только локальные файлы.") }
                            let isVideo = kind == .auto && (Project.supportedVideo.contains(url.pathExtension.lowercased()) ||
                                UTType(filenameExtension: url.pathExtension)?.conforms(to: .movie) == true)
                            let item = try tools.probe(url, indexVideo: isVideo, progress: indexing)
                            guard isVideo ? !item.frameTimes.isEmpty : !item.audio.isEmpty else {
                                throw MediaError.invalid(isVideo ? "Видеодорожка не найдена." : "Аудиодорожка не найдена.")
                            }
                            return item
                        }
                        media.append(item)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        errors.append("\(url.lastPathComponent): \(error.localizedDescription)")
                    }
                }
                try Task.checkCancellation()
                guard let self else { return }
                let clips = media.filter { !$0.frameTimes.isEmpty }.map(Clip.init)
                let end = self.project.duration
                let layers = media.filter(\.frameTimes.isEmpty).map { item in
                    var layer = AudioLayer(media: item)
                    // Dropped sound starts at the playhead, like in most editors.
                    if kind != .replace, !self.project.clips.isEmpty { layer.offset = min(self.playhead, end) }
                    return layer
                }
                if !media.isEmpty {
                    self.edit(kind == .replace ? "Заменён звук" : "Добавлено файлов: \(media.count)") { project in
                        if kind == .replace {
                            for index in project.clips.indices {
                                for track in project.clips[index].audio.indices { project.clips[index].audio[track].muted = true }
                            }
                            project.layers.removeAll()
                        }
                        project.clips += clips
                        project.layers += layers
                    }
                }
                if !errors.isEmpty { self.notice = Notice(message: errors.joined(separator: "\n\n")) }
                self.status = media.isEmpty ? "Ни один файл не добавлен." : "Добавлено файлов: \(media.count)"
            } catch is CancellationError {
                self?.status = "Импорт отменён."
            } catch { self?.show(error) }
        }
    }

    func chooseLogo() {
        guard let url = openFiles(title: "Выбрать PNG-логотип", types: [.png]).first else { return }
        edit("Добавлен логотип") { $0.logo = Logo(url: url) }
    }

    // MARK: - Transport

    func usePreview(_ mode: PreviewMode) {
        guard previewMode != mode else { return }
        previewMode = mode
        if mode == .source {
            player.pause()
            player.currentItem?.cancelPendingSeeks()
            // The source viewer shows the selected clip; only with nothing selected does it take the one under the playhead.
            if let clip {
                selectFrame(frame(of: clip) ?? clip.inFrame)
            } else if let (current, frame) = frameAtPlayhead() {
                select(current)
                selectFrame(frame)
            }
        } else {
            cropping = false
            stillTask?.cancel()
            loadingStill = false
            seek(playhead)
        }
    }

    func togglePlayback() {
        guard previewReady else { return }
        if previewMode == .source { usePreview(.timeline) }
        if playing { player.pause() }
        else {
            if playhead >= previewDuration - 0.001 { seek(0) }
            player.play()
        }
    }

    /// J/K/L: each press in the same direction doubles the speed, up to 8×.
    func shuttle(_ direction: Int) {
        guard previewReady else { return }
        if previewMode == .source { usePreview(.timeline) }
        guard direction != 0 else { player.pause(); return }
        if direction < 0, player.currentItem?.canPlayReverse != true {
            step(-1)
            return
        }
        let current = player.rate
        let speed: Float = current != 0 && (current > 0) == (direction > 0) ? min(8, abs(current) * 2) : 1
        if direction > 0, playhead >= previewDuration - 0.001 { seek(0) }
        player.rate = speed * Float(direction)
    }

    func seek(_ seconds: Double) {
        transport.playhead = max(0, min(seconds, previewReady ? previewDuration : project.duration))
        guard previewReady else { return }
        pendingSeeks += 1
        player.seek(to: CMTime(seconds: playhead, preferredTimescale: 600_000), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in self?.pendingSeeks -= 1 }
        }
    }

    /// Moves the playhead to the frame boundary nearest to `seconds`.
    func scrub(to seconds: Double) {
        if previewMode == .source { usePreview(.timeline) }
        if playing { player.pause() }
        seek((seconds * project.outputFPS).rounded() / project.outputFPS)
    }

    func step(_ frames: Int) {
        if previewMode == .source { selectFrame(sourceFrame + frames) }
        else {
            player.pause()
            let frame = (playhead * project.outputFPS).rounded()
            seek((frame + Double(frames)) / project.outputFPS)
        }
    }

    func jumpToEdit(_ direction: Int) {
        if previewMode == .source { usePreview(.timeline) }
        player.pause()
        let points = project.editPoints
        let target = direction > 0 ? points.first { $0 > playhead + 0.000_5 } : points.last { $0 < playhead - 0.000_5 }
        seek(target ?? (direction > 0 ? project.duration : 0))
    }

    func seekToEnd(_ end: Bool) {
        if previewMode == .source { usePreview(.timeline) }
        player.pause()
        seek(end ? project.duration : 0)
    }

    func zoom(by factor: Double) {
        zoom = min(Self.maximumZoom, max(1, zoom * factor))
    }

    func selectFrame(_ frame: Int) {
        stillTask?.cancel()
        stillError = nil
        if stillURL != clip?.media.url {
            still = nil
            stillURL = clip?.media.url
        }
        guard let clip, !clip.media.frameTimes.isEmpty else {
            loadingStill = false
            return
        }
        loadingStill = true
        sourceFrame = min(max(0, frame), clip.media.frameTimes.count - 1)
        let media = clip.media
        let frame = sourceFrame
        let tools = tools
        stillTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(90))
                let native: CGImage?
                do {
                    native = try await NativePreview.sourceFrame(media, frame: frame)
                } catch {
                    try Task.checkCancellation()
                    NSLog("VibeCut: native source frame unavailable: %@", error.localizedDescription)
                    native = nil
                }
                let image: NSImage
                if let native {
                    image = NSImage(cgImage: native, size: NSSize(width: native.width, height: native.height))
                } else {
                    let data = try await Self.background { try tools.still(media, frame: frame) }
                    guard let decoded = NSImage(data: data) else { throw MediaError.invalid("Не удалось прочитать кадр.") }
                    image = decoded
                }
                try Task.checkCancellation()
                self?.still = image
                self?.loadingStill = false
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self?.still = nil
                self?.loadingStill = false
                self?.stillError = error.localizedDescription
            }
        }
    }

    func mark(_ isIn: Bool) {
        let target = previewMode == .source ? clip.map { ($0, sourceFrame) } : frameAtPlayhead()
        guard let (clip, frame) = target else { return }
        if isIn {
            change(clip.id, \.inFrame, frame, title: "Установлена точка входа")
        } else {
            change(clip.id, \.outFrame, frame + 1, title: "Установлена точка выхода")
        }
    }

    /// The source frame under the playhead, when the playhead is inside `clip`.
    private func frame(of clip: Clip) -> Int? {
        guard let (current, frame) = frameAtPlayhead(), current.id == clip.id else { return nil }
        return frame
    }

    private func frameAtPlayhead() -> (Clip, Int)? {
        for (clip, start) in zip(project.clips, project.clipStarts) {
            let end = start + project.timelineDuration(of: clip)
            if playhead < end || clip.id == project.clips.last?.id {
                let time = max(0, playhead - start) * clip.speed + clip.media.time(at: clip.inFrame)
                return (clip, min(clip.outFrame - 1, clip.media.frame(at: time + 0.000_001)))
            }
        }
        return nil
    }

    // MARK: - Preview

    func refreshPreview(force: Bool = false) {
        previewTask?.cancel()
        defer { if project.clips.isEmpty { transport.playhead = 0 } }
        player.pause()
        itemObservation = nil
        player.replaceCurrentItem(with: nil)
        removePreview(previewURL)
        previewURL = nil
        previewReady = false
        previewNative = false
        previewDuration = 0
        guard !project.clips.isEmpty else { previewStatus = ""; return }
        transport.playhead = min(playhead, project.duration)
        let url = FileManager.default.temporaryDirectory.appending(path: "VibeCut-preview-\(UUID()).mp4")
        let snapshot = project
        let tools = tools
        previewStatus = force ? "Сборка прокси…" : "Подготовка предпросмотра…"
        previewTask = Task { [weak self] in
            do {
                if !force {
                    do {
                        if let item = try await NativePreview.make(snapshot) {
                            try Task.checkCancellation()
                            self?.installPreview(item, duration: snapshot.duration, native: true)
                            return
                        }
                    } catch is CancellationError { throw CancellationError() }
                    catch { NSLog("VibeCut: native preview unavailable: %@", error.localizedDescription) }
                    try Task.checkCancellation()
                    guard snapshot.duration <= 120 else {
                        self?.previewStatus = "Для этого длинного таймлайна нажмите «Собрать прокси»."
                        return
                    }
                    self?.previewStatus = "Сборка прокси…"
                    try await Task.sleep(for: .milliseconds(330))
                }
                try await Self.background { try tools.render(snapshot, to: url, preview: true) }
                try Task.checkCancellation()
                guard let self else { Self.removeFile(url); return }
                self.previewURL = url
                self.installPreview(AVPlayerItem(url: url), duration: snapshot.duration, native: false)
            } catch is CancellationError {
                Self.removeFile(url)
            } catch {
                Self.removeFile(url)
                self?.previewStatus = error.localizedDescription
            }
        }
    }

    private func installPreview(_ item: AVPlayerItem, duration: Double, native: Bool) {
        previewDuration = duration
        player.replaceCurrentItem(with: item)
        previewReady = true
        previewNative = native
        seek(playhead)
        previewStatus = native ? "Нативное превью" : "Прокси · до \(MediaTools.proxyPreviewLongEdge) px"
        itemObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            Task { @MainActor in
                guard let self, self.player.currentItem === item else { return }
                if native, duration <= 120 { self.refreshPreview(force: true) }
                else {
                    self.previewReady = false
                    self.previewStatus = item.error?.localizedDescription ?? "Не удалось воспроизвести превью."
                }
            }
        }
    }

    // MARK: - Export

    func export(_ output: Output) {
        guard busy == nil, !project.clips.isEmpty,
              let url = saveFile(name: suggestedName + ".\(output.rawValue)", type: UTType(filenameExtension: output.rawValue))
        else { return }
        let snapshot = project
        let tools = tools
        runExport(to: url, title: "Экспорт \(output.rawValue.uppercased())") { progress in
            try tools.render(snapshot, to: url, as: output, progress: progress)
        }
    }

    func remux(_ media: Media, keeping tracks: Set<Int>) {
        guard busy == nil, let url = saveFile(name: media.url.deletingPathExtension().lastPathComponent + "-tracks.mkv",
                                             type: UTType(filenameExtension: "mkv")) else { return }
        let tools = tools
        runExport(to: url, title: "Удаление дорожек без перекодирования", reportsProgress: false) { _ in
            try tools.remux(media, keeping: tracks, to: url)
        }
    }

    private var suggestedName: String {
        projectURL.map { $0.deletingPathExtension().deletingPathExtension().lastPathComponent } ?? "Монтаж"
    }

    private func runExport(to url: URL, title: String, reportsProgress: Bool = true,
                           work: @escaping @Sendable (@escaping @Sendable (Double) -> Void) throws -> Void) {
        busy = "\(title)…"
        lastExport = nil
        progress = reportsProgress ? 0 : nil
        progressStarted = Date()
        let report: @Sendable (Double) -> Void = { [weak self] value in
            Task { @MainActor in
                guard let self, self.progress != nil else { return }
                self.progress = max(self.progress ?? 0, value)
            }
        }
        operation = Task { [weak self] in
            defer { self?.finishOperation() }
            do {
                try await Self.background { try work(report) }
                self?.status = "Готово: \(url.lastPathComponent)"
                self?.lastExport = url
                self?.project.history.append(HistoryEntry("\(title): \(url.lastPathComponent)"))
                NSSound(named: "Glass")?.play()
            } catch is CancellationError {
                self?.status = "Экспорт отменён."
            } catch { self?.show(error) }
        }
    }

    func cancelOperation() { operation?.cancel() }


    func revealExport() {
        if let lastExport { NSWorkspace.shared.activateFileViewerSelecting([lastExport]) }
    }

    // MARK: - Projects

    func saveProject(asNew: Bool = false) {
        guard let url = (asNew ? nil : projectURL) ?? saveFile(name: suggestedName + ".vibecut.json", type: .json) else { return }
        do {
            let sources = project.clips.map(\.media.url) + project.layers.map(\.media.url) + [project.logo?.url].compactMap { $0 }
            guard !sources.contains(where: { $0.resolvingSymlinksInPath().standardizedFileURL == url.resolvingSymlinksInPath().standardizedFileURL }) else {
                throw MediaError.invalid("Нельзя сохранить проект поверх исходника.")
            }
            try Self.encode(project).write(to: url, options: .atomic)
            projectURL = url
            dirty = false
            clearAutosave()
            status = "Проект сохранён: \(url.lastPathComponent)"
        } catch { show(error) }
    }

    func openProject() {
        guard busy == nil, confirmDiscard(), let url = openFiles(title: "Открыть проект", types: [.json]).first else { return }
        do {
            let next = try JSONDecoder().decode(Project.self, from: Data(contentsOf: url))
            try next.validate()
            reset(next, url: url)
            status = "Открыт проект: \(url.lastPathComponent)"
        } catch { show(error) }
    }

    func newProject() {
        guard busy == nil, confirmDiscard() else { return }
        reset(Project(), url: nil)
        status = "Новый проект."
    }

    private func reset(_ project: Project, url: URL?) {
        self.project = project
        projectURL = url
        dirty = false
        clearAutosave()
        undoStack.removeAll()
        redoStack.removeAll()
        deselect()
        transport.playhead = 0
        zoom = 1
        usePreview(.timeline)
        refreshPreview()
    }

    private func confirmDiscard() -> Bool {
        guard dirty else { return true }
        let alert = NSAlert()
        alert.messageText = "Сохранить текущий проект?"
        alert.addButton(withTitle: "Сохранить")
        alert.addButton(withTitle: "Не сохранять")
        alert.addButton(withTitle: "Отмена")
        switch alert.runModal() {
        case .alertFirstButtonReturn: saveProject(); return !dirty
        case .alertSecondButtonReturn: return true
        default: return false
        }
    }

    func mayQuit() -> Bool {
        guard confirmDiscard() else { return false }
        clearAutosave()
        return true
    }

    // MARK: - Autosave

    private struct Autosave: Codable {
        var project: Project
        var projectURL: URL?
        var date = Date()
    }

    private nonisolated static var autosaveURL: URL {
        URL.applicationSupportDirectory.appending(path: "VibeCut/Autosave.json")
    }

    private func scheduleAutosave() {
        autosaveTask?.cancel()
        autosaveGeneration += 1
        let generation = autosaveGeneration
        let snapshot = Autosave(project: project, projectURL: projectURL)
        autosaveTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(2))
                let data = try await Self.background { try Self.encode(snapshot) }
                // The write runs on the main actor, so it can't interleave with clearAutosave.
                guard let self, generation == self.autosaveGeneration else { return }
                let url = Self.autosaveURL
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
            } catch is CancellationError {
            } catch { NSLog("VibeCut: autosave failed: %@", error.localizedDescription) }
        }
    }

    private func clearAutosave() {
        autosaveTask?.cancel()
        autosaveTask = nil
        autosaveGeneration += 1
        try? FileManager.default.removeItem(at: Self.autosaveURL)
    }

    /// Offers to bring back an edit that was not saved before the app quit unexpectedly.
    func offerRecovery() {
        guard let data = try? Data(contentsOf: Self.autosaveURL) else { return }
        guard let saved = try? JSONDecoder().decode(Autosave.self, from: data), (try? saved.project.validate()) != nil else {
            clearAutosave()
            return
        }
        let alert = NSAlert()
        alert.messageText = "Восстановить несохранённый монтаж?"
        alert.informativeText = "VibeCut закрылся, не сохранив изменения от "
            + saved.date.formatted(date: .abbreviated, time: .shortened) + "."
        alert.addButton(withTitle: "Восстановить")
        alert.addButton(withTitle: "Удалить")
        guard alert.runModal() == .alertFirstButtonReturn else { clearAutosave(); return }
        reset(saved.project, url: saved.projectURL)
        dirty = true
        scheduleAutosave()
        status = "Монтаж восстановлен. Сохраните проект, чтобы не потерять его."
    }

    func close() {
        cancelOperation()
        previewTask?.cancel()
        stillTask?.cancel()
        player.pause()
        itemObservation = nil
        player.replaceCurrentItem(with: nil)
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        playerObservation = nil
        removePreview(previewURL)
        previewURL = nil
    }

    // MARK: - Helpers

    private func openFiles(title: String, types: [UTType], multiple: Bool = false) -> [URL] {
        let panel = NSOpenPanel()
        panel.title = title
        panel.allowedContentTypes = types
        panel.allowsMultipleSelection = multiple
        return panel.runModal() == .OK ? panel.urls : []
    }

    private func saveFile(name: String, type: UTType?) -> URL? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        if let type { panel.allowedContentTypes = [type] }
        panel.canCreateDirectories = true
        return panel.runModal() == .OK ? panel.url : nil
    }

    private func show(_ error: Error) { notice = Notice(message: error.localizedDescription) }

    private func finishOperation() {
        busy = nil
        progress = nil
        progressStarted = nil
        operation = nil
    }

    private func removePreview(_ url: URL?) {
        if let url { Self.removeFile(url) }
    }

    private nonisolated static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    private nonisolated static func removeFile(_ url: URL) {
        if FileManager.default.fileExists(atPath: url.path) {
            do { try FileManager.default.removeItem(at: url) }
            catch { NSLog("VibeCut: preview cleanup failed: %@", error.localizedDescription) }
        }
    }

    private nonisolated static func background<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        let task = Task.detached(priority: .userInitiated, operation: work)
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
}
