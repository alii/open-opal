import AppKit
import CoreText
import CoreVideo

/// The picture the virtual camera shows while the real one is not ready: what
/// the app is doing right now, drawn fresh for every frame.
///
/// The extension has a card of its own for when the app is not running. It is
/// a camera with a line through it, which reads as "broken" during the few
/// seconds a healthy camera takes to start.
///
/// Mirroring the card makes the text readable in mirrored self-views.
@MainActor
final class BootCard {

    struct Content {
        var heading: String
        var isProblem = false
        /// Oldest first. The last one is drawn as the current step.
        var lines: [String] = []
        /// Seconds this card has been up, which also turns the spinner.
        var elapsed: Double = 0
    }

    private let width = VirtualCameraFrameConverter.width
    private let height = VirtualCameraFrameConverter.height
    private var pool: CVPixelBufferPool?
    private lazy var background = makeBackground()

    private let headingFont = NSFont.monospacedSystemFont(ofSize: 40, weight: .semibold) as CTFont
    private let lineFont = NSFont.monospacedSystemFont(ofSize: 28, weight: .regular) as CTFont
    private let accent = CGColor(red: 1.0, green: 0.70, blue: 0.14, alpha: 1)
    private let warning = CGColor(red: 1.0, green: 0.42, blue: 0.33, alpha: 1)

    private static let maxLines = 6
    private static let maxCharacters = 76
    private static let lineFadeDuration = 0.24

    private struct LineArrival {
        let index: Int
        let text: String
        let elapsed: Double
    }

    private var arrivals = [LineArrival?](repeating: nil, count: maxLines)
    private var previousLineCount = 0

    func resetLineFades() {
        for index in arrivals.indices { arrivals[index] = nil }
        previousLineCount = 0
    }

    func render(_ content: Content, mirrored: Bool) -> CVPixelBuffer? {
        guard let buffer = makeBuffer() else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let ctx = Self.context(data: CVPixelBufferGetBaseAddress(buffer),
                                     width: width, height: height,
                                     bytesPerRow: CVPixelBufferGetBytesPerRow(buffer)) else { return nil }

        if mirrored {
            ctx.translateBy(x: CGFloat(width), y: 0)
            ctx.scaleBy(x: -1, y: 1)
        }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        if let background {
            ctx.setBlendMode(.copy)
            ctx.draw(background, in: bounds)
            ctx.setBlendMode(.normal)
        }

        let left: CGFloat = 300
        let headingY: CGFloat = 690
        let color = content.isProblem ? warning : accent

        // A turning arc while things are moving, a still square when they are not.
        let mark = CGPoint(x: left + 20, y: headingY + 14)
        ctx.setStrokeColor(color)
        ctx.setFillColor(color)
        if content.isProblem {
            ctx.fill(CGRect(x: mark.x - 14, y: mark.y - 14, width: 28, height: 28))
        } else {
            let start = -content.elapsed * 2 * .pi
            ctx.setLineWidth(6)
            ctx.setLineCap(.round)
            ctx.addArc(center: mark, radius: 18, startAngle: start,
                       endAngle: start + 1.5 * .pi, clockwise: false)
            ctx.strokePath()
        }

        draw(content.heading.uppercased(), at: CGPoint(x: left + 62, y: headingY),
             font: headingFont, color: color, kern: 3, in: ctx)
        if !content.isProblem {
            draw(String(format: "%.1f s", content.elapsed), at: CGPoint(x: 1480, y: headingY),
                 font: lineFont, color: CGColor(gray: 1, alpha: 0.36), in: ctx)
        }

        if content.lines.count < previousLineCount { resetLineFades() }
        previousLineCount = content.lines.count

        // Keep each line's fade as it scrolls into a different row.
        let lines = content.lines.suffix(Self.maxLines)
        for index in lines.indices {
            let line = lines[index]
            let opacity = lineOpacity(at: index, text: line, elapsed: content.elapsed)
            guard opacity > 0 else { continue }
            ctx.setAlpha(opacity)
            let newest = index == lines.endIndex - 1
            let y = headingY - 90 - CGFloat(index - lines.startIndex) * 50
            draw(newest ? ">" : "·", at: CGPoint(x: left, y: y), font: lineFont,
                 color: newest ? color : CGColor(gray: 1, alpha: 0.36), in: ctx)
            let text = line.count > Self.maxCharacters
                ? String(line.prefix(Self.maxCharacters - 1)) + "…" : line
            draw(text, at: CGPoint(x: left + 40, y: y), font: lineFont,
                 color: CGColor(gray: 1, alpha: newest ? 0.94 : 0.36), in: ctx)
        }
        return buffer
    }

    private func lineOpacity(at index: Int, text: String, elapsed: Double) -> CGFloat {
        let slot = index % Self.maxLines
        guard let arrival = arrivals[slot], arrival.index == index, arrival.text == text else {
            arrivals[slot] = LineArrival(index: index, text: text, elapsed: elapsed)
            return 0
        }
        let remaining = 1 - min(1, (elapsed - arrival.elapsed) / Self.lineFadeDuration)
        return CGFloat(1 - remaining * remaining)
    }

    private func draw(_ text: String, at point: CGPoint, font: CTFont, color: CGColor,
                      kern: CGFloat = 0, in ctx: CGContext) {
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
            NSAttributedString.Key(kCTKernAttributeName as String): kern,
        ]
        let line = CTLineCreateWithAttributedString(
            NSAttributedString(string: text, attributes: attributes))
        ctx.textPosition = point
        CTLineDraw(line, ctx)
    }

    /// A fresh buffer per frame: the extension may still be reading the last one.
    private func makeBuffer() -> CVPixelBuffer? {
        if pool == nil {
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            ]
            CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
        }
        guard let pool else { return nil }
        var buffer: CVPixelBuffer?
        let limits = [kCVPixelBufferPoolAllocationThresholdKey as String: 6] as CFDictionary
        CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, limits, &buffer)
        return buffer
    }

    /// The extension card's plum-to-charcoal wash and glow, drawn once.
    private func makeBackground() -> CGImage? {
        guard let ctx = Self.context(data: nil, width: width, height: height, bytesPerRow: 0)
        else { return nil }
        let w = CGFloat(width), h = CGFloat(height)
        let wash = CGGradient(colorsSpace: nil,
                              colors: [CGColor(red: 0.16, green: 0.10, blue: 0.14, alpha: 1),
                                       CGColor(red: 0.07, green: 0.06, blue: 0.09, alpha: 1)] as CFArray,
                              locations: [0, 1])!
        ctx.drawLinearGradient(wash, start: CGPoint(x: w / 2, y: h),
                               end: CGPoint(x: w / 2, y: 0), options: [])
        let glow = CGGradient(colorsSpace: nil,
                              colors: [CGColor(red: 1.0, green: 0.72, blue: 0.58, alpha: 0.16),
                                       CGColor(red: 1.0, green: 0.72, blue: 0.58, alpha: 0.0)] as CFArray,
                              locations: [0, 1])!
        ctx.drawRadialGradient(glow, startCenter: CGPoint(x: w / 2, y: h / 2), startRadius: 0,
                               endCenter: CGPoint(x: w / 2, y: h / 2), endRadius: h * 0.7,
                               options: [])
        return ctx.makeImage()
    }

    private static func context(data: UnsafeMutableRawPointer?, width: Int, height: Int,
                                bytesPerRow: Int) -> CGContext? {
        CGContext(data: data, width: width, height: height, bitsPerComponent: 8,
                  bytesPerRow: bytesPerRow,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                      | CGBitmapInfo.byteOrder32Little.rawValue)
    }
}
