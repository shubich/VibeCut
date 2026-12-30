import AVFoundation
import SwiftUI
import VibeCutCore

/// Two players that start on the same host clock tick, so the original and the export stay frame-aligned.
@MainActor
final class ComparePlayers: ObservableObject {
    let original = AVPlayer()
    let export = AVPlayer()
    @Published private(set) var time = 0.0
    @Published private(set) var playing = false
    @Published var exportSound = true { didSet { applySound() } }
    private var observer: Any?
    private var endObserver: NSObjectProtocol?
    private(set) var length = 0.0
    private(set) var frame = 1 / 30.0

    init() {
        for player in [original, export] {
            player.automaticallyWaitsToMinimizeStalling = false
            player.actionAtItemEnd = .pause
        }
        observer = export.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] time in
            MainActor.assumeIsolated { if time.seconds.isFinite { self?.time = time.seconds } }
        }
    }

    func load(_ comparison: Comparison, fps: Double) {
        pause()
        length = comparison.length
        frame = 1 / max(1, fps)
        original.replaceCurrentItem(with: AVPlayerItem(url: comparison.original))
        export.replaceCurrentItem(with: AVPlayerItem(url: comparison.export))
        applySound()
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        // Loop the fragment: comparing usually needs several passes over the same spot.
        endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification,
                                                             object: export.currentItem, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.playing else { return }
                self.start(at: 0)
            }
        }
        seek(0)
    }

    func toggle() { playing ? pause() : start(at: time >= length - frame ? 0 : time) }

    func pause() {
        playing = false
        original.pause()
        export.pause()
        // Paused players can drift by a frame; line them up on the export's position.
        seek(export.currentTime().seconds.isFinite ? export.currentTime().seconds : time)
    }

    func seek(_ seconds: Double) {
        time = min(max(0, seconds), length)
        let target = CMTime(seconds: time, preferredTimescale: 600_000)
        for player in [original, export] { player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) }
    }

    func step(_ frames: Int) {
        if playing { pause() }
        seek(time + Double(frames) * frame)
    }

    private func start(at seconds: Double) {
        playing = true
        let target = CMTime(seconds: seconds, preferredTimescale: 600_000)
        let host = CMClockGetTime(CMClockGetHostTimeClock()) + CMTime(value: 1, timescale: 10)
        for player in [original, export] { player.setRate(1, time: target, atHostTime: host) }
    }

    private func applySound() {
        original.isMuted = exportSound
        export.isMuted = !exportSound
    }

    func stop() {
        pause()
        if let observer { export.removeTimeObserver(observer) }
        observer = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        original.replaceCurrentItem(with: nil)
        export.replaceCurrentItem(with: nil)
    }
}

enum CompareMode: String, CaseIterable { case wipe = "Шторка", side = "Рядом" }

/// Both pictures in one layer tree: the same frame rectangle for each, clipped by the wipe or by halves.
/// Zoom 1 shows one video pixel per screen pixel; scrolling pans; dragging moves the wipe.
private struct CompareSurface: NSViewRepresentable {
    let players: ComparePlayers
    let mode: CompareMode
    let zoom: Double
    let videoSize: CGSize

    final class Surface: NSView {
        let original = AVPlayerLayer()
        let export = AVPlayerLayer()
        private let left = CALayer()
        private let right = CALayer()
        private let line = CALayer()
        var mode = CompareMode.wipe { didSet { arrange() } }
        var zoom = 0.0 { didSet { if zoom != oldValue { pan = .zero }; arrange() } }
        var videoSize = CGSize(width: 16, height: 9) { didSet { arrange() } }
        private var divider: CGFloat = 0.5
        private var pan = CGSize.zero

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.backgroundColor = NSColor.black.cgColor
            layer?.masksToBounds = true
            for (holder, picture) in [(left, original), (right, export)] {
                holder.masksToBounds = true
                picture.videoGravity = .resize
                holder.addSublayer(picture)
                layer?.addSublayer(holder)
            }
            line.backgroundColor = NSColor.white.cgColor
            line.shadowOpacity = 0.6
            line.shadowRadius = 2
            layer?.addSublayer(line)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        override func layout() {
            super.layout()
            arrange()
        }

        /// The picture's rectangle inside `area`, fitted or at `zoom` × pixel size, moved by `pan`.
        private func picture(in area: CGRect) -> CGRect {
            let fit = min(area.width / videoSize.width, area.height / videoSize.height)
            let scale = zoom > 0 ? zoom / (window?.backingScaleFactor ?? 2) : fit
            let size = CGSize(width: videoSize.width * scale, height: videoSize.height * scale)
            return CGRect(x: area.midX - size.width / 2 + pan.width, y: area.midY - size.height / 2 + pan.height,
                          width: size.width, height: size.height)
        }

        private func arrange() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let bounds = self.bounds
            switch mode {
            case .wipe:
                let x = (bounds.width * divider).rounded()
                let rect = picture(in: bounds)
                left.frame = CGRect(x: 0, y: 0, width: x, height: bounds.height)
                right.frame = CGRect(x: x, y: 0, width: bounds.width - x, height: bounds.height)
                original.frame = rect
                export.frame = rect.offsetBy(dx: -x, dy: 0)
                line.frame = CGRect(x: x - 1, y: 0, width: 2, height: bounds.height)
                line.isHidden = false
            case .side:
                let half = (bounds.width - 2) / 2
                left.frame = CGRect(x: 0, y: 0, width: half, height: bounds.height)
                right.frame = CGRect(x: half + 2, y: 0, width: half, height: bounds.height)
                let rect = picture(in: CGRect(x: 0, y: 0, width: half, height: bounds.height))
                original.frame = rect
                export.frame = rect
                line.isHidden = true
            }
            CATransaction.commit()
        }

        override func mouseDown(with event: NSEvent) { moveWipe(event) }
        override func mouseDragged(with event: NSEvent) {
            if mode == .side || event.modifierFlags.contains(.option) {
                pan.width += event.deltaX
                pan.height -= event.deltaY
                arrange()
            } else {
                moveWipe(event)
            }
        }

        override func scrollWheel(with event: NSEvent) {
            guard zoom > 0 else { return super.scrollWheel(with: event) }
            pan.width += event.scrollingDeltaX
            pan.height -= event.scrollingDeltaY
            arrange()
        }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: mode == .wipe ? .resizeLeftRight : .openHand)
        }

        private func moveWipe(_ event: NSEvent) {
            guard mode == .wipe, bounds.width > 0 else { return }
            divider = min(0.98, max(0.02, convert(event.locationInWindow, from: nil).x / bounds.width))
            arrange()
        }
    }

    func makeNSView(context: Context) -> Surface {
        let view = Surface()
        view.original.player = players.original
        view.export.player = players.export
        return view
    }

    func updateNSView(_ view: Surface, context: Context) {
        view.mode = mode
        view.zoom = zoom
        view.videoSize = videoSize
        view.window?.invalidateCursorRects(for: view)
    }
}

struct ComparisonView: View {
    @Environment(\.dismiss) private var dismiss
    let project: Project
    @State private var start: Double
    @StateObject private var players = ComparePlayers()
    @State private var result: Comparison?
    @State private var failure: String?
    @State private var progress = 0.0
    @State private var building = 0
    @State private var mode = CompareMode.wipe
    @State private var zoom = 0.0
    private let directory = URL.temporaryDirectory.appending(path: "VibeCut-compare-\(UUID())")
    nonisolated private static let length = 4.0

    init(project: Project, start: Double) {
        self.project = project
        _start = State(initialValue: max(0, min(start, project.duration - Self.length)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            ZStack(alignment: .top) {
                if let result {
                    CompareSurface(players: players, mode: mode, zoom: zoom,
                                   videoSize: CGSize(width: result.width, height: result.height))
                    labels
                } else {
                    Color.black
                    VStack(spacing: 10) {
                        if let failure {
                            Label(failure, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        } else {
                            ProgressView(value: progress).frame(width: 240)
                            Text("Кодирую фрагмент с настройками экспорта и эталон…").foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .clipShape(.rect(cornerRadius: 6))
            controls
        }
        .padding(16)
        .frame(minWidth: 900, idealWidth: 1100, minHeight: 640, idealHeight: 760)
        .task(id: building) { await build() }
        .onDisappear {
            players.stop()
            try? FileManager.default.removeItem(at: directory)
        }
    }

    // MARK: Parts

    private var header: some View {
        let settings = project.encoding
        let frame = project.frameSize()
        let level = QualityLevel.exact(settings.quality, codec: settings.codec)?.title.lowercased() ?? "CRF \(settings.quality)"
        return HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Сравнение с оригиналом").font(.title2.weight(.semibold))
                Text("Экспорт: \(frame.width) × \(frame.height) · \(settings.lossless ? "без потерь" : "\(settings.codec.rawValue), \(level)")"
                     + (result.map { " · " + Format.bitrate(Int(Double($0.exportBytes) * 8 / max(0.1, $0.length))) } ?? ""))
                    .font(.callout.monospacedDigit())
                if let result {
                    Text("Оригинал: \(result.width) × \(result.height), тот же монтаж в ProRes 422 HQ — практически без потерь")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if let result {
                VStack(alignment: .trailing, spacing: 4) {
                    Text(result.grade.title).font(.headline).foregroundStyle(color(result.grade))
                    Text([result.vmaf.map { "VMAF " + $0.formatted(.number.precision(.fractionLength(1))) },
                          result.ssim.map { "SSIM " + $0.formatted(.number.precision(.fractionLength(3))) }]
                        .compactMap { $0 }.joined(separator: " · "))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .help("VMAF 0–100: от 95 отличий не видно, 90–95 почти незаметны. SSIM 0–1: от 0,99 отличий не видно.")
                }
            }
            Button("Готово") { dismiss() }.keyboardShortcut(.cancelAction)
        }
    }

    private var labels: some View {
        HStack {
            tag("Оригинал")
            Spacer()
            tag("Экспорт")
        }
        .padding(8)
        .allowsHitTesting(false)
    }

    private func tag(_ text: String) -> some View {
        Text(text).font(.caption.weight(.semibold)).foregroundStyle(.white)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(.black.opacity(0.6), in: .capsule)
    }

    private var controls: some View {
        VStack(spacing: 8) {
            HStack(spacing: 12) {
                Button { players.step(-1) } label: { Image(systemName: "backward.frame.fill") }
                    .keyboardShortcut(.leftArrow, modifiers: [])
                    .help("Кадр назад (←)")
                Button(action: players.toggle) {
                    Image(systemName: players.playing ? "pause.fill" : "play.fill").frame(width: 18)
                }
                .keyboardShortcut(.space, modifiers: [])
                .help("Воспроизвести по кругу / пауза (Space)")
                Button { players.step(1) } label: { Image(systemName: "forward.frame.fill") }
                    .keyboardShortcut(.rightArrow, modifiers: [])
                    .help("Кадр вперёд (→)")
                Slider(value: Binding(get: { players.time }, set: { players.seek($0) }), in: 0...max(0.1, players.length))
                Text(timecode(start + players.time, fps: project.outputFPS)).monospacedDigit().foregroundStyle(.secondary)
            }
            HStack(spacing: 12) {
                Picker("Режим", selection: $mode) {
                    ForEach(CompareMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented).fixedSize().labelsHidden()
                .help("Шторка: тяните границу мышью. Рядом: тяните картинку, чтобы сдвинуть")
                Picker("Масштаб", selection: $zoom) {
                    Text("Вписать").tag(0.0)
                    Text("100%").tag(1.0)
                    Text("200%").tag(2.0)
                    Text("400%").tag(4.0)
                }
                .fixedSize().labelsHidden()
                .help("100% — пиксель в пиксель. Прокрутка или ⌥ + перетаскивание сдвигают увеличенную картинку")
                Picker("Звук", selection: $players.exportSound) {
                    Text("Звук экспорта").tag(true)
                    Text("Звук оригинала").tag(false)
                }
                .fixedSize().labelsHidden()
                Spacer()
                fragment
            }
        }
        .controlSize(.small)
        .disabled(result == nil)
    }

    /// Where the fragment starts; moving it re-encodes both versions.
    private var fragment: some View {
        HStack(spacing: 6) {
            Text("Фрагмент с").foregroundStyle(.secondary).fixedSize()
            Slider(value: $start, in: 0...max(0, project.duration - Self.length)).frame(width: 160)
                .disabled(project.duration <= Self.length)
            Text(timecode(start, fps: project.outputFPS)).monospacedDigit()
            Button("Пересобрать") { building += 1 }
        }
    }

    // MARK: Work

    private func build() async {
        players.stop()
        result = nil
        failure = nil
        progress = 0
        let project = project, start = start, directory = directory
        let tools = MediaTools()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let report: @Sendable (Double) -> Void = { value in Task { @MainActor in progress = max(progress, value) } }
            let task = Task.detached(priority: .userInitiated) {
                try tools.compare(project, from: start, length: Self.length, in: directory, progress: report)
            }
            let comparison = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            result = comparison
            players.load(comparison, fps: project.outputFPS)
        } catch is CancellationError {
        } catch {
            failure = error.localizedDescription
        }
    }

    private func color(_ grade: Comparison.Grade) -> Color {
        switch grade {
        case .invisible, .subtle: .green
        case .visible: .orange
        case .obvious: .red
        case .unknown: .secondary
        }
    }
}
