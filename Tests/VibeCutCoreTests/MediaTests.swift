import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import VibeCutCore

private final class Reports: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Double] = []
    var values: [Double] { lock.withLock { stored } }
    func append(_ value: Double) { lock.withLock { stored.append(value) } }
}

struct MediaTests {
    let tools = MediaTools()

    @Test func editRenderAndRemux() throws {
        _ = try tools.executable("ffmpeg")
        try tools.inTemporaryDirectory { dir in
            let source = dir.appending(path: "клип (1).mkv")
            try tools.run("ffmpeg", ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=160x120:rate=24:duration=2",
                "-f", "lavfi", "-i", "sine=frequency=440:duration=2",
                "-f", "lavfi", "-i", "sine=frequency=880:duration=2",
                "-map", "0:v", "-map", "1:a", "-map", "2:a", "-c:v", "ffv1", "-c:a", "pcm_s16le", source.path], in: dir)
            let media = try tools.probe(source)
            #expect(media.frameTimes.count == 48)
            #expect(media.audio.count == 2)

            var clip = Clip(media: media)
            clip.inFrame = 5
            clip.outFrame = 17
            clip.speed = 2
            clip.rotation = .clockwise
            clip.crop.left = 5
            clip.videoFadeIn = 0.1
            clip.audio[1].muted = true
            clip.audio[0].volume = 0.25
            var singleFrame = Clip(media: media)
            singleFrame.inFrame = 24
            singleFrame.outFrame = 25
            singleFrame.speed = 4

            var project = Project()
            project.clips = [singleFrame, clip, singleFrame]
            project.clips[2].id = UUID()
            project.canvas = .portrait
            project.resolution = .fullHD
            project.fps = 60
            #expect(project.outputFrames(of: clip) == 15)
            var unretimed = Project()
            singleFrame.speed = 1
            singleFrame.inFrame = 0
            singleFrame.outFrame = 1
            unretimed.clips = [singleFrame]
            #expect(unretimed.outputFrames(of: singleFrame) == 1)
            var layer = AudioLayer(media: try tools.probe(source, indexVideo: false))
            layer.stream = 1
            layer.offset = 0.05
            layer.fadeOut = 0.05
            project.layers = [layer]
            let logo = dir.appending(path: "logo.png")
            try tools.run("ffmpeg", ["-v", "error", "-f", "lavfi", "-i", "color=red@0.5:size=40x20,format=rgba",
                "-frames:v", "1", "-threads", "1", logo.path], in: dir)
            project.logo = Logo(url: logo)
            let decoded = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(project))
            #expect(decoded == project)
            let output = dir.appending(path: "preview.mp4")
            try tools.render(decoded, to: output, preview: true)
            let rendered = try tools.probe(output)
            #expect(rendered.width == 720)
            #expect(rendered.height == 1280)
            #expect(rendered.fps == 60)
            #expect(rendered.frameTimes.count == project.clips.map { project.outputFrames(of: $0) }.reduce(0, +))
            #expect(abs(rendered.duration - project.duration) < 0.001)

            for format in [Output.mp3, .wav] {
                let audio = dir.appending(path: "audio.\(format.rawValue)")
                try tools.render(project, to: audio, as: format)
                #expect(try tools.probe(audio).audio.count == 1)
            }
            let remux = dir.appending(path: "trimmed tracks.mkv")
            try tools.remux(media, keeping: [1], to: remux)
            let remuxed = try tools.probe(remux)
            #expect(remuxed.audio.count == 1)
            #expect(remuxed.frameTimes == media.frameTimes)
            #expect(throws: MediaError.self) { try tools.remux(media, keeping: [], to: source) }
        }
    }

    @Test func variableFrameRateTrimKeepsSelectedSourceFrames() throws {
        try tools.inTemporaryDirectory { dir in
            let source = dir.appending(path: "VFR.mkv")
            try tools.run("ffmpeg", ["-v", "error", "-f", "lavfi", "-i", "color=black:size=160x90:rate=30:duration=0.1",
                "-f", "lavfi", "-i", "color=white:size=160x90:rate=30:duration=0.1",
                "-filter_complex", "[0:v][1:v]concat=n=2:v=1:a=0,setpts=N*N/(30*TB)",
                "-fps_mode", "vfr", "-c:v", "ffv1", source.path], in: dir)
            let media = try tools.probe(source)
            #expect(media.frameTimes.count == 6)
            #expect(media.frameTimes[4] - media.frameTimes[3] > 0.2)
            #expect(try tools.still(media, frame: 3).prefix(4) == Data([137, 80, 78, 71]))
            var project = Project()
            var clip = Clip(media: media)
            clip.inFrame = 3
            clip.outFrame = 4
            project.clips = [clip]
            project.fps = 30
            let output = dir.appending(path: "white.mp4")
            try tools.render(project, to: output, preview: true)
            let first = try tools.run("ffmpeg", ["-v", "error", "-i", output.path, "-map", "0:v",
                "-frames:v", "1", "-pix_fmt", "gray", "-f", "rawvideo", "-"], in: dir)
            #expect(first[360 * 1280 + 640] > 240)
        }
    }

    @Test func movPacketIndexMatchesDecodedVFRFrames() throws {
        try tools.inTemporaryDirectory { dir in
            let source = dir.appending(path: "reordered.mov")
            try tools.run("ffmpeg", ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=160x90:rate=24:duration=4",
                "-vf", "select=not(eq(n\\,15))", "-fps_mode", "vfr",
                "-c:v", "libx264", "-g", "24", "-bf", "2", "-x264-params", "b-adapt=0",
                "-output_ts_offset", "0.25", source.path], in: dir)
            let indexed = try tools.probe(source)
            let decoded = try tools.probe(source, usePacketIndex: false)
            #expect(indexed.indexedStartPTS != nil)
            #expect(indexed.frameTimes.count == decoded.frameTimes.count)
            #expect(zip(indexed.frameTimes, decoded.frameTimes).allSatisfy { abs($0 - $1) < 0.000_002 })
            #expect(abs(indexed.duration - decoded.duration) < 0.000_002)
            #expect(abs(indexed.videoStart - decoded.videoStart) < 0.000_002)
            for frame in [0, 1, 9, indexed.frameTimes.count - 1] {
                #expect(try tools.still(indexed, frame: frame) == tools.still(decoded, frame: frame))
            }
            let oldProjectMedia = try JSONEncoder().encode(decoded)
            #expect(try JSONDecoder().decode(Media.self, from: oldProjectMedia) == decoded)

            let edited = dir.appending(path: "edit-list.mov")
            try tools.run("ffmpeg", ["-v", "error", "-ss", "0.71", "-i", source.path,
                "-map", "0:v", "-c", "copy", edited.path], in: dir)
            let fallback = try tools.probe(edited)
            #expect(fallback.indexedStartPTS == nil)
            #expect(fallback == (try tools.probe(edited, usePacketIndex: false)))
        }
    }

    @MainActor @Test func nativeSourcePreviewReadsExactVFRFrames() async throws {
        let dir = URL.temporaryDirectory.appending(path: "VibeCut-source-test-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer {
            do { try FileManager.default.removeItem(at: dir) }
            catch { Issue.record("Could not remove test directory: \(error)") }
        }
        let source = dir.appending(path: "adjacent.mov")
        try tools.run("ffmpeg", ["-v", "error", "-f", "lavfi", "-i", "color=black:size=1440x2560:rate=30:duration=0.1",
            "-f", "lavfi", "-i", "color=white:size=1440x2560:rate=30:duration=0.1",
            "-filter_complex", "[0:v][1:v]concat=n=2:v=1:a=0,setpts=N*N/(30*TB)",
            "-fps_mode", "vfr", "-c:v", "libx264", "-bf", "0", source.path], in: dir)
        let media = try tools.probe(source)
        let black = try #require(try await NativePreview.sourceFrame(media, frame: 2))
        let white = try #require(try await NativePreview.sourceFrame(media, frame: 3))
        let fallbackData = try tools.still(media, frame: 3)
        let png = try #require(CGImageSourceCreateWithData(fallbackData as CFData, nil))
        let fallback = try #require(CGImageSourceCreateImageAtIndex(png, 0, nil))
        for image in [black, white, fallback] {
            #expect(image.width == 1080)
            #expect(image.height == 1920)
        }
        let gray = try #require(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
                                         bytesPerRow: 1, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
        let pixel = try #require(gray.data?.assumingMemoryBound(to: UInt8.self))
        let rect = CGRect(x: 0, y: 0, width: 1, height: 1)
        gray.draw(black, in: rect)
        #expect(pixel.pointee < 16)
        gray.draw(white, in: rect)
        #expect(pixel.pointee > 240)
        gray.draw(fallback, in: rect)
        #expect(pixel.pointee > 240)
    }

    @Test func splitTrimmedLayersAndReportProgress() throws {
        try tools.inTemporaryDirectory { dir in
            let source = dir.appending(path: "clip.mkv")
            try tools.run("ffmpeg", ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=160x90:rate=24:duration=2",
                "-f", "lavfi", "-i", "sine=frequency=440:duration=2", "-c:v", "ffv1", "-c:a", "pcm_s16le", source.path], in: dir)
            let media = try tools.probe(source)
            var clip = Clip(media: media)
            clip.videoFadeIn = 0.2
            clip.videoFadeOut = 0.3
            #expect(clip.split(at: clip.inFrame) == nil)
            let (head, tail) = try #require(clip.split(at: 20))
            #expect(head.outFrame == 20 && tail.inFrame == 20 && head.id != tail.id)
            #expect(head.videoFadeOut == 0 && tail.videoFadeIn == 0 && tail.videoFadeOut == 0.3)
            #expect(media.boundary(near: media.frameTimes[10] + 0.01) == 10)
            #expect(media.boundary(near: media.frameTimes[10] + 0.03) == 11)

            var layer = AudioLayer(media: try tools.probe(source, indexVideo: false))
            layer.offset = 0.25
            layer.trimStart = 0.5
            layer.trimEnd = 1.5
            let (first, second) = try #require(layer.split(at: 0.75))
            #expect(abs(first.length - 0.5) < 0.000_001 && abs(second.trimStart - 1) < 0.000_001 && second.offset == 0.75)

            // Layers saved before trimming existed decode as untrimmed.
            var legacy = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(layer)) as? [String: Any])
            legacy["trimStart"] = nil
            legacy["trimEnd"] = nil
            let old = try JSONDecoder().decode(AudioLayer.self, from: JSONSerialization.data(withJSONObject: legacy))
            #expect(old.trimStart == 0 && old.trimEnd == old.media.duration)

            var project = Project()
            project.clips = [head, tail]
            project.layers = [layer]
            #expect(project.editPoints.contains(1.25))
            let encoders = try tools.encoders()
            #expect(encoders.contains("libx264") && encoders.contains("aac") && !encoders.contains("------"))
            let waveform = try tools.waveform(source, stream: 0)
            #expect(abs(waveform.count - 200) <= 1)
            #expect(waveform.dropFirst(10).prefix(100).allSatisfy { (0.1...0.2).contains($0) })
            #expect(try tools.thumbnail(media, at: 1, height: 40).prefix(2) == Data([0xFF, 0xD8]))

            let reports = Reports()
            let output = dir.appending(path: "audio.wav")
            try tools.render(project, to: output, as: .wav) { reports.append($0) }
            #expect(reports.values.last == 1)
            #expect(zip(reports.values, reports.values.dropFirst()).allSatisfy { $0 <= $1 })
            #expect(abs(try tools.probe(output).duration - project.duration) < 0.01)
        }
    }

    @Test func encodingModes() throws {
        try tools.inTemporaryDirectory { dir in
            let source = dir.appending(path: "video.mkv")
            try tools.run("ffmpeg", ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=160x90:rate=24:duration=1",
                "-c:v", "ffv1", source.path], in: dir)
            var project = Project()
            project.resolution = .hd
            project.clips = [Clip(media: try tools.probe(source))]
            project.clips[0].stabilization = .basic
            let result = dir.appending(path: "output.mp4")
            project.apply(.lossless)
            try tools.render(project, to: result)
            #expect(try tools.probe(result).audio.first?.name.contains("alac") == true)

            project.encoding.lossless = false
            project.encoding.twoPass = true
            project.encoding.targetMiB = 0.1
            for codec in [Codec.h264, .hevc, .vp9] {
                project.encoding.codec = codec
                let reports = Reports()
                try tools.render(project, to: result) { reports.append($0) }
                #expect(try tools.probe(result).frameTimes.count == 24)
                // Both passes report, each covering half of the bar.
                #expect(reports.values.contains(0.5) && reports.values.last == 1)
            }
            project.encoding.twoPass = false
            project.encoding.codec = .av1
            try tools.render(project, to: result)
            #expect(try tools.probe(result).frameTimes.count == 24)
        }
    }

    @Test func importsPopularContainers() throws {
        try tools.inTemporaryDirectory { dir in
            let formats = [
                ("mp4", "mp4", "libx264"), ("mov", "mov", "libx264"), ("mkv", "matroska", "libx264"),
                ("avi", "avi", "mpeg4"), ("webm", "webm", "libvpx-vp9"), ("m4v", "mp4", "libx264"),
                ("flv", "flv", "libx264"), ("ts", "mpegts", "mpeg2video"), ("mpeg", "mpeg", "mpeg2video")
            ]
            for (ext, container, codec) in formats {
                let file = dir.appending(path: "video.\(ext)")
                try tools.run("ffmpeg", ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=160x90:rate=25:duration=0.48",
                    "-c:v", codec, "-f", container, file.path], in: dir)
                let media = try tools.probe(file)
                #expect(media.frameTimes.count == 12, "\(ext)")
                #expect(media.width == 160, "\(ext)")
            }
        }
    }

    @MainActor @Test(arguments: [true, false]) func nativePreviewComposesTrimmedClipsWithSound(usePacketIndex: Bool) async throws {
        let dir = URL.temporaryDirectory.appending(path: "VibeCut-native-test-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer {
            do { try FileManager.default.removeItem(at: dir) }
            catch { Issue.record("Could not remove test directory: \(error)") }
        }
        let source = dir.appending(path: "clip.mp4")
        try tools.run("ffmpeg", ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=160x90:rate=24:duration=1",
            "-f", "lavfi", "-i", "sine=frequency=440:duration=1", "-c:v", "libx264", "-c:a", "aac", source.path], in: dir)
        let media = try tools.probe(source, usePacketIndex: usePacketIndex)
        var project = Project()
        var clip = Clip(media: media)
        clip.inFrame = 6
        clip.outFrame = 18
        clip.speed = 2
        project.canvas = .portrait
        project.resolution = .ultraHD
        project.clips = [clip, Clip(media: media)]
        let item = try #require(try await NativePreview.make(project))
        let duration = try await item.asset.load(.duration)
        #expect(abs(duration.seconds - 1.25) < 0.000_01)
        #expect(item.videoComposition?.renderSize == CGSize(width: 1080, height: 1920))
        #expect(item.videoComposition?.instructions.count == 2)
        #expect(item.audioMix?.inputParameters.count == 2)

        let reader = try AVAssetReader(asset: item.asset)
        let tracks = try await item.asset.loadTracks(withMediaType: .video)
        let output = AVAssetReaderVideoCompositionOutput(videoTracks: tracks, videoSettings: nil)
        output.videoComposition = item.videoComposition
        reader.add(output)
        #expect(reader.startReading())
        var frames = 0
        while output.copyNextSampleBuffer() != nil { frames += 1 }
        #expect(frames == 30)
        #expect(reader.status == .completed)
    }
}
