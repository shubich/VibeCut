import Foundation

public enum Output: String, CaseIterable, Sendable {
    case mp4, mp3, wav
}

extension MediaTools {
    public static let proxyPreviewLongEdge = 1280

    /// `progress` receives the completed share of the whole render, 0...1, from a background thread.
    public func render(_ project: Project, to destination: URL, as output: Output = .mp4, preview: Bool = false,
                       progress: (@Sendable (Double) -> Void)? = nil) throws {
        try render(project, to: destination, as: output, preview: preview, reference: false, progress: progress)
    }

    /// `reference` writes ProRes 422 HQ with PCM sound in MOV: practically lossless, and AVFoundation plays it.
    func render(_ project: Project, to destination: URL, as output: Output, preview: Bool, reference: Bool,
                progress: (@Sendable (Double) -> Void)?) throws {
        try project.validate()
        guard !project.clips.isEmpty else { throw MediaError.invalid("Добавьте хотя бы один видеоклип.") }
        let sources = project.clips.map(\.media.url) + project.layers.map(\.media.url) + [project.logo?.url].compactMap { $0 }
        try writeOutput(destination, sources: sources) { pending, dir in
            let video = output == .mp4
            let twoPass = video && project.encoding.twoPass && !project.encoding.lossless && !preview && !reference
            let analyses = video ? project.clips.filter { $0.stabilization == .vidstab }.count : 0
            let passes = Double(analyses + (twoPass ? 2 : 1))
            var finished = 0.0
            func pass(_ duration: Double) -> RunProgress? {
                guard let progress else { return nil }
                defer { finished += 1 }
                let done = finished
                return RunProgress(duration: duration) { progress((done + $0) / passes) }
            }
            let fps = project.outputFPS
            let (width, height) = project.renderSize(maxLongEdge: preview ? Self.proxyPreviewLongEdge : nil)
            var graph = FilterGraph()
            var inputs: [String] = []
            var videoSegments: [String] = []
            var audioSegments: [String] = []
            for (index, clip) in project.clips.enumerated() {
                inputs += ["-i", clip.media.url.path]
                let frames = project.outputFrames(of: clip)
                let duration = project.timelineDuration(of: clip)
                if video {
                    let source = "[\(index):v:\(clip.media.videoStream)]"
                    let trim = "trim=start_frame=\(clip.inFrame):end_frame=\(clip.outFrame),setpts=PTS-STARTPTS"
                    var filters = [trim]
                    switch clip.stabilization {
                    case .none: break
                    case .basic: filters.append("deshake")
                    case .vidstab:
                        let stats = "clip-\(index).trf"
                        do {
                            try run("ffmpeg", base + ["-i", clip.media.url.path, "-map", "0:v:\(clip.media.videoStream)",
                                "-an", "-vf", "\(trim),vidstabdetect=result=\(stats)", "-f", "null", "-"], in: dir,
                                progress: pass(clip.sourceDuration))
                        } catch let error as MediaError {
                            if error.localizedDescription.contains("No such filter") ||
                                error.localizedDescription.contains("Filter not found") {
                                throw MediaError.invalid("В этой сборке FFmpeg нет VidStab. Выберите Deshake или установите FFmpeg с libvidstab.")
                            }
                            throw error
                        }
                        filters.append("vidstabtransform=input=\(stats):smoothing=15")
                    }
                    let crop = clip.crop
                    if crop != Crop() {
                        filters.append("crop=iw-\(crop.left + crop.right):ih-\(crop.top + crop.bottom):\(crop.left):\(crop.top):exact=1")
                    }
                    switch clip.rotation {
                    case .none: break
                    case .clockwise: filters.append("transpose=clock")
                    case .half: filters += ["hflip", "vflip"]
                    case .counterclockwise: filters.append("transpose=cclock")
                    }
                    filters += ["settb=AVTB", "setpts=PTS/\(number(clip.speed))",
                        "tpad=stop_mode=clone:stop_duration=\(number(max(1, 2 / fps)))",
                        "fps=\(number(fps))", "trim=end_frame=\(frames)",
                        "scale=\(width):\(height):force_original_aspect_ratio=decrease:force_divisible_by=2:reset_sar=1:flags=\(project.scaling.rawValue)",
                        "pad=\(width):\(height):(ow-iw)/2:(oh-ih)/2", "format=yuv420p"]
                    filters += fades("fade", in: clip.videoFadeIn, out: clip.videoFadeOut, duration: duration)
                    videoSegments.append(graph.add(source, filters))
                }
                let start = clip.media.videoStart + clip.media.time(at: clip.inFrame)
                let end = start + clip.sourceDuration
                let tracks = clip.audio.enumerated().compactMap { track, mix -> String? in
                    guard !mix.muted, mix.volume > 0 else { return nil }
                    return graph.add("[\(index):a:\(track)]", [
                        audioFormat, "atrim=start=\(number(start)):end=\(number(end))",
                        "asetpts=PTS-\(number(start))/TB",
                        "aresample=async=1:first_pts=0"
                    ] + tempo(clip.speed) + ["volume=\(number(mix.volume))"] + fitAudio(duration))
                }
                var segment = graph.mix(tracks, duration: duration)
                let audioFades = fades("afade", in: clip.audioFadeIn, out: clip.audioFadeOut, duration: duration)
                if !audioFades.isEmpty { segment = graph.add(segment, audioFades) }
                audioSegments.append(segment)
            }
            let total = project.duration
            var audioTracks = [graph.concat(audioSegments, video: false)]
            for layer in project.layers where !layer.mix.muted && layer.mix.volume > 0 && layer.offset < total {
                let index = inputs.count / 2
                inputs += ["-i", layer.media.url.path]
                let duration = min(layer.length, total - layer.offset)
                audioTracks.append(graph.add("[\(index):a:\(layer.stream)]",
                    [audioFormat, "atrim=start=\(number(layer.trimStart)):end=\(number(layer.trimEnd))",
                     "asetpts=PTS-STARTPTS", "volume=\(number(layer.mix.volume))"]
                    + fitAudio(duration)
                    + fades("afade", in: layer.fadeIn, out: layer.fadeOut, duration: duration)
                    + ["adelay=\(Int((layer.offset * 48000).rounded()))S:all=1"] + fitAudio(total)))
            }
            let audio = graph.mix(audioTracks, duration: total)
            var audioMap = ["-map", audio]
            if video {
                var picture = graph.add(graph.concat(videoSegments, video: true), ["settb=AVTB", "setpts=N/(\(number(fps))*TB)"])
                if let logo = project.logo {
                    let index = inputs.count / 2
                    inputs += ["-i", logo.url.path]
                    let mark = graph.add("[\(index):v:0]", ["format=rgba",
                        "scale=\(max(2, width / 5)):\(max(2, height / 5)):force_original_aspect_ratio=decrease"])
                    let coords: String
                    switch logo.position {
                    case .topLeft: coords = "x=12:y=12"
                    case .topRight: coords = "x=W-w-12:y=12"
                    case .bottomLeft: coords = "x=12:y=H-h-12"
                    case .bottomRight: coords = "x=W-w-12:y=H-h-12"
                    }
                    picture = graph.add(picture + mark, ["overlay=\(coords):eof_action=repeat"])
                }
                let settings = preview ? Encoding() : project.encoding
                if settings.mono { audioMap += ["-ac", "1"] }
                if reference {
                    try run("ffmpeg", base + inputs + ["-filter_complex", graph.expression, "-map", picture]
                        + ["-c:v", "prores_ks", "-profile:v", "3", "-vendor", "apl0", "-pix_fmt", "yuv422p10le"]
                        + audioMap + ["-c:a", "pcm_s16le", "-r", number(fps), "-map_metadata", "-1", "-f", "mov", pending.path],
                        in: dir, progress: pass(total))
                    return
                }
                if settings.lossless {
                    audioMap += ["-c:a", "alac"]
                } else {
                    audioMap += ["-c:a", "aac", "-b:a", "\(preview ? 96 : settings.audioKbps)k"]
                }
                let common = base + inputs + ["-filter_complex", graph.expression, "-map", picture]
                let format = ["-r", number(fps), "-movflags", "+faststart", "-map_metadata", "-1", "-f", "mp4", pending.path]
                if twoPass {
                    guard !settings.hardware, settings.codec != .av1 else {
                        throw MediaError.invalid("Два прохода доступны для программных H.264, H.265 и VP9.")
                    }
                    let bps = floor((settings.targetMiB * 1_048_576 * 8 * 0.985 / total) - Double(settings.audioKbps * 1000))
                    guard (32_000...1_000_000_000).contains(bps) else {
                        throw MediaError.invalid("Целевой размер несовместим с длительностью и битрейтом аудио.")
                    }
                    let codec = encoder(settings, preview: preview) + ["-b:v", String(Int(bps))]
                    let first = graph.expression + ";\(audio)anullsink"
                    let firstPass = base + inputs + ["-filter_complex", first, "-map", picture, "-an"]
                    try run("ffmpeg", firstPass + codec + passArguments(settings.codec, pass: 1) + ["-r", number(fps), "-f", "null", "-"],
                            in: dir, progress: pass(total))
                    try run("ffmpeg", common + codec + passArguments(settings.codec, pass: 2) + audioMap + format,
                            in: dir, progress: pass(total))
                } else {
                    try run("ffmpeg", common + encoder(settings, preview: preview) + audioMap + format, in: dir, progress: pass(total))
                }
            } else {
                audioMap += output == .mp3 ? ["-c:a", "libmp3lame", "-b:a", "\(project.encoding.audioKbps)k"] : ["-c:a", "pcm_s16le"]
                if project.encoding.mono { audioMap += ["-ac", "1"] }
                try run("ffmpeg", base + inputs + ["-filter_complex", graph.expression] + audioMap
                    + ["-map_metadata", "-1", "-f", output.rawValue, pending.path], in: dir, progress: pass(total))
            }
        }
    }

    public func remux(_ media: Media, keeping tracks: Set<Int>, to destination: URL) throws {
        guard tracks.isSubset(of: Set(media.audio.map(\.id))) else {
            throw MediaError.invalid("Выбраны несуществующие дорожки.")
        }
        try writeOutput(destination, sources: [media.url]) { pending, dir in
            let audioMaps = tracks.sorted().flatMap { ["-map", "0:a:\($0)"] }
            try run("ffmpeg", base + ["-i", media.url.path, "-map", "0:v"] + audioMaps
                + ["-map", "0:s?", "-map", "0:t?", "-c", "copy", "-f", "matroska", pending.path], in: dir)
        }
    }

    private var base: [String] { ["-hide_banner", "-loglevel", "error", "-nostdin", "-y"] }

    private func encoder(_ settings: Encoding, preview: Bool) -> [String] {
        if preview { return ["-c:v", "libx264", "-preset", "ultrafast", "-crf", "21"] }
        if settings.lossless { return ["-c:v", "libx264", "-preset", "fast", "-qp", "0"] }
        let quality = String(settings.quality)
        switch settings.codec {
        case .h264, .hevc:
            let hevc = settings.codec == .hevc
            let tag = hevc ? ["-tag:v", "hvc1"] : []
            if settings.hardware {
                let hardwareQuality = String(max(1, Int(100 - 100 * Double(settings.quality) / 51)))
                return ["-c:v", hevc ? "hevc_videotoolbox" : "h264_videotoolbox", "-allow_sw", "0", "-q:v", hardwareQuality] + tag
            }
            return ["-c:v", hevc ? "libx265" : "libx264", "-preset", "fast"]
                + (settings.twoPass ? [] : ["-crf", quality]) + tag
        case .vp9:
            return ["-c:v", "libvpx-vp9", "-row-mt", "1", "-cpu-used", "3"]
                + (settings.twoPass ? [] : ["-crf", quality, "-b:v", "0"])
        case .av1:
            return ["-c:v", "libsvtav1", "-preset", "8", "-crf", quality]
        }
    }

    private func passArguments(_ codec: Codec, pass: Int) -> [String] {
        if codec == .hevc { return ["-x265-params", "pass=\(pass):stats=vibecut-x265.log"] }
        return ["-pass", String(pass), "-passlogfile", "vibecut-pass"]
    }

    private func writeOutput(_ destination: URL, sources: [URL], work: (URL, URL) throws -> Void) throws {
        let path = destination.resolvingSymlinksInPath().standardizedFileURL
        guard destination.isFileURL, !sources.contains(where: { $0.resolvingSymlinksInPath().standardizedFileURL == path }) else {
            throw MediaError.invalid("Нельзя записать результат поверх исходного файла.")
        }
        for source in sources where !FileManager.default.isReadableFile(atPath: source.path) {
            throw MediaError.invalid("Не удаётся открыть исходник: \(source.path)")
        }
        let pending = destination.deletingLastPathComponent().appending(path: ".vibecut-\(UUID())")
        defer {
            if FileManager.default.fileExists(atPath: pending.path) {
                do { try FileManager.default.removeItem(at: pending) }
                catch { NSLog("VibeCut: output cleanup failed: %@", error.localizedDescription) }
            }
        }
        try inTemporaryDirectory { dir in try work(pending, dir) }
        try Task.checkCancellation()
        guard rename(pending.path, destination.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: destination.path])
        }
    }
}

private let audioFormat = "aresample=48000:async=1:first_pts=0,aformat=sample_fmts=fltp:channel_layouts=stereo"

private func number(_ value: Double) -> String {
    String(format: "%.9f", locale: Locale(identifier: "en_US_POSIX"), value)
}

private func fitAudio(_ duration: Double) -> [String] {
    ["apad", "atrim=duration=\(number(duration))"]
}

private func fades(_ filter: String, in fadeIn: Double, out fadeOut: Double, duration: Double) -> [String] {
    var result: [String] = []
    if fadeIn > 0 { result.append("\(filter)=t=in:st=0:d=\(number(min(fadeIn, duration)))") }
    if fadeOut > 0 {
        result.append("\(filter)=t=out:st=\(number(max(0, duration - fadeOut))):d=\(number(min(fadeOut, duration)))")
    }
    return result
}

private func tempo(_ speed: Double) -> [String] {
    if speed == 1 { return [] }
    if speed > 2 { return ["atempo=2", "atempo=\(number(speed / 2))"] }
    return ["atempo=\(number(speed))"]
}

private struct FilterGraph {
    private var chains: [String] = []
    var expression: String { chains.joined(separator: ";") }

    mutating func add(_ inputs: String, _ filters: [String]) -> String {
        let label = "[f\(chains.count)]"
        chains.append(inputs + filters.joined(separator: ",") + label)
        return label
    }

    mutating func mix(_ tracks: [String], duration: Double) -> String {
        if tracks.isEmpty { return add("", ["anullsrc=r=48000:cl=stereo"] + fitAudio(duration)) }
        if tracks.count == 1 { return tracks[0] }
        return add(tracks.joined(), ["amix=inputs=\(tracks.count):normalize=0:dropout_transition=0",
            "alimiter=limit=0.98:level=0:latency=1"] + fitAudio(duration))
    }

    mutating func concat(_ segments: [String], video: Bool) -> String {
        if segments.count == 1 { return segments[0] }
        let streams = video ? "v=1:a=0" : "v=0:a=1"
        return add(segments.joined(), ["concat=n=\(segments.count):\(streams)"])
    }
}
