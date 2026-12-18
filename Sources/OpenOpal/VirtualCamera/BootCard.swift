import AppKit
import CoreText
import CoreVideo

/// The picture the virtual camera shows while the real one is not ready: what
/// the app is doing right now, drawn fresh for every frame.
///
/// The extension has a card of its own for when the app is not running. It is
/// a camera with a line through it, which reads as "broken" during the few
/// seconds a healthy camera takes to start. A real problem gets that same
/// symbol here, centered on a glitching "no signal" screen.
///
/// Mirroring the card makes the text readable in mirrored self-views.
@MainActor
final class BootCard {

    struct Content {
        var heading: String
        /// Draws the "no signal" screen: the symbol and the heading, no lines.
        var isProblem = false
        /// Oldest first. The last one is drawn as the current step.
        var lines: [String] = []
        /// Seconds this card has been up, which also turns the spinner.
        var elapsed: Double = 0
    }

    private let width = VirtualCameraFrameConverter.width
    private let height = VirtualCameraFrameConverter.height
    private var pool: CVPixelBufferPool?
    private lazy var background = makeBackground(width: width, height: height)

    private let headingFont = NSFont.monospacedSystemFont(ofSize: 40, weight: .semibold) as CTFont
    private let lineFont = NSFont.monospacedSystemFont(ofSize: 28, weight: .regular) as CTFont
    private let accent = CGColor(red: 1.0, green: 0.70, blue: 0.14, alpha: 1)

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
        ctx.setBlendMode(.copy)
        if content.isProblem {
            // Blown up without smoothing: chunky pixels suit an old tube, and
            // painting a quarter of them leaves time for all the layers.
            guard let picture = noSignal(content) else { return nil }
            ctx.interpolationQuality = .none
            ctx.draw(picture, in: bounds)
            return buffer
        }
        if let background { ctx.draw(background, in: bounds) }
        ctx.setBlendMode(.normal)

        let left: CGFloat = 300
        let headingY: CGFloat = 690
        let color = accent

        let mark = CGPoint(x: left + 20, y: headingY + 14)
        let start = -content.elapsed * 2 * .pi
        ctx.setStrokeColor(color)
        ctx.setLineWidth(6)
        ctx.setLineCap(.round)
        ctx.addArc(center: mark, radius: 18, startAngle: start,
                   endAngle: start + 1.5 * .pi, clockwise: false)
        ctx.strokePath()

        draw(content.heading.uppercased(), at: CGPoint(x: left + 62, y: headingY),
             font: headingFont, color: color, kern: 3, in: ctx)
        draw(String(format: "%.1f s", content.elapsed), at: CGPoint(x: 1480, y: headingY),
             font: lineFont, color: CGColor(gray: 1, alpha: 0.36), in: ctx)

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

    /// `centered` treats `point.x` as the middle of the text, not its left edge.
    private func draw(_ text: String, at point: CGPoint, font: CTFont, color: CGColor,
                      kern: CGFloat = 0, centered: Bool = false, in ctx: CGContext) {
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
            NSAttributedString.Key(kCTKernAttributeName as String): kern,
        ]
        let line = CTLineCreateWithAttributedString(
            NSAttributedString(string: text, attributes: attributes))
        var point = point
        if centered {
            // The kerning after the last letter is not part of what you see.
            point.x -= (CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)) - kern) / 2
        }
        ctx.textPosition = point
        CTLineDraw(line, ctx)
    }

    // MARK: No signal

    private let signalFont = NSFont.monospacedSystemFont(ofSize: 96, weight: .bold) as CTFont
    private let phosphor = CGColor(red: 1.0, green: 0.94, blue: 0.88, alpha: 1)
    private let redFringe = CGColor(red: 1.0, green: 0.16, blue: 0.22, alpha: 0.85)
    private let cyanFringe = CGColor(red: 0.10, green: 0.92, blue: 1.0, alpha: 0.85)
    private lazy var snow = (0..<6).compactMap { Self.makeSnow(seed: $0) }
    private lazy var tube = makeTube()
    private lazy var tubeCanvas = Self.context(data: nil, width: width / 2, height: height / 2,
                                               bytesPerRow: 0)
    private lazy var tubeBackground = makeBackground(width: width / 2, height: height / 2)
    private let rollBar = CGGradient(colorsSpace: nil,
                                     colors: [CGColor(gray: 1, alpha: 0), CGColor(gray: 1, alpha: 0.09),
                                              CGColor(gray: 1, alpha: 0)] as CFArray,
                                     locations: [0, 0.5, 1])!

    /// A problem, as an old tube TV that has lost its picture: the camera-off
    /// symbol and a blinking "no signal" in the middle, under snow, scan lines
    /// and a rolling bar. Every few seconds the picture tears and the colors
    /// split for a moment.
    ///
    /// Everything that looks random comes from the frame number, so the same
    /// moment always draws the same picture. The picture is half size.
    private func noSignal(_ content: Content) -> CGImage? {
        guard let ctx = tubeCanvas, let tubeBackground else { return nil }
        let w = CGFloat(width), h = CGFloat(height)
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.scaleBy(x: 0.5, y: 0.5)
        ctx.setBlendMode(.copy)
        ctx.draw(tubeBackground, in: CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setBlendMode(.normal)
        let frame = UInt64(content.elapsed * 15)
        func roll(_ salt: UInt64) -> CGFloat { Self.random(frame, salt) }

        let fritzing = content.elapsed.truncatingRemainder(dividingBy: 4.3) < 0.45
        let headingOn = content.elapsed.truncatingRemainder(dividingBy: 1.2) < 0.8
        let fringe = fritzing ? 6 + 14 * roll(1) : 2 + 2 * roll(1)
        let heading = content.heading.uppercased()

        // Red and cyan ghosts either side of the white picture, like a tube
        // whose three colors have drifted apart.
        let signal = { (shift: CGFloat) in
            let passes: [(CGFloat, CGColor, CGBlendMode)] =
                [(-fringe, self.redFringe, .screen), (fringe, self.cyanFringe, .screen),
                 (0, self.phosphor, .normal)]
            for (offset, color, blend) in passes {
                let x = w / 2 + shift + offset
                ctx.setBlendMode(blend)
                ctx.saveGState()
                ctx.translateBy(x: x, y: 610)
                ctx.scaleBy(x: 1.5, y: 1.5)
                ctx.clip(to: CGRect(x: -100, y: -90, width: 200, height: 180))
                ctx.setStrokeColor(color)
                CameraOffSymbol.stroke(in: ctx)
                ctx.restoreGState()
                self.draw(heading, at: CGPoint(x: x, y: 370), font: self.signalFont,
                          color: headingOn ? color : color.copy(alpha: color.alpha * 0.12)!,
                          kern: 14, centered: true, in: ctx)
            }
            ctx.setBlendMode(.normal)
        }

        ctx.saveGState()
        ctx.setAlpha((fritzing ? 0.55 : 0.84) + 0.16 * roll(2))
        if fritzing || roll(3) < 0.08 {
            // A strip of the picture slides sideways.
            let strip = CGRect(x: 0, y: 300 + 450 * roll(5), width: w, height: 30 + 150 * roll(4))
            let shift = (roll(6) - 0.5) * (fritzing ? 260 : 90)
            ctx.saveGState()
            ctx.clip(to: [CGRect(x: 0, y: 0, width: w, height: strip.minY),
                          CGRect(x: 0, y: strip.maxY, width: w, height: h - strip.maxY)])
            signal(0)
            ctx.restoreGState()
            ctx.clip(to: strip)
            signal(shift)
        } else {
            signal(0)
        }
        ctx.restoreGState()

        ctx.saveGState()
        ctx.setBlendMode(.screen)
        if !snow.isEmpty {
            ctx.setAlpha(fritzing ? 0.36 : 0.12)
            ctx.interpolationQuality = .none
            ctx.draw(snow[Int(roll(7) * CGFloat(snow.count)) % snow.count],
                     in: CGRect(x: 0, y: 0, width: w, height: h))
            ctx.setAlpha(1)
        }
        let barHeight: CGFloat = 220
        let barTop = h + barHeight
            - CGFloat((content.elapsed * 260).truncatingRemainder(dividingBy: Double(h + 2 * barHeight)))
        ctx.clip(to: CGRect(x: 0, y: barTop - barHeight, width: w, height: barHeight))
        ctx.drawLinearGradient(rollBar, start: CGPoint(x: 0, y: barTop - barHeight),
                               end: CGPoint(x: 0, y: barTop), options: [])
        ctx.restoreGState()

        if let tube { ctx.draw(tube, in: CGRect(x: 0, y: 0, width: w, height: h)) }
        return ctx.makeImage()
    }

    /// A number from 0 up to 1 that is fixed for a given frame and salt.
    private static func random(_ frame: UInt64, _ salt: UInt64) -> CGFloat {
        var z = frame &* 0x9E37_79B9_7F4A_7C15 &+ salt &* 0xD1B5_4A32_D192_ED03
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        z ^= z >> 31
        return CGFloat(z >> 11) / CGFloat(UInt64(1) << 53)
    }

    /// One frame of television snow, small so that it scales up chunky.
    private static func makeSnow(seed: UInt64) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: 320, height: 180, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let data = ctx.data else { return nil }
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        for index in 0..<(ctx.bytesPerRow * ctx.height) {
            // Squared, so most of it is dark with a few bright specks.
            let value = random(UInt64(index), seed)
            bytes[index] = UInt8(value * value * 255)
        }
        return ctx.makeImage()
    }

    /// Scan lines and dark corners, drawn once and laid over every frame.
    private func makeTube() -> CGImage? {
        guard let ctx = Self.context(data: nil, width: width / 2, height: height / 2, bytesPerRow: 0)
        else { return nil }
        let w = CGFloat(width), h = CGFloat(height)
        ctx.scaleBy(x: 0.5, y: 0.5)
        ctx.setFillColor(CGColor(gray: 0, alpha: 0.30))
        ctx.fill(stride(from: 0, to: h, by: 4).map { CGRect(x: 0, y: $0, width: w, height: 2) })
        let corners = CGGradient(colorsSpace: nil,
                                 colors: [CGColor(gray: 0, alpha: 0), CGColor(gray: 0, alpha: 0.62)] as CFArray,
                                 locations: [0, 1])!
        let center = CGPoint(x: w / 2, y: h / 2)
        ctx.drawRadialGradient(corners, startCenter: center, startRadius: h * 0.45,
                               endCenter: center, endRadius: hypot(w, h) / 2,
                               options: [])
        return ctx.makeImage()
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
    private func makeBackground(width: Int, height: Int) -> CGImage? {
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
