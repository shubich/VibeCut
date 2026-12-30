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
            project.canvas = .landscape
            project.resolution = .hd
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
            let details = try tools.details(source)
            #expect(details.container.contains("Matroska"))
            #expect(details.video.first?.width == 160 && details.video.first?.codec == "ffv1")
            #expect(details.audio.first?.sampleRate == 44100 && details.audio.first?.channels == 1)
            #expect(details.audio.first?.bitrate == 44100 * 16)
            let mp3 = dir.appending(path: "music.mp3")
            try tools.run("ffmpeg", ["-v", "error", "-f", "lavfi", "-i", "sine=duration=1", "-b:a", "192k", mp3.path], in: dir)
            #expect(try tools.details(mp3).audio.first?.bitrate == 192_000)
            // Matroska has no frame table, so its frames are decoded and progress follows the listing.
            let indexing = Reports()
            let decoded = try tools.probe(source, progress: { indexing.append($0) })
            #expect(decoded.frameTimes == media.frameTimes)
            #expect(indexing.values.allSatisfy { (0...1).contains($0) })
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

    @MainActor @Test func nativePreviewCropsLikeTheExport() async throws {
        let dir = URL.temporaryDirectory.appending(path: "VibeCut-crop-test-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer {
            do { try FileManager.default.removeItem(at: dir) }
            catch { Issue.record("Could not remove test directory: \(error)") }
        }
        // Black on the left, white on the right; the second file plays the same frames rotated by a display matrix.
        let plain = dir.appending(path: "plain.mov")
        try tools.run("ffmpeg", ["-v", "error", "-f", "lavfi", "-i", "color=black:size=160x180:rate=24:duration=0.5",
            "-f", "lavfi", "-i", "color=white:size=160x180:rate=24:duration=0.5",
            "-filter_complex", "[0:v][1:v]hstack", "-c:v", "libx264", "-pix_fmt", "yuv420p", plain.path], in: dir)
        let rotated = dir.appending(path: "rotated.mov")
        try tools.run("ffmpeg", ["-v", "error", "-display_rotation", "90", "-i", plain.path, "-c", "copy", rotated.path], in: dir)
        #expect(try tools.probe(rotated).width == 180)

        func centerOfExport(_ project: Project) throws -> UInt8 {
            let output = dir.appending(path: "export.mp4")
            try tools.render(project, to: output, preview: true)
            let frame = try tools.run("ffmpeg", ["-v", "error", "-i", output.path, "-frames:v", "1",
                "-pix_fmt", "gray", "-f", "rawvideo", "-"], in: dir)
            return frame[(project.renderSize().height / 2) * project.renderSize().width + project.renderSize().width / 2]
        }

        func centerOfPreview(_ project: Project) async throws -> UInt8 {
            let item = try #require(try await NativePreview.make(project))
            let reader = try AVAssetReader(asset: item.asset)
            let output = AVAssetReaderVideoCompositionOutput(videoTracks: try await item.asset.loadTracks(withMediaType: .video),
                videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
            output.videoComposition = item.videoComposition
            reader.add(output)
            #expect(reader.startReading())
            let buffer = try #require(output.copyNextSampleBuffer().flatMap(CMSampleBufferGetImageBuffer))
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let base = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
            let offset = CVPixelBufferGetBytesPerRow(buffer) * (CVPixelBufferGetHeight(buffer) / 2) + CVPixelBufferGetWidth(buffer) / 2 * 4
            return base[offset + 1]
        }

        for source in [plain, rotated] {
            let media = try tools.probe(source)
            var centers: [UInt8] = []
            for keepFirstHalf in [true, false] {
                var clip = Clip(media: media)
                // Keep one half of the upright picture; for the rotated file that is the top or bottom half.
                let rotatedSource = source == rotated
                switch (rotatedSource, keepFirstHalf) {
                case (false, true): clip.crop.right = 160
                case (false, false): clip.crop.left = 160
                case (true, true): clip.crop.bottom = 160
                case (true, false): clip.crop.top = 160
                }
                var project = Project()
                project.canvas = .landscape
                project.resolution = .hd
                project.clips = [clip]
                let exported = try centerOfExport(project)
                let previewed = try await centerOfPreview(project)
                #expect(abs(Int(exported) - Int(previewed)) < 40, "\(source.lastPathComponent) \(keepFirstHalf): export \(exported), preview \(previewed)")
                centers.append(exported)
            }
            #expect(abs(Int(centers[0]) - Int(centers[1])) > 150, "\(source.lastPathComponent): crop must pick different halves")
        }
    }

    @Test func comparisonScoresExportAgainstReference() async throws {
        let dir = URL.temporaryDirectory.appending(path: "VibeCut-compare-test-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appending(path: "clip.mp4")
        try tools.run("ffmpeg", ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=25:duration=6",
            "-f", "lavfi", "-i", "sine=duration=6", "-c:v", "libx264", "-crf", "12", "-pix_fmt", "yuv420p", "-c:a", "aac",
            source.path], in: dir)
        var project = Project()
        project.clips = [Clip(media: try tools.probe(source))]
        var scores: [Double] = []
        for level in [QualityLevel.transparent, .low] {
            project.encoding.quality = level.crf(for: .h264)
            let result = try tools.compare(project, from: 1, length: 2, in: dir)
            let original = try tools.probe(result.original)
            let export = try tools.probe(result.export)
            #expect(original.width == 640 && export.width == 640)
            #expect(original.frameTimes.count == export.frameTimes.count && export.frameTimes.count == 50)
            #expect(try await AVURLAsset(url: result.original).load(.isPlayable))
            #expect(result.exportBytes > 0 && result.start == 1)
            let ssim = try #require(result.ssim)
            #expect((0.5...1).contains(ssim))
            scores.append(result.vmaf ?? ssim * 100)
        }
        #expect(scores[0] > scores[1], "\(scores)")
    }

    @Test func monoStoredAsStereoExportsAsMono() throws {
        try tools.inTemporaryDirectory { dir in
            // Left and right identical, like a tape transfer; then a real stereo file with different tones.
            let twin = dir.appending(path: "twin.mp4")
            try tools.run("ffmpeg", ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=320x240:rate=25:duration=50",
                "-f", "lavfi", "-i", "sine=frequency=330:duration=50", "-filter_complex", "[1:a]pan=stereo|c0=c0|c1=c0[a]",
                "-map", "0:v", "-map", "[a]", "-c:v", "libx264", "-c:a", "aac", "-b:a", "256k", twin.path], in: dir)
            let wide = dir.appending(path: "wide.wav")
            try tools.run("ffmpeg", ["-v", "error", "-f", "lavfi", "-i", "sine=f=440:d=3", "-f", "lavfi", "-i", "sine=f=660:d=3",
                "-filter_complex", "[0][1]join=inputs=2:channel_layout=stereo", wide.path], in: dir)
            let single = dir.appending(path: "single.wav")
            try tools.run("ffmpeg", ["-v", "error", "-f", "lavfi", "-i", "sine=d=2", single.path], in: dir)
            let twinDetails = try tools.details(twin)
            #expect(twinDetails.audio.first?.identicalChannels == true)
            #expect(try tools.details(wide).audio.first?.identicalChannels == false)
            #expect(try tools.details(single).audio.first?.identicalChannels == nil)

            var project = Project()
            project.clips = [Clip(media: try tools.probe(twin))]
            let advice = project.recommended(.transparent, sources: [twin: twinDetails], encoders: nil)
            #expect(advice.encoding.mono && advice.encoding.audioKbps == 128)
            var preset = advice
            preset.apply(.telegram)
            #expect(preset.encoding.mono && preset.matchingPreset == .telegram)

            project.encoding.mono = true
            project.clips[0].outFrame = 50
            for output in [Output.mp4, .mp3, .wav] {
                let file = dir.appending(path: "mono.\(output.rawValue)")
                try tools.render(project, to: file, as: output)
                #expect(try tools.details(file).audio.first?.channels == 1, "\(output)")
            }
            #expect(try tools.estimateSize(project, as: .wav) == Int64(project.duration * 96_000))

            // Projects saved before the channel setting existed stay stereo.
            var legacy = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(Encoding())) as? [String: Any])
            legacy["mono"] = nil
            #expect(try JSONDecoder().decode(Encoding.self, from: JSONSerialization.data(withJSONObject: legacy)).mono == false)
        }
    }

    @Test func frameFollowsTheSourceByDefault() throws {
        func clip(_ width: Int, _ height: Int) -> Clip {
            Clip(media: Media(url: URL(fileURLWithPath: "/tmp/\(width)x\(height).mov"), duration: 1, videoStart: 0, fps: 25,
                              timestampTick: nil, indexedStartPTS: nil, width: width, height: height, videoStream: 0,
                              frameTimes: [0], audio: []))
        }
        // A PAL source keeps its own size: nothing gets upscaled unless asked for.
        var project = Project()
        project.clips = [clip(720, 576)]
        #expect(project.frameSize() == (720, 576))
        #expect(project.renderSize() == (720, 576))
        project.clips[0].crop.left = 100
        #expect(project.frameSize() == (720, 576))
        project.clips[0].rotation = .clockwise
        #expect(project.frameSize() == (576, 720))
        project.clips[0].rotation = .none
        project.canvas = .landscape
        #expect(project.frameSize() == (1024, 576))
        #expect(project.frameSize(.hd) == (1280, 720))
        project.canvas = .portrait
        #expect(project.frameSize(.fullHD) == (1080, 1920))

        let none: [URL: MediaDetails] = [:]
        project.canvas = .source
        project.resolution = .fullHD
        #expect(project.recommended(.transparent, sources: none, encoders: nil).resolution == .source)
        #expect(project.recommended(.compact, sources: none, encoders: nil).resolution == .source)
        // A sharper clip later in the edit needs a standard frame that holds it; compact stops at 1080p.
        project.clips.append(clip(3840, 2160))
        #expect(project.recommended(.transparent, sources: none, encoders: nil).resolution == .ultraHD)
        #expect(project.recommended(.compact, sources: none, encoders: nil).resolution == .fullHD)
        project.clips = [clip(720, 576), clip(2560, 1440)]
        #expect(project.recommended(.transparent, sources: none, encoders: nil).resolution == .fullHD)
        project.clips = [clip(3840, 2160)]
        #expect(project.recommended(.compact, sources: none, encoders: nil).resolution == .fullHD)

        // Projects saved before "as the source" existed keep their canvas and resolution.
        var old = Project()
        old.canvas = .landscape
        old.resolution = .fullHD
        let decoded = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(old))
        #expect(decoded.canvas == .landscape && decoded.resolution == .fullHD)
    }

    @Test func cropFrameDragsKeepBoundsRatioAndEvenPixels() throws {
        let media = Media(url: URL(fileURLWithPath: "/tmp/x.mov"), duration: 1, videoStart: 0, fps: 30, timestampTick: nil,
                          indexedStartPTS: nil, width: 1920, height: 1080, videoStream: 0, frameTimes: [0], audio: [])
        let clip = Clip(media: media)
        let frame = CropFrame(clip: clip)
        #expect(frame.rect == CGRect(x: 0, y: 0, width: 1920, height: 1080))

        // Free drag of the left edge, past the right edge, stops at the minimum width.
        let squeezed = CropHandle.left.apply(to: frame.rect, delta: CGSize(width: 5000, height: 0), ratio: nil, frame: frame)
        #expect(squeezed.width == CropFrame.minimum && squeezed.maxX == 1920)
        // Moving keeps the size and stays inside the picture.
        let small = CGRect(x: 100, y: 100, width: 400, height: 300)
        let moved = CropHandle.move.apply(to: small, delta: CGSize(width: 5000, height: -5000), ratio: nil, frame: frame)
        #expect(moved == CGRect(x: 1520, y: 0, width: 400, height: 300))
        // A locked corner keeps the ratio and pivots on the opposite corner.
        let corner = CropHandle.topLeft.apply(to: frame.rect, delta: CGSize(width: 600, height: 10), ratio: 1, frame: frame)
        #expect(abs(corner.width - corner.height) < 0.001 && corner.maxX == 1920 && corner.maxY == 1080)
        // A locked edge grows the other dimension around the centre and never leaves the frame.
        let edge = CropHandle.right.apply(to: CGRect(x: 0, y: 0, width: 960, height: 540), delta: CGSize(width: 2000, height: 0),
                                          ratio: 16.0 / 9, frame: frame)
        #expect(edge == CGRect(x: 0, y: 0, width: 1920, height: 1080))

        var square = frame
        square.rect = frame.largest(1)
        #expect(square.rect == CGRect(x: 420, y: 0, width: 1080, height: 1080))
        #expect(square.crop.left == 420 && square.crop.right == 420 && square.crop.top == 0)
        var odd = frame
        odd.rect = CGRect(x: 101, y: 3, width: 1001, height: 501)
        #expect([odd.crop.left, odd.crop.right, odd.crop.top, odd.crop.bottom].allSatisfy { $0 % 2 == 0 })
        #expect(CropHandle.at(CGPoint(x: 2, y: 2), in: CGRect(x: 0, y: 0, width: 100, height: 100)) == .topLeft)
        #expect(CropHandle.at(CGPoint(x: 50, y: 98), in: CGRect(x: 0, y: 0, width: 100, height: 100)) == .bottom)
        #expect(CropHandle.at(CGPoint(x: 50, y: 50), in: CGRect(x: 0, y: 0, width: 100, height: 100)) == .move)
        #expect(CropHandle.at(CGPoint(x: 300, y: 50), in: CGRect(x: 0, y: 0, width: 100, height: 100)) == nil)
    }

    @Test func exportAdviceAndSizeEstimate() throws {
        try tools.inTemporaryDirectory { dir in
            let source = dir.appending(path: "clip.mp4")
            try tools.run("ffmpeg", ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=25:duration=12",
                "-f", "lavfi", "-i", "sine=duration=12", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "96k",
                source.path], in: dir)
            var project = Project()
            project.clips = [Clip(media: try tools.probe(source))]
            #expect(project.matchingPreset == nil)
            for preset in Preset.allCases {
                var copy = project
                copy.apply(preset)
                #expect(copy.matchingPreset == preset, "\(preset)")
            }
            #expect(QualityLevel.exact(Encoding().quality, codec: .h264) == .high)
            #expect(QualityLevel.nearest(25, codec: .h264) == .medium)
            #expect(QualityLevel.allCases.allSatisfy { QualityLevel.range(for: .hevc).contains($0.crf(for: .hevc)) })

            // 360p sources never need more than a 720p frame, and 96k audio needs no more than 96k.
            let details = [source: try tools.details(source)]
            project.fps = 60
            let transparent = project.recommended(.transparent, sources: details, encoders: nil)
            #expect(transparent.resolution == .source && transparent.encoding.codec == .hevc && transparent.fps == 0)
            #expect(transparent.encoding.quality == QualityLevel.transparent.crf(for: .hevc))
            #expect(transparent.encoding.audioKbps == 96)
            let fallback = project.recommended(.compact, sources: details, encoders: ["libx264"])
            #expect(fallback.encoding.codec == .h264 && fallback.encoding.quality == QualityLevel.good.crf(for: .h264))

            let piece = project.excerpt(from: 4, length: 2)
            #expect(abs(piece.duration - 2) < 0.05)
            #expect(piece.clips[0].inFrame == 100)

            project.fps = 0
            let estimate = try tools.estimateSize(project, as: .mp4)
            let output = dir.appending(path: "full.mp4")
            try tools.render(project, to: output)
            let actual = try #require(try FileManager.default.attributesOfItem(atPath: output.path)[.size] as? NSNumber).doubleValue
            #expect(abs(Double(estimate) / actual - 1) < 0.35, "estimate \(estimate), actual \(actual)")
            #expect(try tools.estimateSize(project, as: .wav) == Int64(project.duration * 192_000))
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
