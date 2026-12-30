import SwiftUI
import VibeCutCore

/// Codecs, bitrates and layout of a source file, as rows for an inspector form.
struct SourceInfo: View {
    let url: URL
    /// Audio streams the edit uses; others are shown dimmed.
    var usedAudio: Set<Int>?
    @State private var details: MediaDetails?
    @State private var failed = false

    var body: some View {
        Section("Исходный файл") {
            if let details {
                // FFprobe calls every MP4 "QuickTime / MOV", so the extension comes first.
                row("Контейнер", [url.pathExtension.uppercased(), details.container, details.size.map(Format.size) ?? ""]
                    .filter { !$0.isEmpty }.joined(separator: " · "))
                if let bitrate = details.bitrate { row("Битрейт файла", Format.bitrate(bitrate)) }
                // Rows in one Form section need distinct ids, or SwiftUI mixes video and audio rows up.
                ForEach(Array(details.video.enumerated()).map { (key: "video-\($0.offset)", index: $0.offset, video: $0.element) },
                        id: \.key) { _, index, video in
                    row(details.video.count > 1 ? "Видео \(index + 1)" : "Видео", Format.video(video))
                }
                ForEach(details.audio.map { (key: "audio-\($0.id)", audio: $0) }, id: \.key) { _, audio in
                    let used = usedAudio?.contains(audio.id) ?? true
                    row(details.audio.count > 1 || usedAudio != nil ? "Аудио \(audio.id + 1)" : "Аудио",
                        Format.audio(audio) + (used ? "" : "\nне используется"))
                        .opacity(used ? 1 : 0.55)
                }
                if details.audio.isEmpty { row("Аудио", "нет") }
                if details.subtitles > 0 { row("Субтитры", "\(details.subtitles)") }
            } else if failed {
                Text("Не удалось прочитать сведения о файле.").foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: url) {
            details = await MediaPreviews.shared.details(url)
            failed = details == nil
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        LabeledContent(label) {
            Text(value).multilineTextAlignment(.trailing).textSelection(.enabled)
        }
        .font(.callout)
    }
}

extension Project {
    /// Short edge of the sharpest clip after crop: the most detail any frame size can show.
    var sharpestSourceEdge: Int? {
        clips.map { min(($0.media.width ?? 0) - $0.crop.left - $0.crop.right, ($0.media.height ?? 0) - $0.crop.top - $0.crop.bottom) }
            .filter { $0 > 0 }.max()
    }

    /// Picker label: "Как в исходнике · 720 × 576" or "1920 × 1080 — больше исходника".
    func resolutionTitle(_ resolution: Resolution) -> String {
        let size = frameSize(resolution)
        let dimensions = "\(size.width) × \(size.height)"
        if resolution == .source { return "Как в исходнике · " + dimensions }
        guard let edge = sharpestSourceEdge, Double(min(size.width, size.height)) > Double(edge) * 1.05 else { return dimensions }
        return dimensions + " — больше исходника"
    }
}

enum Format {
    static func bitrate(_ bps: Int) -> String {
        bps >= 1_000_000
            ? (Double(bps) / 1_000_000).formatted(.number.precision(.fractionLength(1))) + " Мбит/с"
            : "\(Int((Double(bps) / 1000).rounded())) кбит/с"
    }

    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static func video(_ video: MediaDetails.Video) -> String {
        let first = [codec(video.codec, video.profile),
                     video.width.flatMap { width in video.height.map { "\(width) × \($0)" } },
                     video.fps.map { $0.formatted(.number.precision(.fractionLength(0...2))) + " fps" }]
        let second = [video.bitrate.map(bitrate), video.pixelFormat, video.bitDepth.map { "\($0) бит" }, video.colorSpace]
        return [first, second].map { $0.compactMap { $0 }.joined(separator: " · ") }.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    static func audio(_ audio: MediaDetails.Audio) -> String {
        let layout = channels(audio.layout, audio.channels).map { audio.identicalChannels == true ? $0 + " (каналы одинаковые)" : $0 }
        let first = [codec(audio.codec, audio.profile), audio.sampleRate.map(sampleRate), layout, audio.bitrate.map(bitrate)]
        let second = [audio.language, audio.title]
        return [first, second].map { $0.compactMap { $0 }.joined(separator: " · ") }.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    /// "AAC 128 кбит/с" for short hints.
    static func audioShort(_ audio: MediaDetails.Audio) -> String {
        [audio.codec.uppercased(), audio.bitrate.map(bitrate)].compactMap { $0 }.joined(separator: " ")
    }

    private static func codec(_ name: String, _ profile: String?) -> String {
        [name.uppercased(), profile].compactMap { $0 }.joined(separator: " ")
    }

    private static func sampleRate(_ hz: Int) -> String {
        (Double(hz) / 1000).formatted(.number.precision(.fractionLength(0...1))) + " кГц"
    }

    private static func channels(_ layout: String?, _ count: Int?) -> String? {
        switch layout {
        case "mono": "моно"
        case "stereo": "стерео"
        case let layout?: layout
        case nil: count.map { "\($0) кан." }
        }
    }
}
