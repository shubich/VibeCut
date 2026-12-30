import CoreGraphics

/// Crop rectangle in source pixels, with the helpers the overlay and the bar share.
public struct CropFrame: Equatable, Sendable {
    public let width: Double
    public let height: Double
    public var rect: CGRect

    public static let minimum = 16.0

    public init(clip: Clip, crop: Crop? = nil) {
        width = Double(clip.media.width ?? 2)
        height = Double(clip.media.height ?? 2)
        let crop = crop ?? clip.crop
        rect = CGRect(x: crop.left, y: crop.top, width: Int(width) - crop.left - crop.right,
                      height: Int(height) - crop.top - crop.bottom)
    }

    /// Even values keep 4:2:0 chroma aligned and match what encoders expect.
    public var crop: Crop {
        func even(_ value: Double) -> Int { Int((value / 2).rounded()) * 2 }
        var crop = Crop()
        crop.left = min(max(0, even(rect.minX)), Int(width) - 2)
        crop.top = min(max(0, even(rect.minY)), Int(height) - 2)
        crop.right = min(max(0, even(width - rect.maxX)), Int(width) - crop.left - 2)
        crop.bottom = min(max(0, even(height - rect.maxY)), Int(height) - crop.top - 2)
        return crop
    }

    /// The largest rectangle of `ratio` that fits the frame, centred where the current one is.
    public func largest(_ ratio: Double) -> CGRect {
        var w = width
        var h = w / ratio
        if h > height { h = height; w = h * ratio }
        let x = min(max(0, rect.midX - w / 2), width - w)
        let y = min(max(0, rect.midY - h / 2), height - h)
        return CGRect(x: x, y: y, width: w, height: h)
    }
}

public enum CropHandle: Sendable {
    case move, left, right, top, bottom, topLeft, topRight, bottomLeft, bottomRight

    /// Which part of `rect` (in view points) sits under `point`.
    public static func at(_ point: CGPoint, in rect: CGRect) -> CropHandle? {
        let reach: CGFloat = 12
        let nearLeft = abs(point.x - rect.minX) < reach, nearRight = abs(point.x - rect.maxX) < reach
        let nearTop = abs(point.y - rect.minY) < reach, nearBottom = abs(point.y - rect.maxY) < reach
        let insideX = point.x > rect.minX - reach && point.x < rect.maxX + reach
        let insideY = point.y > rect.minY - reach && point.y < rect.maxY + reach
        switch (nearLeft, nearRight, nearTop, nearBottom) {
        case (true, _, true, _): return .topLeft
        case (_, true, true, _): return .topRight
        case (true, _, _, true): return .bottomLeft
        case (_, true, _, true): return .bottomRight
        case (true, _, _, _) where insideY: return .left
        case (_, true, _, _) where insideY: return .right
        case (_, _, true, _) where insideX: return .top
        case (_, _, _, true) where insideX: return .bottom
        default: return rect.contains(point) ? .move : nil
        }
    }

    /// `start` moved by `delta`, both in source pixels, kept inside the frame and at `ratio` if set.
    public func apply(to start: CGRect, delta: CGSize, ratio: Double?, frame: CropFrame) -> CGRect {
        let (w, h) = (frame.width, frame.height)
        if self == .move {
            let x = min(max(0, start.minX + delta.width), w - start.width)
            let y = min(max(0, start.minY + delta.height), h - start.height)
            return CGRect(x: x, y: y, width: start.width, height: start.height)
        }
        let minimum = CropFrame.minimum
        var (left, right, top, bottom) = (start.minX, start.maxX, start.minY, start.maxY)
        if [.left, .topLeft, .bottomLeft].contains(self) { left = min(max(0, left + delta.width), right - minimum) }
        if [.right, .topRight, .bottomRight].contains(self) { right = max(min(w, right + delta.width), left + minimum) }
        if [.top, .topLeft, .topRight].contains(self) { top = min(max(0, top + delta.height), bottom - minimum) }
        if [.bottom, .bottomLeft, .bottomRight].contains(self) { bottom = max(min(h, bottom + delta.height), top + minimum) }
        guard let ratio else { return CGRect(x: left, y: top, width: right - left, height: bottom - top) }

        // Keep the ratio: edges grow the other side around the centre, corners pivot on the opposite corner.
        var width = right - left, height = bottom - top
        switch self {
        case .left, .right: height = width / ratio
        case .top, .bottom: width = height * ratio
        default: if width / height > ratio { width = height * ratio } else { height = width / ratio }
        }
        if width > w { width = w; height = width / ratio }
        if height > h { height = h; width = height * ratio }
        var x: Double, y: Double
        switch self {
        case .left, .right: x = self == .left ? right - width : left; y = start.midY - height / 2
        case .top, .bottom: y = self == .top ? bottom - height : top; x = start.midX - width / 2
        case .topLeft: x = right - width; y = bottom - height
        case .topRight: x = left; y = bottom - height
        case .bottomLeft: x = right - width; y = top
        default: x = left; y = top
        }
        x = min(max(0, x), w - width)
        y = min(max(0, y), h - height)
        return CGRect(x: x, y: y, width: width, height: height)
    }
}
