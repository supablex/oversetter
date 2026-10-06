import AppKit
import CoreGraphics
import CoreText
import ImageIO
import UniformTypeIdentifiers

// Renders a 1024×1024 macOS app icon following Apple's icon grid (824pt body, 100pt margin).
let canvas = 1024
let space = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: canvas, height: canvas, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

func linearGradient(_ colors: [CGColor], from start: CGPoint, to end: CGPoint) {
    let gradient = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil)!
    ctx.drawLinearGradient(gradient, start: start, end: end, options: [])
}

/// Speech bubble: rounded rectangle with a small tail at the bottom-left or bottom-right.
func bubblePath(_ rect: CGRect, radius: CGFloat, tailOnLeft: Bool) -> CGPath {
    let path = CGMutablePath()
    path.addRoundedRect(in: rect, cornerWidth: radius, cornerHeight: radius)
    let baseX = tailOnLeft ? rect.minX + radius * 0.9 : rect.maxX - radius * 0.9
    let direction: CGFloat = tailOnLeft ? -1 : 1
    path.move(to: CGPoint(x: baseX - 46 * direction, y: rect.minY + 4))
    path.addQuadCurve(to: CGPoint(x: baseX + 62 * direction, y: rect.minY - 78),
                      control: CGPoint(x: baseX + 8 * direction, y: rect.minY - 30))
    path.addQuadCurve(to: CGPoint(x: baseX + 46 * direction, y: rect.minY + 4),
                      control: CGPoint(x: baseX + 40 * direction, y: rect.minY - 20))
    path.closeSubpath()
    return path
}

func drawGlyph(_ text: String, centeredIn rect: CGRect, size: CGFloat, color fill: CGColor) {
    let base = NSFont.systemFont(ofSize: size, weight: .bold)
    let usedFont = base.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: size) } ?? base
    let attributed = NSAttributedString(string: text, attributes: [
        NSAttributedString.Key(kCTFontAttributeName as String): usedFont,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): fill,
    ])
    let line = CTLineCreateWithAttributedString(attributed)
    let bounds = CTLineGetBoundsWithOptions(line, [.useGlyphPathBounds])
    ctx.textPosition = CGPoint(x: rect.midX - bounds.width / 2 - bounds.minX, y: rect.midY - bounds.height / 2 - bounds.minY)
    CTLineDraw(line, ctx)
}

// Body with drop shadow.
let body = CGRect(x: 100, y: 100, width: 824, height: 824)
let bodyPath = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 28, color: color(0x000000, 0.35))
ctx.addPath(bodyPath)
ctx.setFillColor(color(0x0E6E6A))
ctx.fillPath()
ctx.restoreGState()

ctx.saveGState()
ctx.addPath(bodyPath)
ctx.clip()
linearGradient([color(0x2BC4B4), color(0x0C7C8C), color(0x0A4F7A)], from: CGPoint(x: 512, y: 924), to: CGPoint(x: 512, y: 100))
// Soft top highlight.
linearGradient([color(0xFFFFFF, 0.18), color(0xFFFFFF, 0)], from: CGPoint(x: 512, y: 924), to: CGPoint(x: 512, y: 640))
ctx.restoreGState()

// Back bubble (Norwegian – Å).
let backRect = CGRect(x: 196, y: 470, width: 400, height: 300)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -8), blur: 24, color: color(0x00203A, 0.30))
ctx.addPath(bubblePath(backRect, radius: 96, tailOnLeft: true))
ctx.setFillColor(color(0xFFFFFF, 0.94))
ctx.fillPath()
ctx.restoreGState()
drawGlyph("Å", centeredIn: backRect.offsetBy(dx: 0, dy: 4), size: 210, color: color(0x0C6E86))

// Front bubble (Turkish – Ğ).
let frontRect = CGRect(x: 428, y: 262, width: 400, height: 300)
let frontPath = bubblePath(frontRect, radius: 96, tailOnLeft: false)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 30, color: color(0x00203A, 0.40))
ctx.addPath(frontPath)
ctx.setFillColor(color(0xFF8C42))
ctx.fillPath()
ctx.restoreGState()
ctx.saveGState()
ctx.addPath(frontPath)
ctx.clip()
linearGradient([color(0xFFB04A), color(0xFF6F3C)], from: CGPoint(x: 0, y: frontRect.maxY), to: CGPoint(x: 0, y: frontRect.minY - 80))
ctx.restoreGState()
drawGlyph("Ğ", centeredIn: frontRect.offsetBy(dx: 0, dy: 4), size: 210, color: color(0xFFFFFF))

let image = ctx.makeImage()!
let url = URL(fileURLWithPath: CommandLine.arguments[1])
let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(destination, image, nil)
guard CGImageDestinationFinalize(destination) else { fatalError("PNG yazılamadı") }
