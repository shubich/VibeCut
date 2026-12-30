import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let size = 1024.0
let space = CGColorSpace(name: CGColorSpace.sRGB)!

func color(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: alpha)
}

func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }

func roundedPolygon(_ vertices: [CGPoint], radius: CGFloat) -> CGPath {
    let path = CGMutablePath()
    func toward(_ origin: CGPoint, _ other: CGPoint) -> CGPoint {
        let dx = other.x - origin.x
        let dy = other.y - origin.y
        let fraction = min(0.5, radius / hypot(dx, dy))
        return point(origin.x + dx * fraction, origin.y + dy * fraction)
    }
    for (i, vertex) in vertices.enumerated() {
        let start = toward(vertex, vertices[(i + vertices.count - 1) % vertices.count])
        let end = toward(vertex, vertices[(i + 1) % vertices.count])
        if i == 0 { path.move(to: start) } else { path.addLine(to: start) }
        path.addQuadCurve(to: end, control: vertex)
    }
    path.closeSubpath()
    return path
}

func drawIcon(side: Int) -> CGImage {
    let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let scale = CGFloat(side) / size
    ctx.translateBy(x: 0, y: CGFloat(side))
    ctx.scaleBy(x: scale, y: -scale)

    func fill(_ path: CGPath, with color: CGColor) {
        ctx.setFillColor(color)
        ctx.addPath(path)
        ctx.fillPath()
    }
    func gradient(_ path: CGPath, _ colors: [CGColor], from start: CGPoint, to end: CGPoint) {
        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()
        let gradient = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil)!
        ctx.drawLinearGradient(gradient, start: start, end: end, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        ctx.restoreGState()
    }

    let bounds = CGRect(x: 98, y: 92, width: 828, height: 828)
    let tile = CGPath(roundedRect: bounds, cornerWidth: 182, cornerHeight: 182, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -18 * scale), blur: 34 * scale, color: color(0x080719, alpha: 0.42))
    fill(tile, with: color(0x141831))
    ctx.restoreGState()
    gradient(tile, [color(0x343963), color(0x171a38), color(0x0d1024)], from: point(172, 100), to: point(820, 905))

    ctx.saveGState()
    ctx.addPath(tile)
    ctx.clip()
    let glow = CGGradient(colorsSpace: space, colors: [
        color(0x7750ff, alpha: 0.34), color(0x7750ff, alpha: 0.12), color(0x7750ff, alpha: 0)
    ] as CFArray, locations: [0, 0.55, 1])!
    ctx.drawRadialGradient(glow, startCenter: point(744, 742), startRadius: 0,
                           endCenter: point(744, 742), endRadius: 540, options: [])
    ctx.restoreGState()

    let rim = CGPath(roundedRect: bounds.insetBy(dx: 3, dy: 3), cornerWidth: 179, cornerHeight: 179, transform: nil)
    ctx.setStrokeColor(color(0xbfc6ff, alpha: 0.26))
    ctx.setLineWidth(6)
    ctx.addPath(rim)
    ctx.strokePath()

    // The two pieces read as one play symbol, with a diagonal editing cut between them.
    let lead = roundedPolygon([point(325, 270), point(534, 383), point(428, 674), point(325, 732)], radius: 32)
    let tip = roundedPolygon([point(566, 400), point(765, 507), point(473, 649)], radius: 25)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -12 * scale), blur: 32 * scale, color: color(0x080920, alpha: 0.58))
    fill(lead, with: color(0x46dcf5))
    fill(tip, with: color(0x9364ff))
    ctx.restoreGState()
    gradient(lead, [color(0xb0fff3), color(0x3ce4f7), color(0x4186f7)], from: point(315, 280), to: point(495, 690))
    gradient(tip, [color(0xeff0ff), color(0xb39aff), color(0x7752ff)], from: point(660, 418), to: point(594, 632))

    return ctx.makeImage()!
}

guard CommandLine.arguments.count == 2 else {
    fputs("Usage: swift scripts/draw-app-icon.swift OUTPUT.iconset\n", stderr)
    exit(2)
}
let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let suffix = scale == 1 ? "" : "@2x"
        let url = directory.appendingPathComponent("icon_\(base)x\(base)\(suffix).png")
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
        CGImageDestinationAddImage(destination, drawIcon(side: base * scale), nil)
        guard CGImageDestinationFinalize(destination) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
    }
}
