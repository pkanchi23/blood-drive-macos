import AppKit

// Draw at every target size to keep the negative-space folder legible at 16 pt.
let base = URL(fileURLWithPath: CommandLine.arguments[1])
func rgb(_ value: Int, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(
        srgbRed: CGFloat(value >> 16) / 255, green: CGFloat((value >> 8) & 255) / 255,
        blue: CGFloat(value & 255) / 255, alpha: alpha)
}
func drop(_ small: Bool) -> NSBezierPath {
    let path = NSBezierPath()
    path.move(to: NSPoint(x: 512, y: 816))
    path.curve(
        to: NSPoint(x: 738, y: 449), controlPoint1: NSPoint(x: 598, y: 702), controlPoint2: NSPoint(x: 738, y: 596))
    path.curve(
        to: NSPoint(x: 512, y: 224), controlPoint1: NSPoint(x: 738, y: 321), controlPoint2: NSPoint(x: 638, y: 224))
    path.curve(
        to: NSPoint(x: 286, y: 449), controlPoint1: NSPoint(x: 386, y: 224), controlPoint2: NSPoint(x: 286, y: 321))
    path.curve(
        to: NSPoint(x: 512, y: 816), controlPoint1: NSPoint(x: 286, y: 596), controlPoint2: NSPoint(x: 426, y: 702))
    path.close()
    let hole = NSBezierPath()
    hole.move(to: .init(x: 383, y: 337))
    hole.line(to: .init(x: 641, y: 337))
    hole.line(to: .init(x: 641, y: 492))
    hole.line(to: .init(x: 516, y: 492))
    hole.line(to: .init(x: 479, y: 530))
    hole.line(to: .init(x: 383, y: 530))
    hole.close()
    if !small {
        hole.removeAllPoints()
        hole.move(to: .init(x: 405, y: 347))
        hole.line(to: .init(x: 619, y: 347))
        hole.curve(
            to: .init(x: 637, y: 365), controlPoint1: .init(x: 631, y: 347), controlPoint2: .init(x: 637, y: 354))
        hole.line(to: .init(x: 637, y: 469))
        hole.curve(
            to: .init(x: 619, y: 487), controlPoint1: .init(x: 637, y: 480), controlPoint2: .init(x: 631, y: 487))
        hole.line(to: .init(x: 529, y: 487))
        hole.curve(
            to: .init(x: 513, y: 494), controlPoint1: .init(x: 521, y: 487), controlPoint2: .init(x: 518, y: 489))
        hole.line(to: .init(x: 489, y: 518))
        hole.curve(
            to: .init(x: 473, y: 525), controlPoint1: .init(x: 484, y: 523), controlPoint2: .init(x: 481, y: 525))
        hole.line(to: .init(x: 405, y: 525))
        hole.curve(
            to: .init(x: 387, y: 507), controlPoint1: .init(x: 394, y: 525), controlPoint2: .init(x: 387, y: 518))
        hole.line(to: .init(x: 387, y: 365))
        hole.curve(
            to: .init(x: 405, y: 347), controlPoint1: .init(x: 387, y: 354), controlPoint2: .init(x: 394, y: 347))
        hole.close()
    }
    path.append(hole)
    path.windingRule = .evenOdd
    return path
}
for size in [16, 32, 128, 256, 512] {
    for factor in [1, 2] {
        let n = size * factor
        let image = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: n, pixelsHigh: n, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
        let ctx = NSGraphicsContext.current!.cgContext
        let scale = CGFloat(n) / 1024
        ctx.scaleBy(x: scale, y: scale)
        let bg = NSBezierPath(
            roundedRect: NSRect(x: 98, y: 98, width: 828, height: 828), xRadius: 198, yRadius: 198)
        ctx.saveGState()
        ctx.setShadow(
            offset: .init(width: 0, height: -13 * scale), blur: 20 * scale, color: rgb(0x000000, 0.32).cgColor)
        rgb(0x171719).setFill()
        bg.fill()
        ctx.restoreGState()
        NSGradient(colors: [rgb(0x101012), rgb(0x202023), rgb(0x353539)])!.draw(in: bg, angle: 90)
        ctx.saveGState()
        bg.addClip()
        rgb(0xffffff, 0.15).setStroke()
        bg.lineWidth = 9
        bg.stroke()
        ctx.restoreGState()
        let mark = drop(n <= 32)
        ctx.saveGState()
        ctx.setShadow(
            offset: .init(width: 0, height: -7 * scale), blur: 14 * scale, color: rgb(0x000000, 0.4).cgColor)
        rgb(0xa70c28).setFill()
        mark.fill()
        ctx.restoreGState()
        ctx.saveGState()
        ctx.addPath(mark.cgPath)
        ctx.clip(using: .evenOdd)
        NSGradient(colors: [rgb(0xd92840), rgb(0xf34355), rgb(0xff786c)])!.draw(in: mark.bounds, angle: 70)
        rgb(0xffffff, 0.22).setStroke()
        mark.lineWidth = 6
        mark.stroke()
        ctx.restoreGState()
        let file = "icon_\(size)x\(size)" + (factor == 2 ? "@2x" : "") + ".png"
        try image.representation(using: .png, properties: [:])!.write(to: base.appendingPathComponent(file))
    }
}
