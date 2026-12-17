// Draws the app icon: a quote page with pounds and dollars side by side.
import AppKit

func draw(_ size: CGFloat) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let c = NSGraphicsContext.current!.cgContext
    c.scaleBy(x: size / 1024, y: size / 1024)

    func rgb(_ r: Int, _ g: Int, _ b: Int) -> NSColor {
        NSColor(red: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
    }
    func box(_ rect: CGRect, _ radius: CGFloat) -> NSBezierPath {
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
    }
    func symbol(_ text: String, _ centre: CGPoint, _ colour: NSColor, _ points: CGFloat) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont(name: "Helvetica-Bold", size: points)!, .foregroundColor: colour]
        let s = NSAttributedString(string: text, attributes: attributes)
        let m = s.size()
        s.draw(at: CGPoint(x: centre.x - m.width / 2, y: centre.y - m.height / 2))
    }

    // The same near-black tile and white wordmark as the Hydra Dashboard icon,
    // on the standard macOS icon grid.
    let tile = box(CGRect(x: 100, y: 100, width: 824, height: 824), 186)
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -12), blur: 28,
                color: NSColor.black.withAlphaComponent(0.3).cgColor)
    rgb(17, 17, 17).setFill(); tile.fill()
    c.restoreGState()

    // White wordmark, using the logo's shape as a mask.
    let logo = NSImage(contentsOfFile: "brand/hydra-logo.png")!
    var proposed = CGRect(origin: .zero, size: logo.size)
    let mask = logo.cgImage(forProposedRect: &proposed, context: nil, hints: nil)!
    let width: CGFloat = 630, height = width * CGFloat(mask.height) / CGFloat(mask.width)
    let area = CGRect(x: 512 - width / 2, y: 490, width: width, height: height)
    c.saveGState()
    c.beginTransparencyLayer(auxiliaryInfo: nil)
    c.draw(mask, in: area)
    c.setBlendMode(.sourceIn)
    c.setFillColor(NSColor.white.cgColor)
    c.fill(area)
    c.endTransparencyLayer()
    c.restoreGState()

    // What this one does: pounds into another currency.
    NSColor.white.withAlphaComponent(0.16).setFill()
    box(CGRect(x: 302, y: 262, width: 420, height: 148), 74).fill()
    symbol("£  ⇄  $", CGPoint(x: 512, y: 338), .white, 92)
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let folder = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    try draw(CGFloat(base)).write(to: folder.appendingPathComponent("icon_\(base)x\(base).png"))
    try draw(CGFloat(base * 2)).write(to: folder.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
