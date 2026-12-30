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

    public func probe(_ url: URL, indexVideo: Bool = true) throws -> Media {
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
            if indexVideo, let video, let videoIndex {
                let listing = try run("ffprobe", [
                    "-v", "error", "-select_streams", "v:\(videoIndex)", "-show_frames",
                    "-show_entries", "frame=best_effort_timestamp_time,duration_time", "-of", "compact=p=0", url.path
                ], in: dir)
                var first: Double?
                var lastDuration: Double?
                for line in String(decoding: listing, as: UTF8.self).split(whereSeparator: \.isNewline) {
                    let fields = line.split(separator: "|")
                    guard fields.contains(where: { $0.hasPrefix("best_effort_timestamp_time=") }) else { continue }
                    guard let pts = field("best_effort_timestamp_time", in: fields), pts.isFinite else {
                        throw MediaError.invalid("Не удалось получить временные метки кадров: \(url.lastPathComponent).")
                    }
                    let origin = first ?? pts
                    first = origin
                    frameTimes.append(pts - origin)
                    lastDuration = field("duration_time", in: fields)
                }
                guard let first, let last = frameTimes.last else {
                    throw MediaError.invalid("Не найдены декодируемые видеокадры: \(url.lastPathComponent).")
                }
                videoStart = max(0, first - containerStart)
                fps = rate(video.avg_frame_rate) ?? rate(video.r_frame_rate)
                let fallback = fps.map { 1 / $0 } ?? 1 / 30.0
                duration = last + (lastDuration.flatMap { $0 > 0 ? $0 : nil }
                    ?? Double(video.duration ?? "").flatMap { $0 > last ? $0 - last : nil } ?? fallback)
                if fps == nil { fps = Double(frameTimes.count) / duration }
            }
            let angle = video?.side_data_list?.compactMap(\.rotation).first ?? Int(video?.tags?["rotate"] ?? "") ?? 0
            let flip = abs(angle % 180) == 90
            guard duration.isFinite, duration > 0, !frameTimes.isEmpty || !audio.isEmpty else {
                throw MediaError.invalid("Файл не содержит читаемого видео или аудио: \(url.lastPathComponent).")
            }
            return Media(url: url, duration: duration, videoStart: videoStart, fps: fps, timestampTick: rate(video?.time_base),
                         width: flip ? video?.height : video?.width, height: flip ? video?.width : video?.height,
                         videoStream: videoIndex ?? 0, frameTimes: frameTimes, audio: audio)
        }
    }

    public func still(_ media: Media, frame: Int) throws -> Data {
        guard media.frameTimes.indices.contains(frame) else {
            throw MediaError.invalid("Номер кадра вне диапазона.")
        }
        return try inTemporaryDirectory { dir in
            try run("ffmpeg", ["-v", "error", "-nostdin", "-i", media.url.path, "-map", "0:v:\(media.videoStream)",
                "-vf", "select=eq(n\\,\(frame)),scale=960:540:force_original_aspect_ratio=decrease:reset_sar=1",
                "-frames:v", "1", "-threads", "1", "-c:v", "png", "-f", "image2pipe", "-"], in: dir)
        }
    }

    private func field(_ key: String, in fields: [Substring]) -> Double? {
        fields.first { $0.hasPrefix(key + "=") }.flatMap { Double($0.dropFirst(key.count + 1)) }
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

    @discardableResult
    func run(_ name: String, _ args: [String], in directory: URL) throws -> Data {
        try Task.checkCancellation()
        let out = directory.appending(path: "stdout")
        let err = directory.appending(path: "stderr")
        try Data().write(to: out)
        try Data().write(to: err)
        let stdout = try FileHandle(forWritingTo: out)
        let stderr = try FileHandle(forWritingTo: err)
        defer { stdout.closeFile(); stderr.closeFile() }
        let process = Process()
        process.executableURL = try executable(name)
        process.arguments = args
        process.currentDirectoryURL = directory
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = stderr
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        try process.run()
        while finished.wait(timeout: .now() + 0.1) == .timedOut {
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
        guard process.terminationStatus == 0 else {
            let details = try Data(contentsOf: err).suffix(8192)
            throw MediaError.process(name, String(decoding: details, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return try Data(contentsOf: out, options: .mappedIfSafe)
    }
}

private struct Probe: Decodable {
    struct Format: Decodable {
        let duration: String?
        let start_time: String?
    }

    struct Stream: Decodable {
        struct Disposition: Decodable { let attached_pic: Int? }
        struct SideData: Decodable { let rotation: Int? }
        let codec_type: String?
        let codec_name: String?
        let duration: String?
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
