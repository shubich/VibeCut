import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers
import VibeCutCore

@MainActor
final class Editor: ObservableObject {
    enum PreviewMode: String, CaseIterable {
        case timeline = "Таймлайн", source = "Кадр исходника"
    }

    struct Notice: Identifiable {
        let id = UUID()
        let message: String
    }

    @Published private(set) var project = Project()
    @Published private(set) var projectURL: URL?
    @Published private(set) var dirty = false
    @Published private(set) var busy: String?
    @Published private(set) var status = "Перетащите видео сюда или нажмите «Видео»."
    @Published var notice: Notice?
    @Published var selectedClip: UUID?
    @Published var selectedLayer: UUID?
    @Published private(set) var previewMode = PreviewMode.timeline
    @Published private(set) var previewStatus = ""
    @Published private(set) var previewDuration = 0.0
    @Published private(set) var previewReady = false
    @Published private(set) var playhead = 0.0
    @Published private(set) var sourceFrame = 0
    @Published private(set) var still: NSImage?
    @Published private(set) var loadingStill = false
    @Published private(set) var stillError: String?
    @Published private(set) var playing = false

    let player = AVPlayer()
    private let tools = MediaTools()
    private var timeObserver: Any?
    private var playerObservation: NSKeyValueObservation?
    private var itemObservation: NSKeyValueObservation?
    private var undoStack: [(Project, String, Bool)] = []
    private var redoStack: [(Project, String, Bool)] = []
    private var operation: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?
    private var stillTask: Task<Void, Never>?
    private var stillURL: URL?
    private var previewURL: URL?

    init() {
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.previewMode == .timeline, time.seconds.isFinite else { return }
                self.playhead = time.seconds
            }
        }
        playerObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self else { return }
                self.playing = self.player.timeControlStatus == .playing
            }
        }
    }

    var clip: Clip? { project.clips.first { $0.id == selectedClip } }
    var layer: AudioLayer? { project.layers.first { $0.id == selectedLayer } }
    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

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
    }

    func redo() {
        guard let (next, title, rebuild) = redoStack.popLast() else { return }
        undoStack.append((project, title, rebuild))
        commit(next, title: "Повтор: \(title)", rebuild: rebuild)
    }

    private func commit(_ next: Project, title: String, rebuild: Bool) {
        var next = next
        next.history = project.history + [HistoryEntry(title)]
        project = next
        dirty = true
        if clip == nil { selectedClip = project.clips.first?.id }
        if layer == nil { selectedLayer = nil }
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

    func removeClip(_ id: UUID) {
        edit("Удалён клип") { $0.clips.removeAll { $0.id == id } }
    }

    func moveClip(_ id: UUID, by offset: Int) {
        edit("Изменён порядок клипов") { project in
            guard let index = project.clips.firstIndex(where: { $0.id == id }),
                  project.clips.indices.contains(index + offset) else { return }
            project.clips.swapAt(index, index + offset)
        }
    }

    func select(_ clip: Clip) {
        selectedClip = clip.id
        selectedLayer = nil
        let start = project.clips.prefix(while: { $0.id != clip.id }).reduce(0) { $0 + project.timelineDuration(of: $1) }
        seek(start)
        if previewMode == .source { selectFrame(clip.inFrame) }
    }

    func select(_ layer: AudioLayer) {
        selectedLayer = layer.id
        if previewMode == .source { usePreview(.timeline) }
        seek(layer.offset)
    }

    func importVideo() {
        importFiles(openFiles(title: "Добавить видео", types: [.movie] + Project.supportedVideo.compactMap { UTType(filenameExtension: $0) },
                              multiple: true), kind: .video)
    }

    func importAudio(replace: Bool) {
        let types = [UTType.audio, .movie] + Project.supportedVideo.compactMap { UTType(filenameExtension: $0) }
        importFiles(openFiles(title: replace ? "Заменить звук" : "Добавить аудиодорожку", types: types,
                              multiple: !replace), kind: replace ? .replace : .audio)
    }

    enum ImportKind: Sendable { case video, audio, replace, drop }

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
                    self?.busy = "Импорт \(index + 1)/\(urls.count): \(url.lastPathComponent)"
                    do {
                        let item = try await Self.background {
                            guard url.isFileURL else { throw MediaError.invalid("Поддерживаются только локальные файлы.") }
                            let isVideo = kind == .video ||
                                (kind == .drop && (Project.supportedVideo.contains(url.pathExtension.lowercased()) ||
                                    UTType(filenameExtension: url.pathExtension)?.conforms(to: .movie) == true))
                            let item = try tools.probe(url, indexVideo: isVideo)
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
                let layers = media.filter(\.frameTimes.isEmpty).map(AudioLayer.init)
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

    func usePreview(_ mode: PreviewMode) {
        guard previewMode != mode else { return }
        previewMode = mode
        if mode == .source {
            player.pause()
            player.currentItem?.cancelPendingSeeks()
            if let (current, frame) = frameAtPlayhead() {
                selectedClip = current.id
                selectedLayer = nil
                selectFrame(frame)
            } else if let clip {
                selectFrame(clip.inFrame)
            }
        } else {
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

    func seek(_ seconds: Double) {
        playhead = max(0, min(seconds, previewReady ? previewDuration : project.duration))
        guard previewReady else { return }
        player.seek(to: CMTime(seconds: playhead, preferredTimescale: 600_000), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func step(_ direction: Int) {
        if previewMode == .source { selectFrame(sourceFrame + direction) }
        else {
            player.pause()
            let frame = (playhead * project.outputFPS).rounded()
            seek((frame + Double(direction)) / project.outputFPS)
        }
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

    private func frameAtPlayhead() -> (Clip, Int)? {
        var start = 0.0
        for clip in project.clips {
            let end = start + project.timelineDuration(of: clip)
            if playhead < end || clip.id == project.clips.last?.id {
                let time = max(0, playhead - start) * clip.speed + clip.media.time(at: clip.inFrame)
                return (clip, min(clip.outFrame - 1, clip.media.frame(at: time + 0.000_001)))
            }
            start = end
        }
        return nil
    }

    func refreshPreview(force: Bool = false) {
        previewTask?.cancel()
        defer { if project.clips.isEmpty { playhead = 0 } }
        player.pause()
        itemObservation = nil
        player.replaceCurrentItem(with: nil)
        removePreview(previewURL)
        previewURL = nil
        previewReady = false
        previewDuration = 0
        guard !project.clips.isEmpty else { previewStatus = ""; return }
        playhead = min(playhead, project.duration)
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

    func export(_ output: Output) {
        guard busy == nil, !project.clips.isEmpty,
              let url = saveFile(name: "Монтаж.\(output.rawValue)", type: UTType(filenameExtension: output.rawValue)) else { return }
        let snapshot = project
        let tools = tools
        runExport(to: url, title: "Экспорт \(output.rawValue.uppercased())") { try tools.render(snapshot, to: url, as: output) }
    }

    func remux(_ media: Media, keeping tracks: Set<Int>) {
        guard busy == nil, let url = saveFile(name: media.url.deletingPathExtension().lastPathComponent + "-tracks.mkv",
                                             type: UTType(filenameExtension: "mkv")) else { return }
        let tools = tools
        runExport(to: url, title: "Удаление дорожек без перекодирования") { try tools.remux(media, keeping: tracks, to: url) }
    }

    private func runExport(to url: URL, title: String, work: @escaping @Sendable () throws -> Void) {
        busy = "\(title)…"
        operation = Task { [weak self] in
            defer { self?.finishOperation() }
            do {
                try await Self.background(work)
                self?.status = "Готово: \(url.path)"
                self?.project.history.append(HistoryEntry("\(title): \(url.lastPathComponent)"))
                self?.dirty = true
            } catch is CancellationError {
                self?.status = "Экспорт отменён."
            } catch { self?.show(error) }
        }
    }

    func cancelOperation() { operation?.cancel() }

    func saveProject(asNew: Bool = false) {
        guard let url = (asNew ? nil : projectURL) ?? saveFile(name: "Монтаж.vibecut.json", type: .json) else { return }
        do {
            let sources = project.clips.map(\.media.url) + project.layers.map(\.media.url) + [project.logo?.url].compactMap { $0 }
            guard !sources.contains(where: { $0.resolvingSymlinksInPath().standardizedFileURL == url.resolvingSymlinksInPath().standardizedFileURL }) else {
                throw MediaError.invalid("Нельзя сохранить проект поверх исходника.")
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(project).write(to: url, options: .atomic)
            projectURL = url
            dirty = false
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
        undoStack.removeAll()
        redoStack.removeAll()
        selectedClip = project.clips.first?.id
        selectedLayer = nil
        playhead = 0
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

    func mayQuit() -> Bool { confirmDiscard() }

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
        operation = nil
    }

    private func removePreview(_ url: URL?) {
        if let url { Self.removeFile(url) }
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
