import Foundation

/// Named quality steps. Each codec has its own CRF scale, so the same step maps to a different number.
public enum QualityLevel: Int, CaseIterable, Sendable {
    case transparent, high, good, medium, low

    public var title: String {
        switch self {
        case .transparent: "Без видимых потерь"
        case .high: "Высокое"
        case .good: "Хорошее"
        case .medium: "Среднее"
        case .low: "Низкое"
        }
    }

    public var detail: String {
        switch self {
        case .transparent: "Отличий от исходника не видно даже при паузе. Самый большой файл."
        case .high: "Потери заметны только при покадровом сравнении."
        case .good: "Хороший баланс для телефонов, мессенджеров и YouTube."
        case .medium: "Мелкие детали и тёмные сцены немного размываются."
        case .low: "Заметные артефакты; только когда размер важнее всего."
        }
    }

    public func crf(for codec: Codec) -> Int {
        let table: [Int]
        switch codec {
        case .h264: table = [18, 21, 23, 26, 30]
        // Measured on VHS and camera footage: VMAF ≈ 99.5, 99, 98, 96.5 and 94 at these steps.
        case .hevc: table = [20, 22, 24, 26, 28]
        case .vp9: table = [24, 30, 34, 38, 44]
        case .av1: table = [22, 28, 33, 38, 45]
        }
        return table[rawValue]
    }

    /// CRF values worth offering: past these ends files only grow or fall apart.
    public static func range(for codec: Codec) -> ClosedRange<Int> {
        switch codec {
        case .h264: 14...34
        case .hevc: 16...34
        case .vp9, .av1: 18...51
        }
    }

    /// The step whose CRF is exactly `crf`, if any.
    public static func exact(_ crf: Int, codec: Codec) -> QualityLevel? {
        allCases.first { $0.crf(for: codec) == crf }
    }

    public static func nearest(_ crf: Int, codec: Codec) -> QualityLevel {
        allCases.min { abs($0.crf(for: codec) - crf) < abs($1.crf(for: codec) - crf) } ?? .good
    }
}

public enum ExportGoal: CaseIterable, Sendable {
    /// Keep everything the sources have.
    case transparent
    /// Noticeably smaller with losses that are hard to see.
    case compact

    public var title: String {
        switch self {
        case .transparent: "Без видимых потерь"
        case .compact: "Компактно, почти без потерь"
        }
    }
}

extension Preset {
    public var summary: String {
        switch self {
        case .telegram: "16:9 · 1280 × 720 · 30 fps · H.264, среднее качество · звук 96 кбит/с"
        case .youtube: "16:9 · 1920 × 1080 · FPS исходника · H.264 без видимых потерь · звук 192 кбит/с"
        case .instagram: "9:16 · 1080 × 1920 · 30 fps · H.264, высокое качество · звук 128 кбит/с"
        case .compact: "1280 × 720 · 24 fps · H.265, среднее качество · звук 64 кбит/с"
        case .lossless: "H.264 без потерь и ALAC. Огромный файл, для дальнейшего монтажа."
        }
    }
}

extension Project {
    /// The preset whose settings the project has right now, if it hasn't been changed by hand since.
    public var matchingPreset: Preset? {
        Preset.allCases.first { preset in
            var copy = self
            copy.apply(preset)
            return copy.canvas == canvas && copy.resolution == resolution && copy.fps == fps && copy.encoding == encoding
        }
    }

    /// Settings that suit the sources for `goal`. Canvas and the edit itself stay as they are.
    /// `encoders` limits the choice to what the FFmpeg build has; nil means "assume everything".
    public func recommended(_ goal: ExportGoal, sources: [URL: MediaDetails], encoders: Set<String>?) -> Project {
        var next = self
        let available = { (codec: Codec) in encoders?.contains(MediaTools.encoder(for: codec, hardware: false)) ?? true }
        next.encoding.lossless = false
        next.encoding.twoPass = false
        next.encoding.hardware = false
        // H.265 keeps the same look at a noticeably smaller size and plays on current phones and Macs.
        next.encoding.codec = available(.hevc) ? .hevc : .h264
        next.encoding.quality = (goal == .transparent ? QualityLevel.transparent : .good).crf(for: next.encoding.codec)

        // Upscaling adds size, not detail. The source size fits when the first clip is the sharpest;
        // otherwise take the largest standard frame that the sharpest clip still fills.
        let edges = clips.map { clip in
            min((clip.media.width ?? 0) - clip.crop.left - clip.crop.right, (clip.media.height ?? 0) - clip.crop.top - clip.crop.bottom)
        }
        let first = edges.first ?? 0, sharpest = edges.max() ?? 0
        var pick = sharpest <= first ? Resolution.source
            : Resolution.allCases.last { $0 != .source && $0.rawValue <= sharpest } ?? .source
        // Compact files stop at 1080p, which is what phones and most screens show anyway.
        if goal == .compact && (pick == .source ? first : pick.rawValue) > Resolution.fullHD.rawValue { pick = .fullHD }
        next.resolution = pick

        // Higher frame rates than the sources only repeat frames.
        let sourceFPS = clips.compactMap(\.media.fps).max() ?? outputFPS
        if fps != 0, Double(fps) > sourceFPS + 0.5 { next.fps = 0 }

        let streams = clips.flatMap { clip in
            clip.audio.enumerated().compactMap { track -> MediaDetails.Audio? in
                guard !track.element.muted, track.element.volume > 0 else { return nil }
                return sources[clip.media.url]?.audio.first { $0.id == track.offset }
            }
        } + layers.compactMap { layer -> MediaDetails.Audio? in
            guard !layer.mix.muted, layer.mix.volume > 0 else { return nil }
            return sources[layer.media.url]?.audio.first { $0.id == layer.stream }
        }
        // Identical channels lose nothing as mono, and one channel needs half the bits.
        next.encoding.mono = !streams.isEmpty && streams.allSatisfy { $0.channels == 1 || $0.identicalChannels == true }
        // AAC at 256 kbit/s stereo or 128 mono is transparent for almost anything; lossy sources need no more than they had.
        let peak = streams.compactMap(\.bitrate).max().map { $0 / 1000 } ?? 160
        let ceiling = next.encoding.mono ? (goal == .transparent ? 128 : 96) : (goal == .transparent ? 256 : 128)
        let wanted = min(ceiling, peak)
        next.encoding.audioKbps = Project.audioBitrates.first { $0 >= wanted } ?? 320
        return next
    }

    public static let audioBitrates = [64, 96, 128, 160, 192, 256, 320]

    /// A short piece of the timeline, `start..<start + length`, as its own project, for size estimates.
    public func excerpt(from start: Double, length: Double) -> Project {
        var piece = self
        piece.history = []
        piece.clips = []
        let end = start + length
        for (clip, clipStart) in zip(clips, clipStarts) {
            let clipEnd = clipStart + timelineDuration(of: clip)
            guard clipEnd > start, clipStart < end else { continue }
            var part = clip
            let from = clip.media.time(at: clip.inFrame) + max(0, start - clipStart) * clip.speed
            let to = clip.media.time(at: clip.inFrame) + (min(end, clipEnd) - clipStart) * clip.speed
            part.inFrame = min(max(clip.inFrame, clip.media.boundary(near: from)), clip.outFrame - 1)
            part.outFrame = max(part.inFrame + 1, min(clip.outFrame, clip.media.boundary(near: to)))
            part.videoFadeIn = 0; part.videoFadeOut = 0; part.audioFadeIn = 0; part.audioFadeOut = 0
            piece.clips.append(part)
        }
        piece.layers = layers.compactMap { layer in
            let layerEnd = layer.offset + layer.length
            guard layerEnd > start, layer.offset < end else { return nil }
            var part = layer
            part.trimStart = layer.trimStart + max(0, start - layer.offset)
            part.trimEnd = layer.trimStart + (min(end, layerEnd) - layer.offset)
            part.offset = max(0, layer.offset - start)
            part.fadeIn = 0; part.fadeOut = 0
            return part.trimEnd > part.trimStart ? part : nil
        }
        return piece
    }
}

extension MediaTools {
    /// Expected size of the export in bytes. Audio-only and two-pass sizes follow from the settings;
    /// otherwise a few short pieces of the edit are encoded with the real settings and scaled up.
    public func estimateSize(_ project: Project, as output: Output) throws -> Int64 {
        let duration = project.duration
        switch output {
        case .wav: return Int64(duration * 48_000 * 2 * (project.encoding.mono ? 1 : 2))
        case .mp3: return Int64(duration * Double(project.encoding.audioKbps) * 1000 / 8)
        case .mp4:
            if project.encoding.twoPass && !project.encoding.lossless {
                return Int64(project.encoding.targetMiB * 1_048_576)
            }
        }
        let piece = 2.0
        let starts = duration <= piece * 4 ? [0.0] : [0.15, 0.5, 0.8].map { duration * $0 }
        let length = duration <= piece * 4 ? duration : piece
        var bytes = 0.0
        var seconds = 0.0
        try inTemporaryDirectory { dir in
            for (index, start) in starts.enumerated() {
                let excerpt = project.excerpt(from: start, length: length)
                guard !excerpt.clips.isEmpty else { continue }
                let file = dir.appending(path: "sample-\(index).mp4")
                try render(excerpt, to: file)
                bytes += Double((try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0)
                seconds += excerpt.duration
            }
        }
        guard seconds > 0 else { return 0 }
        return Int64(bytes / seconds * duration)
    }
}
