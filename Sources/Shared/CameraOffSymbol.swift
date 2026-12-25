import CoreGraphics

/// A camera with a line through it, about 170 points wide and centered on the
/// origin. It uses the context's stroke color, so set that and the transform
/// first.
enum CameraOffSymbol {

    static func stroke(in ctx: CGContext) {
        ctx.setLineWidth(6)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)

        let camera = CGMutablePath()
        camera.move(to: CGPoint(x: -64, y: -44))
        camera.addLine(to: CGPoint(x: 64, y: -44))
        camera.addQuadCurve(to: CGPoint(x: 78, y: -30), control: CGPoint(x: 78, y: -44))
        camera.addLine(to: CGPoint(x: 78, y: 32))
        camera.addQuadCurve(to: CGPoint(x: 64, y: 46), control: CGPoint(x: 78, y: 46))
        camera.addLine(to: CGPoint(x: 34, y: 46))
        camera.addLine(to: CGPoint(x: 22, y: 60))
        camera.addLine(to: CGPoint(x: -22, y: 60))
        camera.addLine(to: CGPoint(x: -34, y: 46))
        camera.addLine(to: CGPoint(x: -64, y: 46))
        camera.addQuadCurve(to: CGPoint(x: -78, y: 32), control: CGPoint(x: -78, y: 46))
        camera.addLine(to: CGPoint(x: -78, y: -30))
        camera.addQuadCurve(to: CGPoint(x: -64, y: -44), control: CGPoint(x: -78, y: -44))
        camera.closeSubpath()
        ctx.addPath(camera)
        ctx.strokePath()
        ctx.strokeEllipse(in: CGRect(x: -22, y: -22, width: 44, height: 44))

        let slash = CGMutablePath()
        slash.move(to: CGPoint(x: -84, y: 70))
        slash.addLine(to: CGPoint(x: 84, y: -68))
        // Clear a small gap underneath the slash within this layer, keeping
        // whatever is behind the symbol intact rather than painting over it.
        ctx.setBlendMode(.clear)
        ctx.setLineWidth(18)
        ctx.addPath(slash)
        ctx.strokePath()
        ctx.setBlendMode(.normal)
        ctx.setLineWidth(6)
        ctx.addPath(slash)
        ctx.strokePath()
        ctx.endTransparencyLayer()
    }
}
