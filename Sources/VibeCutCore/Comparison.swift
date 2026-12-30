import Foundation

/// A short piece of the edit encoded twice: as it will be exported, and as a near-lossless reference.
public struct Comparison: Sendable {
    /// ProRes 422 HQ at the source resolution, with the same edit applied.
    public let original: URL
    /// The real export settings.
    public let export: URL
    public let start: Double
    public let length: Double
    public let exportBytes: Int64
    /// Mean SSIM of the export against the reference, 0...1.
    public let ssim: Double?
    /// Mean VMAF, 0...100, when FFmpeg is built with libvmaf.
    public let vmaf: Double?
    /// Pixel size of the reference picture.
    public let width: Int
    public let height: Int

    public enum Grade: Sendable {
        case invisible, subtle, visible, obvious, unknown

        /// What the scores mean for someone who doesn't know the metrics.
        public var title: String {
            switch self {
            case .invisible: "Отличий не видно"
            case .subtle: "Отличия почти незаметны"
            case .visible: "Мелкие потери видны при сравнении"
            case .obvious: "Потери заметны"
            case .unknown: "Оценка недоступна"
            }
        }
    }

    /// VMAF when it was measured, since it follows what people see more closely; SSIM otherwise.
    public var grade: Grade {
        if let vmaf { return vmaf >= 95 ? .invisible : vmaf >= 90 ? .subtle : vmaf >= 80 ? .visible : .obvious }
        guard let ssim else { return .unknown }
        return ssim >= 0.99 ? .invisible : ssim >= 0.98 ? .subtle : ssim >= 0.95 ? .visible : .obvious
    }
}

extension MediaTools {
    /// Encodes `length` seconds from `start` with the export settings and as a reference, into `directory`,
    /// then scores the export against the reference. The caller owns and removes the files.
    public func compare(_ project: Project, from start: Double, length: Double = 4, in directory: URL,
                        progress: (@Sendable (Double) -> Void)? = nil) throws -> Comparison {
        let from = max(0, min(start, project.duration - length))
        let piece = project.excerpt(from: from, length: min(length, project.duration))
        guard !piece.clips.isEmpty else { throw MediaError.invalid("В этом месте монтажа нет видео.") }
        // The reference keeps every source pixel unless the export itself is larger.
        var reference = piece
        let sourceEdge = piece.sourceSize.map { min($0.width, $0.height) } ?? 0
        let exportFrame = piece.frameSize()
        if sourceEdge >= min(exportFrame.width, exportFrame.height) { reference.resolution = .source }
        let id = UUID().uuidString.prefix(8)
        let original = directory.appending(path: "original-\(id).mov")
        let export = directory.appending(path: "export-\(id).mp4")
        try render(reference, to: original, as: .mp4, preview: false, reference: true) { progress?($0 * 0.4) }
        try render(piece, to: export, as: .mp4) { progress?(0.4 + $0 * 0.4) }
        let size = reference.frameSize()
        let ssim = try? score(export, against: original, size: size, filter: "ssim=stats_file=score.log") { log in
            let values = log.split(whereSeparator: \.isNewline).compactMap { line in
                line.split(separator: " ").first { $0.hasPrefix("All:") }.flatMap { Double($0.dropFirst(4)) }
            }
            return values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
        }
        progress?(0.9)
        let vmaf = try? score(export, against: original, size: size,
                              filter: "libvmaf=log_path=score.log:log_fmt=json:n_threads=\(ProcessInfo.processInfo.activeProcessorCount)") { log in
            struct Report: Decodable {
                struct Pooled: Decodable { struct Mean: Decodable { let mean: Double }; let vmaf: Mean }
                let pooled_metrics: Pooled
            }
            return (try? JSONDecoder().decode(Report.self, from: Data(log.utf8)))?.pooled_metrics.vmaf.mean
        }
        progress?(1)
        let bytes = (try? FileManager.default.attributesOfItem(atPath: export.path)[.size] as? NSNumber)?.int64Value ?? 0
        return Comparison(original: original, export: export, start: from, length: piece.duration, exportBytes: bytes,
                          ssim: ssim, vmaf: vmaf, width: size.width, height: size.height)
    }

    /// Runs a two-input metric filter with the export scaled to the reference size and reads its log.
    private func score(_ export: URL, against original: URL, size: (width: Int, height: Int), filter: String,
                       parse: (String) -> Double?) throws -> Double? {
        try inTemporaryDirectory { dir in
            try run("ffmpeg", ["-hide_banner", "-loglevel", "error", "-nostdin", "-i", export.path, "-i", original.path,
                "-lavfi", "[0:v]scale=\(size.width):\(size.height):flags=bicubic,format=yuv420p[d];[1:v]format=yuv420p[r];[d][r]\(filter)",
                "-f", "null", "-"], in: dir)
            return parse(try String(contentsOf: dir.appending(path: "score.log"), encoding: .utf8))
        }
    }
}
