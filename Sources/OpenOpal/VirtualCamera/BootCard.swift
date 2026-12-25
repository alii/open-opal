import AppKit
import CoreText
import CoreVideo

/// The picture the virtual camera shows while the real one is not ready: what
/// the app is doing right now, drawn fresh for every frame as an old tube TV
/// would show it.
///
/// The extension has a card of its own for when the app is not running. It is
/// a camera with a line through it, which reads as "broken" during the few
/// seconds a healthy camera takes to start. A real problem gets that same
/// symbol here, on a glitching "no signal" screen.
///
/// Everything sits in the middle, because many apps crop the camera to a
/// square or a circle. Mirroring the card makes the text readable in mirrored
/// self-views.
@MainActor
final class BootCard {

    struct Content {
        /// Draws the "no signal" screen instead of the boot steps.
        var isProblem = false
        /// Oldest first. The last one is drawn as the current step.
        var lines: [String] = []
        /// Seconds this card has been up, which also turns the spinner.
        var elapsed: Double = 0
    }

    private let width = VirtualCameraFrameConverter.width
    private let height = VirtualCameraFrameConverter.height
    private var pool: CVPixelBufferPool?

    private let signalFont = NSFont.monospacedSystemFont(ofSize: 96, weight: .bold) as CTFont
    private let lineFont = NSFont.monospacedSystemFont(ofSize: 30, weight: .regular) as CTFont
    private let accent = CGColor(red: 1.0, green: 0.70, blue: 0.14, alpha: 1)
    private let phosphor = CGColor(red: 1.0, green: 0.94, blue: 0.88, alpha: 1)
    private let redFringe = CGColor(red: 1.0, green: 0.16, blue: 0.22, alpha: 0.85)
    private let cyanFringe = CGColor(red: 0.10, green: 0.92, blue: 1.0, alpha: 0.85)

    // The tube is painted at half size and blown up without smoothing: chunky
    // pixels suit it, and a quarter of them leaves time for all the layers.
    private lazy var canvas = Self.context(data: nil, width: width / 2, height: height / 2,
                                           bytesPerRow: 0)
    private lazy var background = makeBackground()
    private lazy var snow = (0..<6).compactMap { Self.makeSnow(seed: $0) }
    private lazy var glass = makeGlass()
    private let rollBar = CGGradient(colorsSpace: nil,
                                     colors: [CGColor(gray: 1, alpha: 0), CGColor(gray: 1, alpha: 0.09),
                                              CGColor(gray: 1, alpha: 0)] as CFArray,
                                     locations: [0, 0.5, 1])!

    private static let maxLines = 6
    /// Short enough that the lowest line survives a circular crop.
    private static let maxCharacters = 48
    private lazy var columnWidth = CGFloat(CTLineGetTypographicBounds(
        line(String(repeating: "0", count: Self.maxCharacters), font: lineFont,
             color: phosphor, kern: 0), nil, nil, nil))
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
        guard let picture = content.isProblem ? noSignal(content) : bootSequence(content),
              let buffer = makeBuffer() else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let ctx = Self.context(data: CVPixelBufferGetBaseAddress(buffer),
                                     width: width, height: height,
                                     bytesPerRow: CVPixelBufferGetBytesPerRow(buffer)) else { return nil }

        if mirrored {
            ctx.translateBy(x: CGFloat(width), y: 0)
            ctx.scaleBy(x: -1, y: 1)
        }
        ctx.setBlendMode(.copy)
        ctx.interpolationQuality = .none
        ctx.draw(picture, in: CGRect(x: 0, y: 0, width: width, height: height))
        return buffer
    }

    // MARK: Pictures

    /// A spinner counting the seconds, over the newest boot steps in a column
    /// in the middle, each fading in as it arrives.
    private func bootSequence(_ content: Content) -> CGImage? {
        if content.lines.count < previousLineCount { resetLineFades() }
        previousLineCount = content.lines.count

        let seconds = String(format: "%.1f", content.elapsed)
        let lines = content.lines.suffix(Self.maxLines)
        let turn = -content.elapsed * 2 * .pi

        return tube(elapsed: content.elapsed, fritzes: false) { ctx, x, ghost in
            let color = ghost ?? self.accent
            ctx.setStrokeColor(color)
            ctx.setLineWidth(8)
            ctx.setLineCap(.round)
            ctx.addArc(center: CGPoint(x: x, y: 710), radius: 56, startAngle: turn,
                       endAngle: turn + 1.5 * .pi, clockwise: false)
            ctx.strokePath()

            // Small text stays readable without color ghosts.
            guard ghost == nil else { return }
            self.draw(seconds, at: CGPoint(x: x, y: 699), font: self.lineFont,
                      color: CGColor(gray: 1, alpha: 0.6), in: ctx)
            let left = x - self.columnWidth / 2
            // Keep each line's fade as it scrolls into a different row.
            for index in lines.indices {
                let line = lines[index]
                let opacity = self.lineOpacity(at: index, text: line, elapsed: content.elapsed)
                guard opacity > 0 else { continue }
                let newest = index == lines.endIndex - 1
                let text = line.count > Self.maxCharacters
                    ? String(line.prefix(Self.maxCharacters - 1)) + "…" : line
                let y = 570 - CGFloat(index - lines.startIndex) * 48
                if newest {
                    self.draw(">", at: CGPoint(x: left - 40, y: y), font: self.lineFont,
                              color: self.accent.copy(alpha: opacity)!, centered: false, in: ctx)
                }
                self.draw(text, at: CGPoint(x: left, y: y), font: self.lineFont,
                          color: CGColor(gray: 1, alpha: (newest ? 0.94 : 0.42) * opacity),
                          centered: false, in: ctx)
            }
        }
    }

    /// The camera-off symbol over a blinking "no signal".
    private func noSignal(_ content: Content) -> CGImage? {
        let headingOn = content.elapsed.truncatingRemainder(dividingBy: 1.2) < 0.8

        return tube(elapsed: content.elapsed, fritzes: true) { ctx, x, ghost in
            let color = ghost ?? self.phosphor
            ctx.saveGState()
            ctx.translateBy(x: x, y: 610)
            ctx.scaleBy(x: 1.5, y: 1.5)
            ctx.clip(to: CGRect(x: -100, y: -90, width: 200, height: 180))
            ctx.setStrokeColor(color)
            CameraOffSymbol.stroke(in: ctx)
            ctx.restoreGState()
            self.draw("NO SIGNAL", at: CGPoint(x: x, y: 370), font: self.signalFont,
                      color: headingOn ? color : color.copy(alpha: color.alpha * 0.12)!,
                      kern: 14, in: ctx)
        }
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

    private func line(_ text: String, font: CTFont, color: CGColor, kern: CGFloat) -> CTLine {
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
            NSAttributedString.Key(kCTKernAttributeName as String): kern,
        ]
        return CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
    }

    /// `centered` puts `point.x` at the middle of the text, not its left edge.
    private func draw(_ text: String, at point: CGPoint, font: CTFont, color: CGColor,
                      kern: CGFloat = 0, centered: Bool = true, in ctx: CGContext) {
        let line = line(text, font: font, color: color, kern: kern)
        var point = point
        if centered {
            // The kerning after the last letter is not part of what you see.
            point.x -= (CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)) - kern) / 2
        }
        ctx.textPosition = point
        CTLineDraw(line, ctx)
    }

    // MARK: Tube

    /// Shows `picture` the way an old tube TV would: red and cyan ghosts
    /// either side of it, under snow, scan lines and a rolling bar. Now and
    /// then a strip of it slides sideways. With `fritzes`, every few seconds
    /// the colors split wide and the snow takes over for a moment.
    ///
    /// `picture` draws itself centered on the given x, in the ghost color when
    /// there is one. It is called several times a frame. Everything that looks
    /// random comes from the frame number, so the same moment always draws the
    /// same picture.
    private func tube(elapsed: Double, fritzes: Bool,
                      picture: (_ ctx: CGContext, _ x: CGFloat, _ ghost: CGColor?) -> Void) -> CGImage? {
        guard let ctx = canvas, let background else { return nil }
        let w = CGFloat(width), h = CGFloat(height)
        let bounds = CGRect(x: 0, y: 0, width: w, height: h)
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.scaleBy(x: 0.5, y: 0.5)
        ctx.setBlendMode(.copy)
        ctx.draw(background, in: bounds)
        ctx.setBlendMode(.normal)

        let frame = UInt64(elapsed * 15)
        func roll(_ salt: UInt64) -> CGFloat { Self.random(frame, salt) }
        let fritzing = fritzes && elapsed.truncatingRemainder(dividingBy: 4.3) < 0.45
        let fringe = fritzing ? 6 + 14 * roll(1) : 2 + 2 * roll(1)

        func signal(_ shift: CGFloat) {
            let passes: [(CGFloat, CGColor?, CGBlendMode)] =
                [(-fringe, redFringe, .screen), (fringe, cyanFringe, .screen), (0, nil, .normal)]
            for (offset, ghost, blend) in passes {
                ctx.setBlendMode(blend)
                picture(ctx, w / 2 + shift + offset, ghost)
            }
            ctx.setBlendMode(.normal)
        }

        ctx.saveGState()
        ctx.setAlpha((fritzing ? 0.55 : 0.84) + 0.16 * roll(2))
        if fritzing || roll(3) < 0.08 {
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
            ctx.draw(snow[Int(roll(7) * CGFloat(snow.count)) % snow.count], in: bounds)
            ctx.setAlpha(1)
        }
        let barHeight: CGFloat = 220
        let barTop = h + barHeight
            - CGFloat((elapsed * 260).truncatingRemainder(dividingBy: Double(h + 2 * barHeight)))
        ctx.clip(to: CGRect(x: 0, y: barTop - barHeight, width: w, height: barHeight))
        ctx.drawLinearGradient(rollBar, start: CGPoint(x: 0, y: barTop - barHeight),
                               end: CGPoint(x: 0, y: barTop), options: [])
        ctx.restoreGState()

        if let glass { ctx.draw(glass, in: bounds) }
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
    private func makeGlass() -> CGImage? {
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

    /// The extension card's plum-to-charcoal wash and glow, drawn once.
    private func makeBackground() -> CGImage? {
        guard let ctx = Self.context(data: nil, width: width / 2, height: height / 2, bytesPerRow: 0)
        else { return nil }
        let w = CGFloat(width), h = CGFloat(height)
        ctx.scaleBy(x: 0.5, y: 0.5)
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

    private static func context(data: UnsafeMutableRawPointer?, width: Int, height: Int,
                                bytesPerRow: Int) -> CGContext? {
        CGContext(data: data, width: width, height: height, bitsPerComponent: 8,
                  bytesPerRow: bytesPerRow,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                      | CGBitmapInfo.byteOrder32Little.rawValue)
    }
}
