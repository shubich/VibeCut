import Foundation

public enum MediaError: LocalizedError, Sendable {
    case invalid(String)
    case missingTool(String)
    case process(String, String)

    public var errorDescription: String? {
        switch self {
        case let .invalid(message): message
        case let .missingTool(name): "Не найден \(name). Установите FFmpeg или задайте путь к нему (см. README)."
        case let .process(tool, message): "\(tool): \(message)"
        }
    }
}

public struct MediaTools: Sendable {
    public init() {}

    public func executable(_ name: String) throws -> URL {
        let env = ProcessInfo.processInfo.environment
        if let path = env["VIBECUT_\(name.uppercased())"], !path.isEmpty {
            guard path.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: path) else {
                throw MediaError.invalid("VIBECUT_\(name.uppercased()): нужен абсолютный путь к исполняемому файлу.")
            }
            return URL(fileURLWithPath: path)
        }
        let paths = ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin", "/usr/bin"]
            + (env["PATH"] ?? "").split(separator: ":").map(String.init).filter { $0.hasPrefix("/") }
        for directory in paths {
            let url = URL(fileURLWithPath: directory).appending(path: name)
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        throw MediaError.missingTool(name)
    }

    /// `progress` gets the indexed share of the video, 0...1, while frames have to be decoded.
    public func probe(_ url: URL, indexVideo: Bool = true, progress: (@Sendable (Double) -> Void)? = nil) throws -> Media {
        try probe(url, indexVideo: indexVideo, usePacketIndex: true, progress: progress)
    }

    func probe(_ url: URL, indexVideo: Bool = true, usePacketIndex: Bool,
               progress: (@Sendable (Double) -> Void)? = nil) throws -> Media {
        try inTemporaryDirectory { dir in
            let metadata = try run("ffprobe", ["-v", "error", "-show_streams", "-show_format", "-of", "json", url.path], in: dir)
            let info = try JSONDecoder().decode(Probe.self, from: metadata)
            let videos = info.streams.filter { $0.codec_type == "video" }
            let videoIndex = videos.firstIndex { $0.disposition?.attached_pic != 1 }
            let video = videoIndex.map { videos[$0] }
            let audio = info.streams.filter { $0.codec_type == "audio" }.enumerated().map { index, stream in
                let details = [stream.tags?["language"], stream.tags?["title"], stream.codec_name].compactMap { $0 }
                return AudioStream(id: index, name: (["Дорожка \(index + 1)"] + details).joined(separator: " · "))
            }
            let containerStart = Double(info.format?.start_time ?? "") ?? 0
            let fileDuration = Double(info.format?.duration ?? "")
                ?? info.streams.compactMap { Double($0.duration ?? "") }.max() ?? 0
            var frameTimes: [Double] = []
            var duration = fileDuration
            var videoStart = 0.0
            var fps: Double?
            var indexedStartPTS: Int64?
            if indexVideo, let video, let videoIndex {
                let index: FrameIndex
                if usePacketIndex, info.format?.format_name?.split(separator: ",").contains("mov") == true,
                   let packets = try packetIndex(url, video: video, stream: videoIndex, in: dir) {
                    index = packets
                } else {
                    // Containers often lack a frame count; duration × rate is close enough for a progress bar.
                    let expected = Int(video.nb_frames ?? "") ?? Int(((Double(video.duration ?? "") ?? fileDuration)
                        * (rate(video.avg_frame_rate) ?? rate(video.r_frame_rate) ?? 30)).rounded())
                    index = try decodedIndex(url, stream: videoIndex, in: dir,
                                             progress: progress.map { RunProgress(expectedLines: max(1, expected), report: $0) })
                }
                frameTimes = index.times
                indexedStartPTS = index.startPTS
                videoStart = max(0, index.origin - containerStart)
                fps = rate(video.avg_frame_rate) ?? rate(video.r_frame_rate)
                let last = frameTimes[frameTimes.count - 1]
                let fallback = fps.map { 1 / $0 } ?? 1 / 30.0
                duration = last + (index.lastDuration.flatMap { $0 > 0 ? $0 : nil }
                    ?? Double(video.duration ?? "").flatMap { $0 > last ? $0 - last : nil } ?? fallback)
                if fps == nil { fps = Double(frameTimes.count) / duration }
            }
            let angle = video?.side_data_list?.compactMap(\.rotation).first ?? Int(video?.tags?["rotate"] ?? "") ?? 0
            let flip = abs(angle % 180) == 90
            guard duration.isFinite, duration > 0, !frameTimes.isEmpty || !audio.isEmpty else {
                throw MediaError.invalid("Файл не содержит читаемого видео или аудио: \(url.lastPathComponent).")
            }
            return Media(url: url, duration: duration, videoStart: videoStart, fps: fps, timestampTick: rate(video?.time_base),
                         indexedStartPTS: indexedStartPTS, width: flip ? video?.height : video?.width,
                         height: flip ? video?.width : video?.height, videoStream: videoIndex ?? 0,
                         frameTimes: frameTimes, audio: audio)
        }
    }

    private struct FrameIndex {
        let times: [Double]
        let origin: Double
        let lastDuration: Double?
        var startPTS: Int64? = nil
    }

    private func packetIndex(_ url: URL, video: Probe.Stream, stream: Int, in dir: URL) throws -> FrameIndex? {
        guard video.codec_name == "h264" || video.codec_name == "hevc",
              let count = Int(video.nb_frames ?? ""), count > 0,
              let start = video.start_pts, start >= 0, let duration = video.duration_ts, duration > 0,
              let tick = rate(video.time_base), tick.isFinite, tick >= 0.000_001 else { return nil }
        let (end, overflow) = start.addingReportingOverflow(duration)
        guard !overflow, end < (1 << 53) else { return nil }
        let listing = try run("ffprobe", [
            "-v", "error", "-select_streams", "v:\(stream)", "-show_packets",
            "-show_entries", "packet=pts,duration,flags", "-of", "compact=p=0", url.path
        ], in: dir)
        var samples: [(pts: Int64, duration: Int64)] = []
        for line in String(decoding: listing, as: UTF8.self).split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: "|")
            guard let flags = field("flags", in: fields), !flags.isEmpty,
                  flags.allSatisfy({ $0 == "K" || $0 == "_" }),
                  !samples.isEmpty || flags.contains("K"),
                  let pts = field("pts", in: fields).flatMap({ Int64($0) }), pts >= start, pts < end,
                  let duration = field("duration", in: fields).flatMap({ Int64($0) }),
                  duration > 0, duration <= end - pts else { return nil }
            samples.append((pts, duration))
        }
        guard samples.count == count else { return nil }
        // B-frames are stored in decode order, not in the order shown to the user.
        samples.sort { $0.pts < $1.pts }
        guard samples.first?.pts == start, let last = samples.last, last.pts + last.duration == end,
              zip(samples, samples.dropFirst()).allSatisfy({ $0.pts < $1.pts }) else { return nil }
        // Match FFprobe's decoded time fields, including rounding before subtracting the origin.
        func timestamp(_ pts: Int64) -> Double { (Double(pts) * tick * 1_000_000).rounded() / 1_000_000 }
        let origin = timestamp(start)
        return FrameIndex(times: samples.map { timestamp($0.pts) - origin },
                          origin: origin, lastDuration: timestamp(last.duration), startPTS: start)
    }

    private func decodedIndex(_ url: URL, stream: Int, in dir: URL, progress: RunProgress? = nil) throws -> FrameIndex {
        // Frame threads decode several times faster and report the same timestamps in the same order.
        let listing = try run("ffprobe", [
            "-v", "error", "-threads", "0", "-select_streams", "v:\(stream)", "-show_frames",
            "-show_entries", "frame=best_effort_timestamp_time,duration_time", "-of", "compact=p=0", url.path
        ], in: dir, progress: progress)
        var first: Double?
        var lastDuration: Double?
        var frameTimes: [Double] = []
        for line in String(decoding: listing, as: UTF8.self).split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: "|")
            guard let timestamp = field("best_effort_timestamp_time", in: fields) else { continue }
            guard let pts = Double(timestamp), pts.isFinite else {
                throw MediaError.invalid("Не удалось получить временные метки кадров: \(url.lastPathComponent).")
            }
            let origin = first ?? pts
            first = origin
            frameTimes.append(pts - origin)
            lastDuration = field("duration_time", in: fields).flatMap { Double($0) }
        }
        guard let first else {
            throw MediaError.invalid("Не найдены декодируемые видеокадры: \(url.lastPathComponent).")
        }
        return FrameIndex(times: frameTimes, origin: first, lastDuration: lastDuration)
    }

    static let sourcePreviewLongEdge = 1920

    public func still(_ media: Media, frame: Int) throws -> Data {
        guard media.frameTimes.indices.contains(frame) else {
            throw MediaError.invalid("Номер кадра вне диапазона.")
        }
        return try inTemporaryDirectory { dir in
            let input = ["-i", media.url.path, "-map", "0:v:\(media.videoStream)"]
            let edge = Self.sourcePreviewLongEdge
            let output = ",scale=w='min(iw,\(edge))':h='min(ih,\(edge))':force_original_aspect_ratio=decrease:reset_sar=1"
            func image(_ seek: [String], selecting expression: String, endingAt endPTS: Int64? = nil) throws -> Data {
                let trim = endPTS.map { "trim=end_pts=\($0)," } ?? ""
                return try run("ffmpeg", ["-v", "error", "-nostdin"] + seek + input + [
                    "-vf", trim + "select=\(expression)" + output, "-frames:v", "1", "-threads", "1",
                    "-c:v", "png", "-f", "image2pipe", "-"
                ], in: dir)
            }
            if let pts = media.indexedPTS(at: frame), pts >= 0, pts < (1 << 53),
               let tick = media.timestampTick {
                let seconds = Double(pts) * tick
                if seconds.isFinite {
                    let seek = String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), max(0, seconds - 0.001))
                    // End the read at the target even if the seek skips that frame.
                    let data = try image(["-seek_timestamp", "1", "-ss", seek, "-copyts"],
                                         selecting: "eq(pts\\,\(pts))", endingAt: pts + 1)
                    if !data.isEmpty { return data }
                }
            }
            let data = try image([], selecting: "eq(n\\,\(frame))")
            guard !data.isEmpty else { throw MediaError.invalid("Не удалось декодировать кадр \(frame + 1).") }
            return data
        }
    }

    private func field(_ key: String, in fields: [Substring]) -> Substring? {
        fields.first { $0.hasPrefix(key + "=") }?.dropFirst(key.count + 1)
    }

    private func rate(_ fraction: String?) -> Double? {
        guard let parts = fraction?.split(separator: "/"), parts.count == 2,
              let numerator = Double(parts[0]), let denominator = Double(parts[1]),
              numerator > 0, denominator > 0 else { return nil }
        return numerator / denominator
    }

    func inTemporaryDirectory<T>(_ work: (URL) throws -> T) throws -> T {
        let dir = FileManager.default.temporaryDirectory.appending(path: "VibeCut-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer {
            do { try FileManager.default.removeItem(at: dir) }
            catch { NSLog("VibeCut: temporary directory cleanup failed: %@", error.localizedDescription) }
        }
        return try work(dir)
    }

    /// Codecs, bitrates and layout of a file, read fresh with FFprobe. Not stored in projects.
    public func details(_ url: URL) throws -> MediaDetails {
        let data = try inTemporaryDirectory { dir in
            try run("ffprobe", ["-v", "error", "-show_streams", "-show_format", "-of", "json", url.path], in: dir)
        }
        let info = try JSONDecoder().decode(Probe.self, from: data)
        func number(_ text: String?) -> Int? { text.flatMap { Double($0) }.map { Int($0.rounded()) } }
        // Matroska keeps per-stream bitrates in tags instead of `bit_rate`.
        func bitrate(_ stream: Probe.Stream) -> Int? {
            number(stream.bit_rate) ?? number(stream.tags?["BPS"]) ?? number(stream.tags?["BPS-eng"])
        }
        let videos = info.streams.filter { $0.codec_type == "video" && $0.disposition?.attached_pic != 1 }
        let audios = info.streams.filter { $0.codec_type == "audio" }
        let length = Double(info.format?.duration ?? "") ?? 0
        return MediaDetails(
            container: info.format?.format_long_name ?? info.format?.format_name ?? "—",
            size: info.format?.size.flatMap { Int64($0) },
            bitrate: number(info.format?.bit_rate),
            video: videos.map { stream in
                MediaDetails.Video(codec: stream.codec_name ?? "?", profile: stream.profile, width: stream.width,
                                   height: stream.height, fps: rate(stream.avg_frame_rate) ?? rate(stream.r_frame_rate),
                                   bitrate: bitrate(stream), pixelFormat: stream.pix_fmt,
                                   bitDepth: number(stream.bits_per_raw_sample), colorSpace: stream.color_space)
            },
            audio: audios.enumerated().map { index, stream in
                var rate = bitrate(stream)
                // Uncompressed audio often has no bitrate field; it follows from the sample format.
                if rate == nil, let bits = stream.bits_per_sample, bits > 0, let sampleRate = number(stream.sample_rate),
                   let channels = stream.channels {
                    rate = bits * sampleRate * channels
                }
                return MediaDetails.Audio(id: index, codec: stream.codec_name ?? "?", profile: stream.profile,
                                          sampleRate: number(stream.sample_rate), channels: stream.channels,
                                          layout: stream.channel_layout, bitrate: rate,
                                          language: stream.tags?["language"].flatMap { $0 == "und" ? nil : $0 },
                                          title: stream.tags?["title"],
                                          identicalChannels: stream.channels == 2 ? try? sameChannels(url, stream: index, length: length) : nil)
            },
            subtitles: info.streams.filter { $0.codec_type == "subtitle" }.count)
    }

    /// Compares the left−right difference with the signal in three 10-second pieces. Channels that differ
    /// by less than 50 dB below the signal are the same recording twice. Nil when every piece is silent.
    func sameChannels(_ url: URL, stream: Int, length: Double) throws -> Bool? {
        let starts = length > 40 ? [0.1, 0.5, 0.9].map { max(0, length * $0 - 5) } : [0]
        var heard = false
        for start in starts {
            let levels = try inTemporaryDirectory { dir -> (Double, Double)? in
                func meter(_ mix: String, _ file: String) -> String {
                    "pan=mono|c0=\(mix),astats=metadata=1:measure_perchannel=none:measure_overall=RMS_level,"
                        + "ametadata=print:key=lavfi.astats.Overall.RMS_level:file=\(file)"
                }
                try run("ffmpeg", ["-v", "error", "-nostdin", "-ss", String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), start),
                    "-t", "10", "-i", url.path, "-filter_complex",
                    "[0:a:\(stream)]asplit[a][b];[a]\(meter("c0-c1", "difference.txt"))[x];[b]\(meter("0.5*c0+0.5*c1", "signal.txt"))[y]",
                    "-map", "[x]", "-map", "[y]", "-f", "null", "-"], in: dir)
                func last(_ file: String) -> Double? {
                    (try? String(contentsOf: dir.appending(path: file), encoding: .utf8))?
                        .split(whereSeparator: \.isNewline).last { $0.hasPrefix("lavfi.astats") }
                        .flatMap { $0.split(separator: "=").last }.flatMap { Double($0) }
                }
                guard let difference = last("difference.txt"), let signal = last("signal.txt") else { return nil }
                return (difference, signal)
            }
            // -inf means digital silence on that side of the comparison.
            guard let (difference, signal) = levels, signal.isFinite, signal > -70 else { continue }
            heard = true
            if difference.isFinite && difference > signal - 50 { return false }
        }
        return heard ? true : nil
    }

    /// Names of the encoders that this FFmpeg build provides, such as `libx264`.
    public func encoders() throws -> Set<String> {
        let listing = try inTemporaryDirectory { dir in try run("ffmpeg", ["-hide_banner", "-nostdin", "-encoders"], in: dir) }
        let lines = String(decoding: listing, as: UTF8.self).split(whereSeparator: \.isNewline)
        return Set(lines.drop { !$0.contains("------") }.dropFirst().compactMap { line in
            line.split(separator: " ", omittingEmptySubsequences: true).dropFirst().first.map(String.init)
        })
    }

    /// The FFmpeg encoder that a codec choice needs.
    public static func encoder(for codec: Codec, hardware: Bool) -> String {
        switch codec {
        case .h264: hardware ? "h264_videotoolbox" : "libx264"
        case .hevc: hardware ? "hevc_videotoolbox" : "libx265"
        case .vp9: "libvpx-vp9"
        case .av1: "libsvtav1"
        }
    }

    /// Peak level per 1/`perSecond` of a second, 0...1.
    public func waveform(_ url: URL, stream: Int, perSecond: Int = 100) throws -> [Float] {
        let window = 40
        let data = try inTemporaryDirectory { dir in
            try run("ffmpeg", ["-v", "error", "-nostdin", "-i", url.path, "-map", "0:a:\(stream)", "-vn",
                "-ac", "1", "-ar", String(perSecond * window), "-c:a", "pcm_s16le", "-f", "s16le", "-"], in: dir)
        }
        return data.withUnsafeBytes { raw in
            let count = raw.count / 2
            return stride(from: 0, to: count, by: window).map { first in
                var peak: Int32 = 0
                for index in first..<min(count, first + window) {
                    peak = max(peak, abs(Int32(raw.loadUnaligned(fromByteOffset: index * 2, as: Int16.self))))
                }
                return Float(peak) / 32768
            }
        }
    }

    /// A small JPEG of the frame shown at `seconds` from the first video frame.
    public func thumbnail(_ media: Media, at seconds: Double, height: Int) throws -> Data {
        let start = String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), max(0, media.videoStart + seconds))
        return try inTemporaryDirectory { dir in
            try run("ffmpeg", ["-v", "error", "-nostdin", "-ss", start, "-i", media.url.path,
                "-map", "0:v:\(media.videoStream)", "-frames:v", "1", "-vf", "scale=-2:\(height)",
                "-c:v", "mjpeg", "-f", "image2pipe", "-"], in: dir)
        }
    }

    @discardableResult
    func run(_ name: String, _ args: [String], in directory: URL, progress: RunProgress? = nil) throws -> Data {
        try Task.checkCancellation()
        let out = directory.appending(path: "stdout")
        let err = directory.appending(path: "stderr")
        let report = directory.appending(path: "progress")
        try Data().write(to: out)
        try Data().write(to: err)
        try Data().write(to: report)
        let stdout = try FileHandle(forWritingTo: out)
        let stderr = try FileHandle(forWritingTo: err)
        defer { stdout.closeFile(); stderr.closeFile() }
        let process = Process()
        process.executableURL = try executable(name)
        process.arguments = progress == nil || progress?.expectedLines != nil ? args
            : ["-progress", report.path, "-stats_period", "0.25"] + args
        var bytesPerLine: Double?
        process.currentDirectoryURL = directory
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = stderr
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        try process.run()
        while finished.wait(timeout: .now() + 0.1) == .timedOut {
            if let progress, let expected = progress.expectedLines {
                // Listings grow one line per item; the first lines tell how long a line is.
                let size = (try? FileManager.default.attributesOfItem(atPath: out.path)[.size] as? NSNumber)?.doubleValue ?? 0
                if bytesPerLine == nil, size > 2048, let head = try? FileHandle(forReadingFrom: out) {
                    let sample = (try? head.read(upToCount: 2048)) ?? Data()
                    try? head.close()
                    let lines = sample.filter { $0 == 10 }.count
                    if lines > 0 { bytesPerLine = Double(sample.count) / Double(lines) }
                }
                if let bytesPerLine { progress.report(min(0.99, size / bytesPerLine / Double(expected))) }
            } else if let progress, let seconds = Self.encodedSeconds(in: report), progress.duration > 0 {
                progress.report(min(1, seconds / progress.duration))
            }
            if Task.isCancelled {
                process.terminate()
                if finished.wait(timeout: .now() + 2) == .timedOut {
                    _ = kill(process.processIdentifier, SIGKILL)
                    finished.wait()
                }
                throw CancellationError()
            }
        }
        try Task.checkCancellation()
        if process.terminationStatus == 0 { progress?.report(1) }
        guard process.terminationStatus == 0 else {
            let details = try Data(contentsOf: err).suffix(8192)
            throw MediaError.process(name, String(decoding: details, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return try Data(contentsOf: out, options: .mappedIfSafe)
    }

    /// The last `out_time_us` that FFmpeg wrote to its `-progress` file.
    private static func encodedSeconds(in file: URL) -> Double? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(), size > 0 else { return nil }
        try? handle.seek(toOffset: size > 1024 ? size - 1024 : 0)
        guard let tail = try? handle.readToEnd() else { return nil }
        let line = String(decoding: tail, as: UTF8.self).split(whereSeparator: \.isNewline)
            .last { $0.hasPrefix("out_time_us=") }
        return line.flatMap { Double($0.dropFirst("out_time_us=".count)) }.map { $0 / 1_000_000 }
    }
}

/// Either FFmpeg's own `-progress` against a duration, or the growth of a listing against an expected line count.
struct RunProgress {
    var duration = 0.0
    var expectedLines: Int?
    let report: (Double) -> Void
}

private struct Probe: Decodable {
    struct Format: Decodable {
        let format_name: String?
        let format_long_name: String?
        let duration: String?
        let start_time: String?
        let size: String?
        let bit_rate: String?
    }

    struct Stream: Decodable {
        struct Disposition: Decodable { let attached_pic: Int? }
        struct SideData: Decodable { let rotation: Int? }
        let codec_type: String?
        let codec_name: String?
        let profile: String?
        let bit_rate: String?
        let pix_fmt: String?
        let bits_per_raw_sample: String?
        let bits_per_sample: Int?
        let color_space: String?
        let sample_rate: String?
        let channels: Int?
        let channel_layout: String?
        let duration: String?
        let start_pts: Int64?
        let duration_ts: Int64?
        let nb_frames: String?
        let avg_frame_rate: String?
        let r_frame_rate: String?
        let time_base: String?
        let width: Int?
        let height: Int?
        let tags: [String: String]?
        let disposition: Disposition?
        let side_data_list: [SideData]?
    }

    let streams: [Stream]
    let format: Format?
}

public struct MediaDetails: Equatable, Sendable {
    public struct Video: Equatable, Sendable {
        public let codec: String
        public let profile: String?
        public let width: Int?
        public let height: Int?
        public let fps: Double?
        /// Bits per second.
        public let bitrate: Int?
        public let pixelFormat: String?
        public let bitDepth: Int?
        public let colorSpace: String?
    }

    public struct Audio: Equatable, Identifiable, Sendable {
        /// Index among the file's audio streams, as in `AudioStream.id`.
        public let id: Int
        public let codec: String
        public let profile: String?
        public let sampleRate: Int?
        public let channels: Int?
        public let layout: String?
        /// Bits per second.
        public let bitrate: Int?
        public let language: String?
        public let title: String?
        /// Two channels carrying the same signal, as tape transfers often do; nil when not stereo or silent.
        public let identicalChannels: Bool?
    }

    public let container: String
    public let size: Int64?
    /// Bits per second for the whole file.
    public let bitrate: Int?
    public let video: [Video]
    public let audio: [Audio]
    public let subtitles: Int
}
