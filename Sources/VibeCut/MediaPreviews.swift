import AppKit
import AVFoundation
import VibeCutCore

/// Filmstrip thumbnails and waveforms for the timeline, cached for the whole session.
@MainActor
final class MediaPreviews {
    static let shared = MediaPreviews()
    nonisolated static let thumbnailHeight = 96

    private let tools = MediaTools()
    private let gate = Gate(limit: 2)
    private var images: [String: NSImage] = [:]
    private var pendingImages: [String: Task<NSImage?, Never>] = [:]
    private var sources: [URL: Source] = [:]
    private var waveforms: [String: Task<[Float], Never>] = [:]
    private var details: [URL: Task<MediaDetails?, Never>] = [:]

    /// The frame shown about `seconds` after the first video frame. Callers should round `seconds`
    /// to a coarse grid so that neighbouring tiles and zoom levels share images.
    func thumbnail(_ media: Media, at seconds: Double) async -> NSImage? {
        let key = "\(media.url.path)#\(media.videoStream)@\(seconds)"
        if let image = images[key] { return image }
        if let pending = pendingImages[key] { return await pending.value }
        let task = Task { await self.makeThumbnail(media, at: seconds) }
        pendingImages[key] = task
        let image = await task.value
        pendingImages[key] = nil
        if images.count > 1500 { images.removeAll() }
        images[key] = image
        return image
    }

    func details(_ url: URL) async -> MediaDetails? {
        if let task = details[url] { return await task.value }
        let tools = tools
        let task = Task.detached(priority: .userInitiated) { () -> MediaDetails? in
            do { return try tools.details(url) }
            catch {
                NSLog("VibeCut: media details unavailable: %@", error.localizedDescription)
                return nil
            }
        }
        details[url] = task
        return await task.value
    }

    /// Peaks at 100 per second; empty while the file can't be read.
    func waveform(_ url: URL, stream: Int) async -> [Float] {
        let key = "\(url.path)#\(stream)"
        if let task = waveforms[key] { return await task.value }
        let tools = tools
        let gate = gate
        let task = Task.detached(priority: .utility) { () -> [Float] in
            await gate.enter()
            defer { Task { await gate.leave() } }
            do { return try tools.waveform(url, stream: stream) }
            catch {
                NSLog("VibeCut: waveform unavailable: %@", error.localizedDescription)
                return []
            }
        }
        waveforms[key] = task
        return await task.value
    }

    private func makeThumbnail(_ media: Media, at seconds: Double) async -> NSImage? {
        if case let .native(generator, start) = await source(for: media),
           let image = await Self.image(generator, at: start + CMTime(seconds: seconds, preferredTimescale: 600)) {
            return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        }
        let tools = tools
        let gate = gate
        let data = await Task.detached(priority: .utility) { () -> Data? in
            await gate.enter()
            defer { Task { await gate.leave() } }
            return try? tools.thumbnail(media, at: seconds, height: Self.thumbnailHeight)
        }.value
        return data.flatMap(NSImage.init(data:))
    }

    private enum Source {
        case native(AVAssetImageGenerator, CMTime), ffmpeg
    }

    private func source(for media: Media) async -> Source {
        if let source = sources[media.url] { return source }
        let asset = AVURLAsset(url: media.url)
        var found = Source.ffmpeg
        if (try? await asset.load(.isPlayable)) == true,
           let tracks = try? await asset.loadTracks(withMediaType: .video),
           tracks.indices.contains(media.videoStream),
           let range = try? await tracks[media.videoStream].load(.timeRange) {
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: Self.thumbnailHeight * 4, height: Self.thumbnailHeight)
            generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 4)
            generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 4)
            found = .native(generator, range.start)
        }
        // Another tile may have finished the same lookup while this one waited.
        if let source = sources[media.url] { return source }
        sources[media.url] = found
        return found
    }

    private static func image(_ generator: AVAssetImageGenerator, at time: CMTime) async -> CGImage? {
        await withCheckedContinuation { (continuation: CheckedContinuation<CGImage?, Never>) in
            generator.generateCGImageAsynchronously(for: time) { image, _, _ in continuation.resume(returning: image) }
        }
    }
}

/// Keeps FFmpeg helpers from flooding the machine while the timeline scrolls.
private actor Gate {
    private let limit: Int
    private var running = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) { self.limit = limit }

    func enter() async {
        if running < limit { running += 1; return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func leave() {
        if waiting.isEmpty { running -= 1 } else { waiting.removeFirst().resume() }
    }
}
