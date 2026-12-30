import Foundation

public struct Media: Codable, Equatable, Sendable {
    public let url: URL
    public let duration: Double
    public let videoStart: Double
    public let fps: Double?
    public let timestampTick: Double?
    let indexedStartPTS: Int64?
    public let width: Int?
    public let height: Int?
    public let videoStream: Int
    public let frameTimes: [Double]
    public let audio: [AudioStream]

    func indexedPTS(at frame: Int) -> Int64? {
        guard frameTimes.indices.contains(frame), let start = indexedStartPTS,
              let tick = timestampTick, tick > 0 else { return nil }
        let origin = (Double(start) * tick * 1_000_000).rounded() / 1_000_000
        return Int64(exactly: ((frameTimes[frame] + origin) / tick).rounded())
    }

    public func time(at frame: Int) -> Double {
        frame == frameTimes.count ? duration : frameTimes[frame]
    }

    public func frame(at time: Double) -> Int {
        var low = 0
        var high = frameTimes.count
        while low < high {
            let middle = (low + high) / 2
            if frameTimes[middle] <= time { low = middle + 1 } else { high = middle }
        }
        return max(0, low - 1)
    }

    /// The frame boundary (0...frameTimes.count) closest to a source time.
    public func boundary(near time: Double) -> Int {
        let frame = frame(at: time)
        return abs(self.time(at: frame + 1) - time) < abs(time - self.time(at: frame)) ? frame + 1 : frame
    }
}

public struct AudioStream: Codable, Equatable, Identifiable, Sendable {
    public var id: Int
    public var name: String
}

public struct TrackMix: Codable, Equatable, Sendable {
    public var volume = 1.0
    public var muted = false

    public init() {}
}

public struct Crop: Codable, Equatable, Sendable {
    public var left = 0
    public var right = 0
    public var top = 0
    public var bottom = 0

    public init() {}
}

public enum Rotation: String, Codable, CaseIterable, Sendable {
    case none = "0°", clockwise = "90°", half = "180°", counterclockwise = "270°"
}

public enum Stabilization: String, Codable, CaseIterable, Sendable {
    case none = "Выкл.", basic = "Deshake", vidstab = "VidStab"
}

public struct Clip: Codable, Equatable, Identifiable, Sendable {
    public var id = UUID()
    public let media: Media
    public var inFrame = 0
    public var outFrame: Int
    public var speed = 1.0
    public var rotation = Rotation.none
    public var crop = Crop()
    public var stabilization = Stabilization.none
    public var videoFadeIn = 0.0
    public var videoFadeOut = 0.0
    public var audioFadeIn = 0.0
    public var audioFadeOut = 0.0
    public var audio: [TrackMix]

    public init(media: Media) {
        self.media = media
        outFrame = media.frameTimes.count
        audio = media.audio.map { _ in TrackMix() }
    }

    public var duration: Double { sourceDuration / speed }
    public var sourceDuration: Double { media.time(at: outFrame) - media.time(at: inFrame) }

    /// Splits before `frame`; the fade-in stays on the first part and the fade-out on the second.
    public func split(at frame: Int) -> (Clip, Clip)? {
        guard frame > inFrame, frame < outFrame else { return nil }
        var head = self
        var tail = self
        tail.id = UUID()
        head.outFrame = frame
        head.videoFadeOut = 0
        head.audioFadeOut = 0
        tail.inFrame = frame
        tail.videoFadeIn = 0
        tail.audioFadeIn = 0
        return (head, tail)
    }
}

public struct AudioLayer: Codable, Equatable, Identifiable, Sendable {
    public var id = UUID()
    public let media: Media
    public var stream = 0
    public var offset = 0.0
    /// The used part of the source, in seconds from its start.
    public var trimStart = 0.0
    public var trimEnd: Double
    public var mix = TrackMix()
    public var fadeIn = 0.0
    public var fadeOut = 0.0

    public init(media: Media) {
        self.media = media
        trimEnd = media.duration
    }

    public var length: Double { trimEnd - trimStart }

    public func split(at time: Double) -> (AudioLayer, AudioLayer)? {
        let cut = trimStart + time - offset
        guard cut > trimStart + 0.001, cut < trimEnd - 0.001 else { return nil }
        var head = self
        var tail = self
        tail.id = UUID()
        head.trimEnd = cut
        head.fadeOut = 0
        tail.trimStart = cut
        tail.offset = time
        tail.fadeIn = 0
        return (head, tail)
    }

    private enum CodingKeys: String, CodingKey {
        case id, media, stream, offset, trimStart, trimEnd, mix, fadeIn, fadeOut
    }

    // Projects saved before trimming existed have no trim keys.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        media = try values.decode(Media.self, forKey: .media)
        stream = try values.decode(Int.self, forKey: .stream)
        offset = try values.decode(Double.self, forKey: .offset)
        trimStart = try values.decodeIfPresent(Double.self, forKey: .trimStart) ?? 0
        trimEnd = try values.decodeIfPresent(Double.self, forKey: .trimEnd) ?? media.duration
        mix = try values.decode(TrackMix.self, forKey: .mix)
        fadeIn = try values.decode(Double.self, forKey: .fadeIn)
        fadeOut = try values.decode(Double.self, forKey: .fadeOut)
    }
}

public enum Canvas: String, Codable, CaseIterable, Sendable {
    /// The first clip's own proportions, like "match first clip" in other editors.
    case source, landscape = "16:9", portrait = "9:16", square = "1:1"

    public var title: String { self == .source ? "Как у клипа" : rawValue }
}

public enum Resolution: Int, Codable, CaseIterable, Sendable {
    /// The first clip's pixels, so the default export never upscales.
    case source = 0, hd = 720, fullHD = 1080, ultraHD = 2160
}

public enum Scaling: String, Codable, CaseIterable, Sendable {
    case lanczos, bilinear
}

public enum LogoPosition: String, Codable, CaseIterable, Sendable {
    case topLeft = "Сверху слева", topRight = "Сверху справа"
    case bottomLeft = "Снизу слева", bottomRight = "Снизу справа"
}

public struct Logo: Codable, Equatable, Sendable {
    public let url: URL
    public var position = LogoPosition.bottomRight

    public init(url: URL) { self.url = url }
}

public enum Codec: String, Codable, CaseIterable, Sendable {
    case h264 = "H.264", hevc = "H.265", vp9 = "VP9", av1 = "AV1"
}

public enum Preset: String, Codable, CaseIterable, Sendable {
    case telegram = "Telegram", youtube = "YouTube 1080p", instagram = "Instagram"
    case compact = "Минимум места", lossless = "Без потерь"
}

public struct Encoding: Codable, Equatable, Sendable {
    public var codec = Codec.h264
    public var hardware = false
    public var quality = 21
    public var audioKbps = 160
    public var lossless = false
    public var twoPass = false
    public var targetMiB = 50.0
    /// One channel in the output. Tape transfers are often mono stored as identical left and right.
    public var mono = false

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case codec, hardware, quality, audioKbps, lossless, twoPass, targetMiB, mono
    }

    // Projects saved before the channel setting existed are stereo.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        codec = try values.decode(Codec.self, forKey: .codec)
        hardware = try values.decode(Bool.self, forKey: .hardware)
        quality = try values.decode(Int.self, forKey: .quality)
        audioKbps = try values.decode(Int.self, forKey: .audioKbps)
        lossless = try values.decode(Bool.self, forKey: .lossless)
        twoPass = try values.decode(Bool.self, forKey: .twoPass)
        targetMiB = try values.decode(Double.self, forKey: .targetMiB)
        mono = try values.decodeIfPresent(Bool.self, forKey: .mono) ?? false
    }
}

public struct HistoryEntry: Codable, Equatable, Identifiable, Sendable {
    public var id = UUID()
    public let title: String
    public var date = Date()

    public init(_ title: String) { self.title = title }
}

public struct Project: Codable, Equatable, Sendable {
    public static let supportedVideo = ["mp4", "mov", "mkv", "avi", "webm", "m4v", "flv", "ts", "mpeg", "mpg"]
    public var version = 1
    public var clips: [Clip] = []
    public var layers: [AudioLayer] = []
    public var canvas = Canvas.source
    public var resolution = Resolution.source
    public var fps = 0
    public var scaling = Scaling.lanczos
    public var logo: Logo?
    public var encoding = Encoding()
    public var history: [HistoryEntry] = []

    public init() {}

    public var duration: Double { clips.reduce(0) { $0 + timelineDuration(of: $1) } }
    public var outputFPS: Double { fps == 0 ? (clips.first?.media.fps ?? 30) : Double(fps) }

    /// Timeline start of every clip, in clip order.
    public var clipStarts: [Double] {
        var position = 0.0
        return clips.map { clip in
            defer { position += timelineDuration(of: clip) }
            return position
        }
    }

    /// Clip boundaries and audio layer edges, sorted and without duplicates.
    public var editPoints: [Double] {
        let total = duration
        let points = clipStarts + [total] + layers.flatMap { [$0.offset, $0.offset + $0.length] }
        return Set(points.map { ($0 * 1_000_000).rounded() / 1_000_000 }).sorted()
    }

    /// Upright size of the first clip's file; "as the source" settings follow it.
    /// Crop is left out on purpose, so cropping doesn't quietly change the size of the whole export.
    public var sourceSize: (width: Int, height: Int)? {
        guard let clip = clips.first, let width = clip.media.width, let height = clip.media.height else { return nil }
        return clip.rotation == .clockwise || clip.rotation == .counterclockwise ? (height, width) : (width, height)
    }

    /// Output frame for `resolution` (the project's own by default). Standard sizes fix the short edge;
    /// "as the source" takes the first clip's short edge, or its exact size when the canvas follows it too.
    public func frameSize(_ resolution: Resolution? = nil) -> (width: Int, height: Int) {
        let resolution = resolution ?? self.resolution
        let source = sourceSize ?? (1920, 1080)
        func even(_ value: Double) -> Int { max(2, Int((value / 2).rounded()) * 2) }
        if resolution == .source && canvas == .source { return (even(Double(source.width)), even(Double(source.height))) }
        let aspect: Double
        switch canvas {
        case .source: aspect = Double(source.width) / Double(max(1, source.height))
        case .landscape: aspect = 16 / 9
        case .portrait: aspect = 9 / 16
        case .square: aspect = 1
        }
        let short = Double(resolution == .source ? min(source.width, source.height) : resolution.rawValue)
        return aspect >= 1 ? (even(short * aspect), even(short)) : (even(short), even(short / aspect))
    }

    func renderSize(maxLongEdge: Int? = nil) -> (width: Int, height: Int) {
        let size = frameSize()
        guard let maxLongEdge, max(size.width, size.height) > maxLongEdge else { return size }
        let factor = Double(maxLongEdge) / Double(max(size.width, size.height))
        return (Int(Double(size.width) * factor / 2) * 2, Int(Double(size.height) * factor / 2) * 2)
    }

    public func outputFrames(of clip: Clip) -> Int {
        let frames = clip.duration * outputFPS
        let nearest = frames.rounded()
        // Container time bases can round a single 24 fps frame to 41 or 42 ms.
        let tolerance = min(0.25, ((clip.media.timestampTick ?? 0) + 0.000_002) * outputFPS / clip.speed)
        return max(1, Int(abs(frames - nearest) <= tolerance ? nearest : frames.rounded(.up)))
    }

    public func timelineDuration(of clip: Clip) -> Double {
        Double(outputFrames(of: clip)) / outputFPS
    }

    public mutating func apply(_ preset: Preset) {
        // Channels follow the sources, not the destination, so presets keep them.
        let mono = encoding.mono
        encoding = Encoding()
        encoding.mono = mono
        switch preset {
        case .telegram:
            canvas = .landscape; resolution = .hd; fps = 30
            encoding.quality = QualityLevel.medium.crf(for: .h264); encoding.audioKbps = 96
        case .youtube:
            canvas = .landscape; resolution = .fullHD; fps = 0
            encoding.quality = QualityLevel.transparent.crf(for: .h264); encoding.audioKbps = 192
        case .instagram:
            canvas = .portrait; resolution = .fullHD; fps = 30
            encoding.quality = QualityLevel.high.crf(for: .h264); encoding.audioKbps = 128
        case .compact:
            resolution = .hd; fps = 24
            encoding.codec = .hevc; encoding.quality = QualityLevel.medium.crf(for: .hevc); encoding.audioKbps = 64
        case .lossless:
            encoding.lossless = true
        }
    }

    public func validate() throws {
        guard version == 1, [0, 24, 25, 30, 50, 60].contains(fps),
              (0...51).contains(encoding.quality), (32...320).contains(encoding.audioKbps),
              encoding.targetMiB.isFinite, encoding.targetMiB > 0,
              Set(clips.map(\.id)).count == clips.count, Set(layers.map(\.id)).count == layers.count,
              logo?.url.isFileURL != false else {
            throw MediaError.invalid("Некорректные настройки проекта или версия JSON.")
        }
        for clip in clips {
            let media = clip.media
            let crop = clip.crop
            guard media.url.isFileURL, let width = media.width, let height = media.height,
                  (2...32768).contains(width), (2...32768).contains(height),
                  let fps = media.fps, fps > 0, fps <= 1000,
                  media.timestampTick.map({ $0.isFinite && $0 > 0 }) != false,
                  (0.5...4).contains(clip.speed),
                  clip.inFrame >= 0, clip.outFrame > clip.inFrame, clip.outFrame <= media.frameTimes.count,
                  media.videoStream >= 0, media.videoStart.isFinite, media.videoStart >= 0,
                  media.duration.isFinite, media.duration <= 1_000_000,
                  media.frameTimes.first == 0, let last = media.frameTimes.last, last < media.duration,
                  zip(media.frameTimes, media.frameTimes.dropFirst()).allSatisfy({ $0.0 <= $0.1 }),
                  crop.left >= 0, crop.left <= width - 2, crop.right >= 0, crop.right <= width - crop.left - 2,
                  crop.top >= 0, crop.top <= height - 2, crop.bottom >= 0, crop.bottom <= height - crop.top - 2,
                  clip.audio.count == media.audio.count, clip.audio.allSatisfy({ valid($0.volume, limit: 2) }),
                  [clip.audioFadeIn, clip.audioFadeOut, clip.videoFadeIn, clip.videoFadeOut].allSatisfy({ valid($0) })
            else { throw MediaError.invalid("Некорректный клип: \(media.url.lastPathComponent).") }
        }
        for layer in layers {
            guard layer.media.url.isFileURL, layer.media.duration.isFinite, layer.media.duration > 0,
                  layer.media.audio.indices.contains(layer.stream), valid(layer.offset),
                  layer.trimStart >= 0, layer.trimEnd > layer.trimStart, layer.trimEnd <= layer.media.duration + 0.001,
                  valid(layer.fadeIn), valid(layer.fadeOut), valid(layer.mix.volume, limit: 2)
            else { throw MediaError.invalid("Некорректная аудиодорожка: \(layer.media.url.lastPathComponent).") }
        }
    }

    private func valid(_ value: Double, limit: Double = 1_000_000) -> Bool { (0...limit).contains(value) }
}
