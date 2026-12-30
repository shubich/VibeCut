import AppKit
import SwiftUI
import VibeCutCore

/// Frame-based timecode, HH:MM:SS:FF. `fps` is rounded the way non-drop-frame timecode does.
func timecode(_ seconds: Double, fps: Double) -> String {
    let base = max(1, Int(fps.rounded()))
    let frames = Int((max(0, seconds) * fps).rounded())
    let total = frames / base
    return String(format: "%02d:%02d:%02d:%02d", total / 3600, total / 60 % 60, total % 60, frames % base)
}

private enum Metrics {
    static let header: CGFloat = 76
    static let ruler: CGFloat = 26
    static let video: CGFloat = 78
    static let layer: CGFloat = 50
    static let gap: CGFloat = 4
    static let handle: CGFloat = 8
    static let snap: CGFloat = 8
    static let pixelsPerFrame = 30.0
}

private enum Palette {
    static let video = Color(red: 0.23, green: 0.36, blue: 0.66)
    static let videoAudio = Color(red: 0.15, green: 0.25, blue: 0.48)
    static let audio = Color(red: 0.14, green: 0.48, blue: 0.34)
    static let wave = Color.white.opacity(0.78)
    static let selection = Color.yellow
    static let playhead = Color(red: 1, green: 0.27, blue: 0.23)
}

/// Scroll position of the track area. Only the ruler, headers and playhead observe it,
/// so scrolling doesn't redraw every clip.
@MainActor
final class TimelineScroll: ObservableObject {
    @Published var x: CGFloat = 0
    @Published var y: CGFloat = 0
    var width: CGFloat = 0
}

private struct ScrollOrigin: PreferenceKey {
    static let defaultValue = CGPoint.zero
    static func reduce(value: inout CGPoint, nextValue: () -> CGPoint) { value = nextValue() }
}

struct TimelineView: View {
    @ObservedObject var editor: Editor
    @AppStorage("timeline.thumbnails") private var thumbnails = true
    @AppStorage("timeline.waveforms") private var waveforms = true
    @State private var scroll = TimelineScroll()
    @State private var clipDrag: ClipDrag?
    @State private var layerDrag: LayerDrag?
    @State private var pinchBase: Double?

    private struct ClipDrag {
        enum Mode { case move, head, tail }
        let id: UUID
        let mode: Mode
        var dx: CGFloat = 0
        var inFrame: Int
        var outFrame: Int
        var target: Int?
    }

    private struct LayerDrag {
        enum Mode { case move, head, tail }
        let id: UUID
        let mode: Mode
        var offset: Double
        var trimStart: Double
        var trimEnd: Double
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            if editor.project.clips.isEmpty && editor.project.layers.isEmpty {
                empty
            } else {
                GeometryReader { geometry in
                    tracks(viewport: geometry.size)
                }
            }
        }
        .background(Color(nsColor: .underPageBackgroundColor))
    }

    // MARK: Toolbar

    private var toolbar: some View {
        HStack(spacing: 6) {
            Group {
                Button { editor.split() } label: { Image(systemName: "scissors") }
                    .help("Разделить по плейхеду (⌘B)")
                    .disabled(editor.project.clips.isEmpty)
                Button { editor.duplicateSelection() } label: { Image(systemName: "plus.square.on.square") }
                    .help("Дублировать (⌘D)")
                    .disabled(!editor.hasSelection)
                Button { editor.deleteSelection() } label: { Image(systemName: "trash") }
                    .help("Удалить выбранное (⌫)")
                    .disabled(!editor.hasSelection)
                Divider().frame(height: 16)
                Toggle(isOn: $editor.snapping) { Image(systemName: "arrow.left.and.line.vertical.and.arrow.right") }
                    .toggleStyle(.button)
                    .help("Прилипание к склейкам и плейхеду (N)")
                Toggle(isOn: $thumbnails) { Image(systemName: "photo.on.rectangle") }
                    .toggleStyle(.button)
                    .help("Миниатюры кадров")
                Toggle(isOn: $waveforms) { Image(systemName: "waveform") }
                    .toggleStyle(.button)
                    .help("Волны звука")
            }
            .buttonStyle(.borderless)
            .controlSize(.regular)
            Spacer()
            Button { editor.zoom(by: 1 / 1.5) } label: { Image(systemName: "minus.magnifyingglass") }
                .buttonStyle(.borderless).help("Уменьшить (⌘−)")
                .disabled(editor.zoom <= 1)
            Slider(value: Binding(get: { log(editor.zoom) }, set: { editor.zoom = exp($0) }),
                   in: 0...log(Editor.maximumZoom))
                .frame(width: 120)
                .controlSize(.small)
                .accessibilityLabel("Масштаб таймлайна")
            Button { editor.zoom(by: 1.5) } label: { Image(systemName: "plus.magnifyingglass") }
                .buttonStyle(.borderless).help("Увеличить (⌘+)")
            Button("Весь") { editor.zoom = 1 }
                .buttonStyle(.borderless).controlSize(.small)
                .help("Показать весь монтаж (⇧Z)")
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .disabled(editor.busy != nil)
    }

    private var empty: some View {
        VStack(spacing: 8) {
            Image(systemName: "film.stack").font(.system(size: 26)).foregroundStyle(.secondary)
            Text("Перетащите видео и аудио на таймлайн").font(.headline)
            Button("Импорт медиа…", action: editor.importMedia).disabled(editor.busy != nil)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Tracks

    private func tracks(viewport: CGSize) -> some View {
        let project = editor.project
        let span = max(1, project.duration, project.layers.map { $0.offset + $0.length }.max() ?? 0)
        let areaWidth = max(1, viewport.width - Metrics.header)
        let fit = Double(areaWidth - 60) / span
        let pps = max(fit, min(fit * editor.zoom, project.outputFPS * Metrics.pixelsPerFrame))
        let contentWidth = max(areaWidth, CGFloat(span * pps) + 120)
        let contentHeight = Metrics.gap + Metrics.video + CGFloat(project.layers.count) * (Metrics.layer + Metrics.gap) + Metrics.gap
        scroll.width = areaWidth

        return HStack(alignment: .top, spacing: 0) {
            VStack(spacing: 0) {
                Color.clear.frame(height: Metrics.ruler)
                TrackHeaders(editor: editor, scroll: scroll)
            }
            .frame(width: Metrics.header)
            .background(.bar)
            Divider()
            VStack(spacing: 0) {
                TimelineRuler(transport: editor.transport, scroll: scroll, pps: pps, fps: project.outputFPS,
                              long: span >= 3600) { seconds in
                    editor.releaseFocus()
                    editor.scrub(to: snapped(seconds, pps: pps, excluding: nil))
                }
                .frame(height: Metrics.ruler)
                Divider()
                ScrollViewReader { proxy in
                    ScrollView([.horizontal, .vertical]) {
                        ZStack(alignment: .topLeading) {
                            Color.clear
                                .contentShape(Rectangle())
                                .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                                    editor.releaseFocus()
                                    if value.translation == .zero { editor.deselect() }
                                    editor.scrub(to: snapped(Double(value.location.x) / pps, pps: pps, excluding: nil))
                                })
                            VStack(alignment: .leading, spacing: Metrics.gap) {
                                videoTrack(pps: pps)
                                ForEach(project.layers) { layer in layerTrack(layer, pps: pps, width: contentWidth) }
                            }
                            .padding(.top, Metrics.gap)
                            PlayheadLine(transport: editor.transport, scroll: scroll, pps: pps, height: max(contentHeight, viewport.height),
                                         proxy: proxy)
                        }
                        .frame(width: contentWidth, height: max(contentHeight, viewport.height - Metrics.ruler - 1), alignment: .topLeading)
                        .coordinateSpace(name: "tracks")
                        .background(GeometryReader { geometry in
                            Color.clear.preference(key: ScrollOrigin.self, value: geometry.frame(in: .named("viewport")).origin)
                        })
                    }
                    .coordinateSpace(name: "viewport")
                    .onPreferenceChange(ScrollOrigin.self) { origin in
                        MainActor.assumeIsolated {
                            if scroll.x != -origin.x { scroll.x = -origin.x }
                            if scroll.y != -origin.y { scroll.y = -origin.y }
                        }
                    }
                    .onChange(of: editor.zoom) {
                        // Keep the playhead in view while zooming.
                        Task { @MainActor in proxy.scrollTo(PlayheadLine.anchor, anchor: UnitPoint(x: 0.5, y: 0)) }
                    }
                    .simultaneousGesture(MagnifyGesture()
                        .onChanged { value in
                            let base = pinchBase ?? editor.zoom
                            pinchBase = base
                            editor.zoom = min(Editor.maximumZoom, max(1, base * value.magnification))
                        }
                        .onEnded { _ in pinchBase = nil })
                }
            }
        }
    }

    // MARK: Video track

    private func videoTrack(pps: Double) -> some View {
        let project = editor.project
        let clips = project.clips.map { clip -> Clip in
            guard let clipDrag, clipDrag.id == clip.id, clipDrag.mode != .move else { return clip }
            var draft = clip
            draft.inFrame = clipDrag.inFrame
            draft.outFrame = clipDrag.outFrame
            return draft
        }
        var draftProject = project
        draftProject.clips = clips
        let starts = draftProject.clipStarts
        return ZStack(alignment: .topLeading) {
            HStack(spacing: 0) {
                ForEach(Array(clips.enumerated()), id: \.element.id) { index, clip in
                    let width = CGFloat(draftProject.timelineDuration(of: clip) * pps)
                    let moving = clipDrag?.id == clip.id && clipDrag?.mode == .move
                    ClipBlock(clip: clip, width: width, pps: pps, selected: editor.selectedClip == clip.id,
                              inSource: editor.previewMode == .source,
                              thumbnails: thumbnails, waveforms: waveforms)
                        .offset(x: moving ? clipDrag?.dx ?? 0 : 0)
                        .opacity(moving ? 0.85 : 1)
                        .zIndex(moving ? 1 : 0)
                        .shadow(color: .black.opacity(moving ? 0.5 : 0), radius: 6)
                        .onTapGesture {
                            editor.releaseFocus()
                            editor.select(project.clips[index])
                        }
                        .gesture(clipGesture(project.clips[index], pps: pps))
                        .contextMenu { clipMenu(project.clips[index], start: starts[index], width: width / pps) }
                }
            }
            if let target = clipDrag?.target, let id = clipDrag?.id, let index = clips.firstIndex(where: { $0.id == id }),
               target != index, clips.indices.contains(target) {
                let x = target < index ? starts[target] : starts[target] + draftProject.timelineDuration(of: clips[target])
                Rectangle().fill(Palette.selection).frame(width: 3, height: Metrics.video + 6)
                    .offset(x: CGFloat(x * pps) - 1.5, y: -3)
                    .allowsHitTesting(false)
            }
        }
        .frame(height: Metrics.video)
    }

    private func clipGesture(_ clip: Clip, pps: Double) -> some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .named("tracks"))
            .onChanged { value in
                editor.releaseFocus()
                let project = editor.project
                // The clip may be gone if an undo or delete lands mid-drag.
                guard let index = project.clips.firstIndex(where: { $0.id == clip.id }) else {
                    clipDrag = nil
                    return
                }
                let start = CGFloat(project.clipStarts[index] * pps)
                let end = start + CGFloat(project.timelineDuration(of: clip) * pps)
                if clipDrag?.id != clip.id {
                    let x = value.startLocation.x
                    let edge = min(Metrics.handle, (end - start) / 3)
                    let mode: ClipDrag.Mode = x < start + edge ? .head : x > end - edge ? .tail : .move
                    clipDrag = ClipDrag(id: clip.id, mode: mode, inFrame: clip.inFrame, outFrame: clip.outFrame)
                    editor.select(clip)
                }
                guard var drag = clipDrag else { return }
                let media = clip.media
                drag.dx = value.translation.width
                let delta = Double(value.translation.width) / pps * clip.speed
                switch drag.mode {
                case .head:
                    drag.inFrame = min(max(0, media.boundary(near: media.time(at: clip.inFrame) + delta)), clip.outFrame - 1)
                case .tail:
                    var time = media.time(at: clip.outFrame) + delta
                    let endTime = Double(end) / pps + (time - media.time(at: clip.outFrame)) / clip.speed
                    let snappedEnd = snapped(endTime, pps: pps, excluding: clip.id)
                    time += (snappedEnd - endTime) * clip.speed
                    drag.outFrame = min(max(clip.inFrame + 1, media.boundary(near: time)), media.frameTimes.count)
                case .move:
                    let center = Double(start + end) / 2 / pps + Double(value.translation.width) / pps
                    let others = zip(project.clips, project.clipStarts).filter { $0.0.id != clip.id }
                    drag.target = others.filter { $0.1 + project.timelineDuration(of: $0.0) / 2 < center }.count
                }
                clipDrag = drag
            }
            .onEnded { _ in
                guard let drag = clipDrag, editor.project.clips.contains(where: { $0.id == clip.id }) else {
                    clipDrag = nil
                    return
                }
                clipDrag = nil
                switch drag.mode {
                case .head, .tail:
                    editor.trimClip(clip.id, in: drag.inFrame, out: drag.outFrame)
                case .move:
                    if let target = drag.target { editor.moveClip(clip.id, to: target) }
                }
            }
    }

    @ViewBuilder
    private func clipMenu(_ clip: Clip, start: Double, width: Double) -> some View {
        Button("Разделить по плейхеду") {
            editor.select(clip)
            editor.split()
        }
        .disabled(!(start..<(start + width)).contains(editor.playhead) || editor.playhead <= start)
        Button("Дублировать") {
            editor.select(clip)
            editor.duplicateSelection()
        }
        if !clip.audio.isEmpty {
            let muted = clip.audio.allSatisfy(\.muted)
            Button(muted ? "Включить звук клипа" : "Выключить звук клипа") {
                editor.edit(muted ? "Включён звук клипа" : "Выключен звук клипа") { project in
                    guard let index = project.clips.firstIndex(where: { $0.id == clip.id }) else { return }
                    for track in project.clips[index].audio.indices { project.clips[index].audio[track].muted = !muted }
                }
            }
        }
        Button("Показать в Finder") { NSWorkspace.shared.activateFileViewerSelecting([clip.media.url]) }
        Divider()
        Button("Удалить клип", role: .destructive) { editor.removeClip(clip.id) }
    }

    // MARK: Audio tracks

    private func layerTrack(_ layer: AudioLayer, pps: Double, width: CGFloat) -> some View {
        var shown = layer
        if let layerDrag, layerDrag.id == layer.id {
            shown.offset = layerDrag.offset
            shown.trimStart = layerDrag.trimStart
            shown.trimEnd = layerDrag.trimEnd
        }
        return LayerBlock(layer: shown, width: CGFloat(shown.length * pps), pps: pps, end: editor.project.duration,
                          selected: editor.selectedLayer == layer.id, waveforms: waveforms)
            .shadow(color: .black.opacity(layerDrag?.id == layer.id ? 0.5 : 0), radius: 6)
            .onTapGesture {
                editor.releaseFocus()
                editor.select(layer)
            }
            .gesture(layerGesture(layer, pps: pps))
            .contextMenu { layerMenu(layer) }
            .padding(.leading, CGFloat(shown.offset * pps))
            .frame(width: width, height: Metrics.layer, alignment: .leading)
    }

    private func layerGesture(_ layer: AudioLayer, pps: Double) -> some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .named("tracks"))
            .onChanged { value in
                editor.releaseFocus()
                let start = CGFloat(layer.offset * pps)
                let end = start + CGFloat(layer.length * pps)
                if layerDrag?.id != layer.id {
                    let x = value.startLocation.x
                    let edge = min(Metrics.handle, (end - start) / 3)
                    let mode: LayerDrag.Mode = x < start + edge ? .head : x > end - edge ? .tail : .move
                    layerDrag = LayerDrag(id: layer.id, mode: mode, offset: layer.offset,
                                          trimStart: layer.trimStart, trimEnd: layer.trimEnd)
                    editor.select(layer)
                }
                guard var drag = layerDrag else { return }
                let delta = Double(value.translation.width) / pps
                let minimum = min(0.05, layer.length / 2)
                switch drag.mode {
                case .move:
                    let offset = max(0, layer.offset + delta)
                    let head = snapTarget(offset, pps: pps, excluding: layer.id)
                    let tail = snapTarget(offset + layer.length, pps: pps, excluding: layer.id).map { $0 - layer.length }
                    // Whichever edge is closer to something to stick to wins.
                    let best = [head, tail].compactMap { $0 }.min { abs($0 - offset) < abs($1 - offset) }
                    drag.offset = max(0, best ?? offset)
                case .head:
                    let shift = min(max(snapped(layer.offset + delta, pps: pps, excluding: layer.id) - layer.offset,
                                        -layer.offset, -layer.trimStart), layer.length - minimum)
                    drag.offset = layer.offset + shift
                    drag.trimStart = layer.trimStart + shift
                case .tail:
                    let end = snapped(layer.offset + layer.length + delta, pps: pps, excluding: layer.id)
                    drag.trimEnd = min(max(layer.trimStart + minimum, layer.trimStart + end - layer.offset), layer.media.duration)
                }
                layerDrag = drag
            }
            .onEnded { _ in
                guard let drag = layerDrag else { return }
                layerDrag = nil
                editor.placeLayer(layer.id, offset: drag.offset, trimStart: drag.trimStart, trimEnd: drag.trimEnd,
                                  title: drag.mode == .move ? "Сдвинута аудиодорожка" : "Обрезка аудиодорожки")
            }
    }

    @ViewBuilder
    private func layerMenu(_ layer: AudioLayer) -> some View {
        Button("Разделить по плейхеду") {
            editor.select(layer)
            editor.split()
        }
        .disabled(layer.split(at: editor.playhead) == nil)
        Button("Дублировать") {
            editor.select(layer)
            editor.duplicateSelection()
        }
        Button("Поставить начало на плейхед") {
            editor.change(layer.id, \.offset, editor.playhead, title: "Сдвинута аудиодорожка")
        }
        Button(layer.mix.muted ? "Включить звук" : "Выключить звук") { editor.toggleMute(layer) }
        Button("Показать в Finder") { NSWorkspace.shared.activateFileViewerSelecting([layer.media.url]) }
        Divider()
        Button("Удалить дорожку", role: .destructive) { editor.removeLayer(layer.id) }
    }

    // MARK: Snapping

    /// Pulls `seconds` to the nearest edit point or the playhead when it is within a few pixels.
    private func snapped(_ seconds: Double, pps: Double, excluding id: UUID?) -> Double {
        snapTarget(seconds, pps: pps, excluding: id) ?? seconds
    }

    /// The edit point or playhead within snapping distance of `seconds`, if any.
    private func snapTarget(_ seconds: Double, pps: Double, excluding id: UUID?) -> Double? {
        guard editor.snapping else { return nil }
        var project = editor.project
        project.layers.removeAll { $0.id == id }
        let points = project.editPoints + (id == nil ? [] : [editor.playhead]) + [0]
        guard let nearest = points.min(by: { abs($0 - seconds) < abs($1 - seconds) }),
              abs(nearest - seconds) * pps <= Double(Metrics.snap) else { return nil }
        return nearest
    }
}

// MARK: - Pieces

private struct TrackHeaders: View {
    @ObservedObject var editor: Editor
    @ObservedObject var scroll: TimelineScroll

    var body: some View {
        VStack(spacing: Metrics.gap) {
            header("V1", icon: "film", height: Metrics.video)
            ForEach(Array(editor.project.layers.enumerated()), id: \.element.id) { index, layer in
                HStack(spacing: 4) {
                    header("A\(index + 1)", icon: "waveform", height: Metrics.layer)
                    Button { editor.toggleMute(layer) } label: {
                        Image(systemName: layer.mix.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .foregroundStyle(layer.mix.muted ? Color.red : Color.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help(layer.mix.muted ? "Включить звук дорожки" : "Выключить звук дорожки")
                }
                .frame(height: Metrics.layer)
            }
        }
        .padding(.top, Metrics.gap)
        .padding(.horizontal, 8)
        .offset(y: -scroll.y)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .clipped()
    }

    private func header(_ title: String, icon: String, height: CGFloat) -> some View {
        Label(title, systemImage: icon)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, minHeight: height, maxHeight: height, alignment: .leading)
    }
}

private struct TimelineRuler: View {
    @ObservedObject var transport: Transport
    @ObservedObject var scroll: TimelineScroll
    let pps: Double
    let fps: Double
    let long: Bool
    let onScrub: (Double) -> Void

    var body: some View {
        let offset = Double(scroll.x)
        let playhead = transport.playhead
        Canvas { context, size in
            let frame = 1 / fps
            let steps = [frame, 2 * frame, 5 * frame, 10 * frame, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600]
            let major = steps.first { $0 * pps >= 90 } ?? 3600
            let minor = major / (major <= 10 * frame ? 2 : 5)
            let first = floor(offset / pps / minor) * minor
            var time = first
            while time * pps - offset < Double(size.width) {
                let x = time * pps - offset
                let isMajor = abs((time / major).rounded() * major - time) < minor / 10
                context.fill(Path(CGRect(x: x, y: isMajor ? size.height - 10 : size.height - 5, width: 1, height: isMajor ? 10 : 5)),
                             with: .color(.secondary.opacity(isMajor ? 0.8 : 0.45)))
                if isMajor {
                    context.draw(Text(label(time, step: major)).font(.system(size: 10).monospacedDigit()).foregroundStyle(.secondary),
                                 at: CGPoint(x: x + 4, y: 3), anchor: .topLeading)
                }
                time += minor
            }
            let x = playhead * pps - offset
            var head = Path()
            head.move(to: CGPoint(x: x - 6, y: 0))
            head.addLine(to: CGPoint(x: x + 6, y: 0))
            head.addLine(to: CGPoint(x: x + 6, y: size.height - 8))
            head.addLine(to: CGPoint(x: x, y: size.height))
            head.addLine(to: CGPoint(x: x - 6, y: size.height - 8))
            head.closeSubpath()
            context.fill(head, with: .color(Palette.playhead))
        }
        .background(.bar)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0).onChanged { value in
            onScrub(max(0, (Double(value.location.x) + offset) / pps))
        })
        .accessibilityLabel("Линейка таймлайна")
    }

    private func label(_ seconds: Double, step: Double) -> String {
        let frames = Int((seconds * fps).rounded())
        let base = max(1, Int(fps.rounded()))
        let total = frames / base
        let clock = long ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
                         : String(format: "%02d:%02d", total / 60, total % 60)
        return step < 1 ? clock + String(format: ":%02d", frames % base) : clock
    }
}

private struct PlayheadLine: View {
    static let anchor = "playhead"
    @ObservedObject var transport: Transport
    @ObservedObject var scroll: TimelineScroll
    let pps: Double
    let height: CGFloat
    let proxy: ScrollViewProxy

    var body: some View {
        let x = CGFloat(transport.playhead * pps)
        ZStack(alignment: .topLeading) {
            Rectangle().fill(Palette.playhead).frame(width: 1.5, height: height)
                .padding(.leading, max(0, x - 0.75))
            Color.clear.frame(width: 1, height: 1)
                .padding(.leading, x)
                .padding(.top, scroll.y)
                .id(Self.anchor)
        }
        .allowsHitTesting(false)
        .onChange(of: transport.playhead) { _, playhead in
            // Turn the page when playback runs off either edge, like other editors do.
            let x = CGFloat(playhead * pps)
            guard transport.playing, scroll.width > 0, x > scroll.x + scroll.width - 16 || x < scroll.x else { return }
            proxy.scrollTo(Self.anchor, anchor: UnitPoint(x: transport.rate < 0 ? 0.95 : 0.05, y: 0))
        }
    }
}

private struct ClipBlock: View {
    let clip: Clip
    let width: CGFloat
    let pps: Double
    let selected: Bool
    /// The viewer shows this clip's source frames; the outline turns orange like the source timecode.
    let inSource: Bool
    let thumbnails: Bool
    let waveforms: Bool

    var body: some View {
        let hasAudio = !clip.audio.isEmpty && waveforms
        let shape = RoundedRectangle(cornerRadius: 5)
        let inner = max(1, width - 1)
        ZStack(alignment: .topLeading) {
            VStack(spacing: 0) {
                Group {
                    if thumbnails { FilmStrip(clip: clip, width: inner, pps: pps) }
                    else { Palette.video }
                }
                .frame(height: hasAudio ? Metrics.video - 24 : Metrics.video)
                .clipped()
                if hasAudio {
                    let track = clip.audio.firstIndex { !$0.muted } ?? 0
                    Waveform(url: clip.media.url, stream: track, start: clip.media.videoStart + clip.media.time(at: clip.inFrame),
                             secondsPerPixel: clip.speed / pps, width: inner, color: Palette.wave)
                        .frame(height: 24)
                        .background(Palette.videoAudio)
                        .opacity(clip.audio.allSatisfy(\.muted) ? 0.35 : 1)
                }
            }
            .background(Palette.video)
            Fades(fadeIn: clip.videoFadeIn * pps, fadeOut: clip.videoFadeOut * pps)
            if inner > 28 { label.padding(4) }
        }
        .frame(width: inner, height: Metrics.video, alignment: .topLeading)
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(selected ? (inSource ? Color.orange : Palette.selection) : .black.opacity(0.45),
                               lineWidth: selected ? 2 : 1)
        }
        .overlay(alignment: .topTrailing) {
            if selected && inSource && inner > 60 {
                Image(systemName: "eye.fill").font(.system(size: 9, weight: .bold)).foregroundStyle(.black)
                    .padding(3).background(Color.orange, in: .rect(cornerRadius: 3)).padding(4)
                    .help("Этот клип открыт в режиме «Исходник»")
            }
        }
        .frame(width: max(1, width), alignment: .leading)
        .contentShape(Rectangle())
        .onContinuousHover { phase in edgeCursor(phase, width: inner) }
        .help("\(clip.media.url.lastPathComponent) · \(String(format: "%.2f", clip.duration)) с")
        .accessibilityElement()
        .accessibilityLabel("Клип \(clip.media.url.lastPathComponent)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var label: some View {
        HStack(spacing: 4) {
            Text(clip.media.url.deletingPathExtension().lastPathComponent).lineLimit(1)
            if clip.speed != 1 { Text("\(clip.speed.formatted())×").fontWeight(.bold) }
            if clip.stabilization != .none { Image(systemName: "camera.metering.center.weighted") }
        }
        .font(.system(size: 10, weight: .medium))
        .foregroundStyle(.white)
        .padding(.horizontal, 5)
        .padding(.vertical, 2)
        .background(.black.opacity(0.5), in: .rect(cornerRadius: 3))
    }
}

private struct LayerBlock: View {
    let layer: AudioLayer
    let width: CGFloat
    let pps: Double
    let end: Double
    let selected: Bool
    let waveforms: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 5)
        let inner = max(1, width - 1)
        // Sound past the last video frame is not exported.
        let audible = max(0, min(inner, CGFloat((end - layer.offset) * pps)))
        ZStack(alignment: .topLeading) {
            Palette.audio
            if waveforms {
                Waveform(url: layer.media.url, stream: layer.stream, start: layer.trimStart, secondsPerPixel: 1 / pps,
                         width: inner, color: Palette.wave)
                    .padding(.top, 16)
            }
            Fades(fadeIn: layer.fadeIn * pps, fadeOut: layer.fadeOut * pps)
            if audible < inner {
                Color.black.opacity(0.45).frame(width: inner - audible).offset(x: audible)
            }
            if inner > 28 {
                HStack(spacing: 4) {
                    if layer.mix.muted { Image(systemName: "speaker.slash.fill") }
                    Text(layer.media.url.deletingPathExtension().lastPathComponent).lineLimit(1)
                }
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.top, 3)
            }
        }
        .opacity(layer.mix.muted ? 0.45 : 1)
        .frame(width: inner, height: Metrics.layer)
        .clipShape(shape)
        .overlay { shape.strokeBorder(selected ? Palette.selection : .black.opacity(0.45), lineWidth: selected ? 2 : 1) }
        .contentShape(Rectangle())
        .onContinuousHover { phase in edgeCursor(phase, width: inner) }
        .help(layer.media.url.lastPathComponent)
        .accessibilityElement()
        .accessibilityLabel("Аудиодорожка \(layer.media.url.lastPathComponent)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

@MainActor
private func edgeCursor(_ phase: HoverPhase, width: CGFloat) {
    switch phase {
    case let .active(point):
        let edge = min(Metrics.handle, width / 3)
        (point.x < edge || point.x > width - edge ? NSCursor.resizeLeftRight : NSCursor.arrow).set()
    case .ended:
        NSCursor.arrow.set()
    }
}

private struct Fades: View {
    let fadeIn: Double
    let fadeOut: Double

    var body: some View {
        Canvas { context, size in
            let shade = GraphicsContext.Shading.color(.black.opacity(0.4))
            if fadeIn > 0 {
                var path = Path()
                path.move(to: .zero)
                path.addLine(to: CGPoint(x: min(fadeIn, size.width), y: 0))
                path.addLine(to: CGPoint(x: 0, y: size.height))
                context.fill(path, with: shade)
            }
            if fadeOut > 0 {
                var path = Path()
                path.move(to: CGPoint(x: size.width, y: 0))
                path.addLine(to: CGPoint(x: max(0, size.width - fadeOut), y: 0))
                path.addLine(to: CGPoint(x: size.width, y: size.height))
                context.fill(path, with: shade)
            }
        }
        .allowsHitTesting(false)
    }
}

/// Thumbnails tiled along a clip. Tiles load lazily, so a long clip at high zoom stays cheap.
private struct FilmStrip: View {
    let clip: Clip
    let width: CGFloat
    let pps: Double

    var body: some View {
        let height = Metrics.video
        let aspect = Double(clip.media.width ?? 16) / Double(max(1, clip.media.height ?? 9))
        let tile = CGFloat(min(2.4, max(0.45, aspect))) * height
        let count = max(1, Int((width / tile).rounded(.up)))
        let step = Double(tile) / pps * clip.speed
        // A coarse grid lets neighbouring tiles and nearby zoom levels share thumbnails.
        let grid = [0.04, 0.1, 0.25, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 1800].first { $0 >= step } ?? 3600
        let start = clip.media.time(at: clip.inFrame)
        LazyHStack(spacing: 0) {
            ForEach(0..<count, id: \.self) { index in
                let seconds = start + Double(index) * step
                Thumbnail(media: clip.media, seconds: (seconds / grid).rounded(.down) * grid)
                    .frame(width: tile, height: height)
            }
        }
        .frame(width: width, alignment: .leading)
        .clipped()
        .allowsHitTesting(false)
    }
}

private struct Thumbnail: View {
    let media: Media
    let seconds: Double
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            Palette.video
            if let image { Image(nsImage: image).resizable().aspectRatio(contentMode: .fill) }
        }
        .clipped()
        .overlay(alignment: .trailing) { Rectangle().fill(.black.opacity(0.25)).frame(width: 1) }
        .task(id: "\(media.url.path)@\(seconds)") {
            image = await MediaPreviews.shared.thumbnail(media, at: seconds)
        }
    }
}

/// Peaks drawn in fixed-width tiles so that only the visible part of a long file is drawn.
private struct Waveform: View {
    let url: URL
    let stream: Int
    /// Source time under the left edge, in seconds.
    let start: Double
    let secondsPerPixel: Double
    let width: CGFloat
    let color: Color
    @State private var peaks: [Float] = []

    var body: some View {
        let tile: CGFloat = 256
        let count = max(1, Int((width / tile).rounded(.up)))
        LazyHStack(spacing: 0) {
            ForEach(0..<count, id: \.self) { index in
                let left = CGFloat(index) * tile
                WaveTile(peaks: peaks, start: start + Double(left) * secondsPerPixel, secondsPerPixel: secondsPerPixel,
                         color: color)
                    .frame(width: min(tile, width - left))
            }
        }
        .frame(width: width, alignment: .leading)
        .clipped()
        .allowsHitTesting(false)
        .task(id: "\(url.path)#\(stream)") {
            peaks = await MediaPreviews.shared.waveform(url, stream: stream)
        }
    }
}

private struct WaveTile: View {
    let peaks: [Float]
    let start: Double
    let secondsPerPixel: Double
    let color: Color

    var body: some View {
        Canvas { context, size in
            guard !peaks.isEmpty else { return }
            let middle = size.height / 2
            var path = Path()
            for x in stride(from: 0, to: Int(size.width), by: 1) {
                let from = Int(((start + Double(x) * secondsPerPixel) * 100).rounded(.down))
                let to = max(from + 1, Int(((start + Double(x + 1) * secondsPerPixel) * 100).rounded(.up)))
                guard from < peaks.count, to > 0 else { continue }
                let peak = peaks[max(0, from)..<min(peaks.count, to)].max() ?? 0
                // Square root keeps quiet passages visible.
                let height = max(0.5, CGFloat(peak.squareRoot()) * middle)
                path.addRect(CGRect(x: CGFloat(x), y: middle - height, width: 1, height: height * 2))
            }
            context.fill(path, with: .color(color))
        }
    }
}
