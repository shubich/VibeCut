import AppKit
import SwiftUI
import VibeCutCore

enum CropAspect: String, CaseIterable, Identifiable {
    case free, canvas, wide, tall, square, classic, source

    static let key = "crop.aspect"
    var id: String { rawValue }

    var title: String {
        switch self {
        case .free: "Свободно"
        case .canvas: "Как кадр проекта"
        case .wide: "16:9"
        case .tall: "9:16"
        case .square: "1:1"
        case .classic: "4:3"
        case .source: "Как исходник"
        }
    }

    /// Width over height of the crop in source pixels. Ratios describe the picture as exported,
    /// so they flip when the clip is turned on its side after cropping.
    func ratio(project: Project, clip: Clip) -> Double? {
        let sideways = clip.rotation == .clockwise || clip.rotation == .counterclockwise
        let target: Double
        switch self {
        case .free: return nil
        case .source: return Double(clip.media.width ?? 1) / Double(max(1, clip.media.height ?? 1))
        case .canvas:
            let size = project.canvas.size(project.resolution)
            target = Double(size.width) / Double(size.height)
        case .wide: target = 16 / 9
        case .tall: target = 9 / 16
        case .square: target = 1
        case .classic: target = 4 / 3
        }
        return sideways ? 1 / target : target
    }
}

extension CropHandle {
    var cursor: NSCursor {
        switch self {
        case .move: .openHand
        case .left, .right: .resizeLeftRight
        case .top, .bottom: .resizeUpDown
        case .topLeft, .topRight, .bottomLeft, .bottomRight: .crosshair
        }
    }
}

/// Drawn over the source still. Only the finished drag becomes an edit, so one drag is one undo step.
struct CropOverlay: View {
    @ObservedObject var editor: Editor
    @ObservedObject var draft: CropDraft
    let clip: Clip
    @AppStorage(CropAspect.key) private var aspect = CropAspect.free.rawValue
    @State private var drag: (handle: CropHandle, start: CGRect)?

    var body: some View {
        GeometryReader { geometry in
            let frame = CropFrame(clip: clip, crop: draft.crop)
            let scale = geometry.size.width / frame.width
            let shown = CGRect(x: frame.rect.minX * scale, y: frame.rect.minY * scale,
                               width: frame.rect.width * scale, height: frame.rect.height * scale)
            ZStack(alignment: .topLeading) {
                Canvas { context, size in
                    var shade = Path(CGRect(origin: .zero, size: size))
                    shade.addRect(shown)
                    context.fill(shade, with: .color(.black.opacity(0.6)), style: FillStyle(eoFill: true))
                    var thirds = Path()
                    for step in 1...2 {
                        let x = shown.minX + shown.width * CGFloat(step) / 3
                        let y = shown.minY + shown.height * CGFloat(step) / 3
                        thirds.move(to: CGPoint(x: x, y: shown.minY)); thirds.addLine(to: CGPoint(x: x, y: shown.maxY))
                        thirds.move(to: CGPoint(x: shown.minX, y: y)); thirds.addLine(to: CGPoint(x: shown.maxX, y: y))
                    }
                    context.stroke(thirds, with: .color(.white.opacity(0.3)), lineWidth: 0.5)
                    context.stroke(Path(shown), with: .color(.white), lineWidth: 1)
                    context.fill(handles(shown), with: .color(.white))
                }
                Text(Self.describe(frame.crop, of: clip))
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(.black.opacity(0.7), in: .capsule)
                    .position(x: shown.midX, y: max(12, shown.minY + 16))
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                if case let .active(point) = phase, let handle = CropHandle.at(point, in: shown) { handle.cursor.set() }
                else { NSCursor.arrow.set() }
            }
            .gesture(DragGesture(minimumDistance: 1)
                .onChanged { value in
                    if drag == nil {
                        guard let handle = CropHandle.at(value.startLocation, in: shown) else { return }
                        drag = (handle, frame.rect)
                    }
                    guard let drag else { return }
                    var next = frame
                    next.rect = drag.handle.apply(to: drag.start,
                        delta: CGSize(width: value.translation.width / scale, height: value.translation.height / scale),
                        ratio: CropAspect(rawValue: aspect)?.ratio(project: editor.project, clip: clip), frame: frame)
                    draft.crop = next.crop
                }
                .onEnded { _ in
                    drag = nil
                    if let crop = draft.crop { editor.setCrop(crop) }
                    draft.crop = nil
                })
        }
    }

    /// Corner brackets and edge bars, the way crop tools usually mark what can be dragged.
    private func handles(_ rect: CGRect) -> Path {
        var path = Path()
        let length: CGFloat = min(18, rect.width / 3, rect.height / 3), thickness: CGFloat = 3
        for (x, y, dx, dy) in [(rect.minX, rect.minY, 1.0, 1.0), (rect.maxX, rect.minY, -1.0, 1.0),
                               (rect.minX, rect.maxY, 1.0, -1.0), (rect.maxX, rect.maxY, -1.0, -1.0)] {
            path.addRect(CGRect(x: dx > 0 ? x : x - length, y: dy > 0 ? y : y - thickness, width: length, height: thickness))
            path.addRect(CGRect(x: dx > 0 ? x : x - thickness, y: dy > 0 ? y : y - length, width: thickness, height: length))
        }
        path.addRect(CGRect(x: rect.midX - length / 2, y: rect.minY, width: length, height: thickness))
        path.addRect(CGRect(x: rect.midX - length / 2, y: rect.maxY - thickness, width: length, height: thickness))
        path.addRect(CGRect(x: rect.minX, y: rect.midY - length / 2, width: thickness, height: length))
        path.addRect(CGRect(x: rect.maxX - thickness, y: rect.midY - length / 2, width: thickness, height: length))
        return path
    }

    static func describe(_ crop: Crop, of clip: Clip) -> String {
        let (w, h) = size(crop, of: clip)
        return "\(w) × \(h) · " + ratio(w, h)
    }

    /// Cropped size in source pixels, before rotation.
    static func size(_ crop: Crop, of clip: Clip) -> (Int, Int) {
        ((clip.media.width ?? 0) - crop.left - crop.right, (clip.media.height ?? 0) - crop.top - crop.bottom)
    }

    static func ratio(_ w: Int, _ h: Int) -> String {
        guard w > 0, h > 0 else { return "—" }
        for (a, b) in [(16, 9), (9, 16), (4, 3), (3, 4), (1, 1), (21, 9), (4, 5), (3, 2), (2, 3)]
        where abs(Double(w) / Double(h) - Double(a) / Double(b)) < 0.01 { return (w * b == h * a ? "" : "≈") + "\(a):\(b)" }
        let value = Double(w) / Double(h)
        return value >= 1 ? value.formatted(.number.precision(.fractionLength(2))) + ":1"
                          : "1:" + (1 / value).formatted(.number.precision(.fractionLength(2)))
    }
}

/// Aspect lock, the result in the project frame, and the way out of crop mode.
struct CropBar: View {
    @ObservedObject var editor: Editor
    @ObservedObject var draft: CropDraft
    let clip: Clip
    @AppStorage(CropAspect.key) private var aspect = CropAspect.free.rawValue

    var body: some View {
        let crop = draft.crop ?? clip.crop
        HStack(spacing: 10) {
            Image(systemName: "crop").foregroundStyle(.orange)
            Picker("Пропорции", selection: Binding(get: { aspect }, set: choose)) {
                ForEach(CropAspect.allCases) { Text($0.title).tag($0.rawValue) }
            }
            .labelsHidden()
            .frame(width: 160)
            .help("Фиксирует пропорции рамки. Выбор сразу ставит самую большую рамку этих пропорций.")
            VStack(alignment: .leading, spacing: 1) {
                Text(CropOverlay.describe(crop, of: clip)).font(.callout.weight(.semibold).monospacedDigit())
                fit(crop)
            }
            Spacer()
            Button("Сбросить") { editor.setCrop(Crop()) }
                .disabled(clip.crop == Crop())
            Button("Готово", action: editor.endCrop)
                .keyboardShortcut(.defaultAction)
        }
        .controlSize(.small)
        .frame(height: 34)
    }

    /// How the cropped picture lands in the project frame: margins and upscaling.
    private func fit(_ crop: Crop) -> some View {
        let project = editor.project
        let canvas = project.canvas.size(project.resolution)
        var (w, h) = CropOverlay.size(crop, of: clip)
        if clip.rotation == .clockwise || clip.rotation == .counterclockwise { swap(&w, &h) }
        let scale = min(Double(canvas.width) / Double(max(1, w)), Double(canvas.height) / Double(max(1, h)))
        let pictureRatio = Double(w) / Double(max(1, h)), frameRatio = Double(canvas.width) / Double(canvas.height)
        let placement = abs(pictureRatio / frameRatio - 1) < 0.01 ? "заполняет кадр"
            : pictureRatio > frameRatio ? "поля сверху и снизу" : "поля по бокам"
        let zoom = scale > 1.02 ? " · увеличение ×" + scale.formatted(.number.precision(.fractionLength(1))) : ""
        return Text("В кадре \(canvas.width) × \(canvas.height): \(placement)\(zoom)" + (scale > 2 ? " — возможна потеря чёткости" : ""))
            .font(.caption)
            .foregroundStyle(scale > 2 ? Color.orange : Color.secondary)
    }

    private func choose(_ value: String) {
        aspect = value
        guard let ratio = CropAspect(rawValue: value)?.ratio(project: editor.project, clip: clip) else { return }
        var frame = CropFrame(clip: clip)
        frame.rect = frame.largest(ratio)
        editor.setCrop(frame.crop)
    }
}
