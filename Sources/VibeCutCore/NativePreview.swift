import AVFoundation

@MainActor
public enum NativePreview {
    public static func sourceFrame(_ media: Media, frame: Int) async throws -> CGImage? {
        guard let pts = media.indexedPTS(at: frame), let start = media.indexedStartPTS,
              let tick = media.timestampTick, let timescale = Int32(exactly: (1 / tick).rounded()),
              timescale > 0, abs(Double(timescale) * tick - 1) < 0.000_000_001,
              media.videoStream == 0 else { return nil }
        let asset = AVURLAsset(url: media.url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard tracks.count == 1, let track = tracks.first,
              try await track.load(.timeRange).start == CMTime(value: start, timescale: timescale) else { return nil }
        try Task.checkCancellation()

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        let edge = MediaTools.sourcePreviewLongEdge
        generator.maximumSize = CGSize(width: edge, height: edge)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let time = CMTime(value: pts, timescale: timescale)
        let image: CGImage? = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CGImage?, Error>) in
                generator.generateCGImageAsynchronously(for: time) { image, actualTime, error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume(returning: actualTime == time ? image : nil) }
                }
                if Task.isCancelled { generator.cancelAllCGImageGeneration() }
            }
        } onCancel: {
            generator.cancelAllCGImageGeneration()
        }
        try Task.checkCancellation()
        return image
    }

    public static func make(_ project: Project) async throws -> AVPlayerItem? {
        guard project.logo == nil, !project.clips.isEmpty, project.clips.allSatisfy({
            $0.stabilization == .none && $0.videoFadeIn == 0 && $0.videoFadeOut == 0
                && $0.audio.allSatisfy { $0.muted || $0.volume <= 1 }
        }), project.layers.allSatisfy({ $0.mix.muted || $0.mix.volume <= 1 }) else { return nil }

        let composition = AVMutableComposition()
        guard let picture = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw MediaError.invalid("Не удалось создать дорожку предпросмотра.") }
        let videoComposition = AVMutableVideoComposition()
        let canvas = project.renderSize(maxLongEdge: 1920)
        let size = CGSize(width: canvas.width, height: canvas.height)
        videoComposition.renderSize = size
        videoComposition.frameDuration = time(1 / project.outputFPS)
        var instructions: [AVVideoCompositionInstructionProtocol] = []
        var audioParameters: [AVAudioMixInputParameters] = []
        var position = CMTime.zero
        var assets: [URL: AVURLAsset] = [:]

        for clip in project.clips {
            try Task.checkCancellation()
            let asset = assets[clip.media.url] ?? AVURLAsset(url: clip.media.url)
            assets[clip.media.url] = asset
            guard try await asset.load(.isComposable), try await asset.load(.isPlayable) else { return nil }
            let tracks = try await asset.loadTracks(withMediaType: .video)
            guard tracks.indices.contains(clip.media.videoStream) else { return nil }
            let video = tracks[clip.media.videoStream]
            let available = try await video.load(.timeRange)
            let wanted = CMTimeRange(start: available.start + time(clip.media.time(at: clip.inFrame)),
                                     duration: time(clip.sourceDuration))
            let source = wanted.intersection(available)
            guard source.isValid, source.duration.isNumeric, source.duration > .zero else { return nil }
            let length = time(project.timelineDuration(of: clip))
            try picture.insertTimeRange(source, of: video, at: position)
            picture.scaleTimeRange(CMTimeRange(start: position, duration: source.duration), toDuration: length)
            let (sizeIn, preferred) = try await video.load(.naturalSize, .preferredTransform)
            let angle: CGFloat
            switch clip.rotation {
            case .none: angle = 0
            case .clockwise: angle = .pi / 2
            case .half: angle = .pi
            case .counterclockwise: angle = -.pi / 2
            }
            let rotated = preferred.concatenating(CGAffineTransform(rotationAngle: angle))
            // Crop values are pixels of the upright frame; the layer crops in the track's own space.
            let full = CGRect(origin: .zero, size: sizeIn)
            let upright = full.applying(preferred)
            let crop = clip.crop
            let kept = CGRect(x: upright.minX + CGFloat(crop.left), y: upright.minY + CGFloat(crop.top),
                              width: upright.width - CGFloat(crop.left + crop.right),
                              height: upright.height - CGFloat(crop.top + crop.bottom))
            let visible = crop == Crop() ? full : kept.applying(preferred.inverted()).standardized
            let bounds = visible.applying(rotated)
            guard bounds.width > 0, bounds.height > 0 else { return nil }
            let factor = min(size.width / bounds.width, size.height / bounds.height)
            let transform = rotated
                .concatenating(CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY))
                .concatenating(CGAffineTransform(scaleX: factor, y: factor))
                .concatenating(CGAffineTransform(translationX: (size.width - bounds.width * factor) / 2,
                                                 y: (size.height - bounds.height * factor) / 2))
            let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: picture)
            layer.setTransform(transform, at: position)
            if visible != full { layer.setCropRectangle(visible, at: position) }
            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = CMTimeRange(start: position, duration: length)
            instruction.layerInstructions = [layer]
            instructions.append(instruction)

            let audioTracks = try await asset.loadTracks(withMediaType: .audio)
            guard audioTracks.count == clip.audio.count else { return nil }
            for (index, mix) in clip.audio.enumerated() where !mix.muted && mix.volume > 0 {
                if let parameters = try await addAudio(to: composition, from: audioTracks[index], source: source,
                    at: position, outputDuration: length, volume: mix.volume, fadeIn: clip.audioFadeIn, fadeOut: clip.audioFadeOut) {
                    audioParameters.append(parameters)
                }
            }
            position = position + length
        }

        for layer in project.layers where !layer.mix.muted && layer.mix.volume > 0 && layer.offset < position.seconds {
            try Task.checkCancellation()
            let asset = assets[layer.media.url] ?? AVURLAsset(url: layer.media.url)
            assets[layer.media.url] = asset
            guard try await asset.load(.isComposable), try await asset.load(.isPlayable) else { return nil }
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            guard tracks.indices.contains(layer.stream) else { return nil }
            let track = tracks[layer.stream]
            let range = try await track.load(.timeRange)
            let offset = time(layer.offset)
            let start = range.start + time(layer.trimStart)
            let length = CMTimeMinimum(CMTimeMinimum(time(layer.length), range.end - start), position - offset)
            guard length > .zero else { continue }
            if let parameters = try await addAudio(to: composition, from: track,
                source: CMTimeRange(start: start, duration: length), at: offset, outputDuration: length,
                volume: layer.mix.volume, fadeIn: layer.fadeIn, fadeOut: layer.fadeOut) {
                audioParameters.append(parameters)
            }
        }

        videoComposition.instructions = instructions
        let audioMix = AVMutableAudioMix()
        audioMix.inputParameters = audioParameters
        let item = AVPlayerItem(asset: composition)
        item.videoComposition = videoComposition
        item.audioMix = audioMix
        item.audioTimePitchAlgorithm = .spectral
        return item
    }

    private static func addAudio(to composition: AVMutableComposition, from track: AVAssetTrack, source: CMTimeRange,
                                 at position: CMTime, outputDuration: CMTime, volume: Double,
                                 fadeIn: Double, fadeOut: Double) async throws -> AVAudioMixInputParameters? {
        let sound = source.intersection(try await track.load(.timeRange))
        guard sound.isValid, sound.duration.isNumeric, sound.duration > .zero else { return nil }
        guard let target = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw MediaError.invalid("Не удалось создать аудиодорожку предпросмотра.") }
        let ratio = outputDuration.seconds / source.duration.seconds
        let origin = position + time((sound.start - source.start).seconds * ratio)
        try target.insertTimeRange(sound, of: track, at: origin)
        let duration = time(sound.duration.seconds * ratio)
        target.scaleTimeRange(CMTimeRange(start: origin, duration: sound.duration), toDuration: duration)
        let parameters = AVMutableAudioMixInputParameters(track: target)
        let level = Float(volume)
        parameters.setVolume(fadeIn > 0 ? 0 : level, at: position)
        let fadeStart = time(min(fadeIn, outputDuration.seconds))
        let fadeEnd = time(min(fadeOut, max(0, (outputDuration - fadeStart).seconds)))
        if fadeStart > .zero {
            parameters.setVolumeRamp(fromStartVolume: 0, toEndVolume: level,
                                     timeRange: CMTimeRange(start: position, duration: fadeStart))
        }
        if fadeEnd > .zero {
            parameters.setVolumeRamp(fromStartVolume: level, toEndVolume: 0,
                                     timeRange: CMTimeRange(start: position + outputDuration - fadeEnd, duration: fadeEnd))
        }
        return parameters
    }

    private static func time(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 600_000) }
}
