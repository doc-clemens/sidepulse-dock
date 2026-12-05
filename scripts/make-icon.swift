// Draws the SidePulse Dock app icon (1024 px PNG): a frosted-glass app tile with a soft Siri-coloured
// glow rising from its bottom edge, like the Dock reflection, and a liquid-glass disc that refracts it. Usage: swift scripts/make-icon.swift <out.png>
import AppKit
import CoreImage

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon.png"
let S = 1024
let cs = CGColorSpace(name: CGColorSpace.sRGB)!
func rgb(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) -> CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: a) }
func canvas() -> CGContext {
    CGContext(data: nil, width: S, height: S, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
}

// macOS icon grid: 824 px tile, corner radius ~185
let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
let tilePath = CGPath(roundedRect: tile, cornerWidth: 185, cornerHeight: 185, transform: nil)

// 1. the light behind the glass: Siri colours along the bottom edge, heavily blurred
let light = canvas()
light.setFillColor(rgb(0.12, 0.12, 0.17)); light.fill(CGRect(x: 0, y: 0, width: S, height: S))
let blobs: [(x: Double, y: Double, r: Double, c: (Double, Double, Double))] = [
    (210, 110, 240, (0.95, 0.15, 0.75)),   // magenta
    (380, 90, 240, (0.30, 0.25, 1.00)),   // blue
    (580, 120, 240, (0.10, 0.85, 0.95)),   // cyan
    (760, 100, 230, (0.25, 0.95, 0.45)),   // green
    (880, 150, 190, (0.95, 0.25, 0.60)),   // pink
    (480, 60, 300, (0.55, 0.35, 1.00)),    // violet core at the edge
]
for b in blobs {
    let g = CGGradient(colorsSpace: cs, colors: [rgb(b.c.0, b.c.1, b.c.2, 1), rgb(b.c.0, b.c.1, b.c.2, 0)] as CFArray, locations: [0, 1])!
    light.setBlendMode(.screen)
    light.drawRadialGradient(g, startCenter: CGPoint(x: b.x, y: b.y), startRadius: 0,
                             endCenter: CGPoint(x: b.x, y: b.y), endRadius: b.r, options: [])
}
let ci = CIImage(cgImage: light.makeImage()!).clampedToExtent()
    .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 60])
    .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1.25])
    .cropped(to: CGRect(x: 0, y: 0, width: S, height: S))
let glow = CIContext().createCGImage(ci, from: ci.extent)!

// 2. compose the tile
let ctx = canvas()
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 34, color: rgb(0, 0, 0, 0.40))
ctx.addPath(tilePath); ctx.setFillColor(rgb(0.1, 0.1, 0.14)); ctx.fillPath()
ctx.restoreGState()

ctx.saveGState()
ctx.addPath(tilePath); ctx.clip()
ctx.draw(glow, in: CGRect(x: 0, y: 0, width: S, height: S))
// frosted glass: milky white veil, denser at the top, so the colour seems to shine through from below
let frost = CGGradient(colorsSpace: cs, colors: [rgb(1, 1, 1, 0.30), rgb(1, 1, 1, 0.16), rgb(1, 1, 1, 0.06)] as CFArray,
                       locations: [0, 0.55, 1])!
ctx.drawLinearGradient(frost, start: CGPoint(x: 0, y: tile.maxY), end: CGPoint(x: 0, y: tile.minY), options: [])
// fine grain for the frosted look
var seed: UInt64 = 42
func rnd() -> Double { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Double(seed >> 33) / Double(1 << 31) }
for _ in 0..<26000 {
    let x = tile.minX + rnd() * tile.width, y = tile.minY + rnd() * tile.height
    ctx.setFillColor(rgb(1, 1, 1, 0.035 * rnd())); ctx.fill(CGRect(x: x, y: y, width: 2, height: 2))
}
// glossy top highlight
let gloss = CGGradient(colorsSpace: cs, colors: [rgb(1, 1, 1, 0.22), rgb(1, 1, 1, 0)] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(gloss, start: CGPoint(x: 0, y: tile.maxY), end: CGPoint(x: 0, y: tile.maxY - 300), options: [])
ctx.restoreGState()

// glass rim: bright at the top, fading towards the bottom
ctx.saveGState()
ctx.addPath(CGPath(roundedRect: tile.insetBy(dx: 2, dy: 2), cornerWidth: 183, cornerHeight: 183, transform: nil))
ctx.setLineWidth(4); ctx.replacePathWithStrokedPath(); ctx.clip()
let rim = CGGradient(colorsSpace: cs, colors: [rgb(1, 1, 1, 0.55), rgb(1, 1, 1, 0.12)] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(rim, start: CGPoint(x: 0, y: tile.maxY), end: CGPoint(x: 0, y: tile.minY), options: [])
ctx.restoreGState()


// 3. liquid-glass lens: a clear glass disc that refracts the tile behind it, strongest at its rim
// what the disc sees: the glow and frost without the tile's rounded edge, so the rim never samples outside
let behind = canvas()
behind.draw(glow, in: CGRect(x: 0, y: 0, width: S, height: S))
behind.drawLinearGradient(frost, start: CGPoint(x: 0, y: tile.maxY), end: CGPoint(x: 0, y: tile.minY), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
let base = behind.makeImage()!
let lc = CGPoint(x: 512, y: 400), lr = 245.0
let civ = CIVector(x: lc.x, y: lc.y)
var refr = CIImage(cgImage: base).clampedToExtent()
    .applyingFilter("CIBumpDistortion", parameters: [kCIInputCenterKey: civ, kCIInputRadiusKey: lr * 1.9, kCIInputScaleKey: -0.85])
    .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1.35, kCIInputBrightnessKey: 0.03, kCIInputContrastKey: 1.08])
refr = refr.cropped(to: CGRect(x: 0, y: 0, width: S, height: S))
let refracted = CIContext().createCGImage(refr, from: refr.extent)!
let disc = CGRect(x: lc.x - lr, y: lc.y - lr, width: 2 * lr, height: 2 * lr)
ctx.saveGState()   // soft shadow under the disc
ctx.setShadow(offset: CGSize(width: 0, height: -18), blur: 40, color: rgb(0, 0, 0, 0.35))
ctx.addEllipse(in: disc); ctx.setFillColor(rgb(0.2, 0.2, 0.25, 1)); ctx.fillPath()
ctx.restoreGState()
ctx.saveGState()
ctx.addEllipse(in: disc); ctx.clip()
ctx.draw(refracted, in: CGRect(x: 0, y: 0, width: S, height: S))
// light caught inside the rim
let edge = CGGradient(colorsSpace: cs, colors: [rgb(1, 1, 1, 0), rgb(1, 1, 1, 0.10), rgb(1, 1, 1, 0.30)] as CFArray, locations: [0, 0.8, 1])!
ctx.drawRadialGradient(edge, startCenter: lc, startRadius: lr * 0.55, endCenter: lc, endRadius: lr, options: [])
// specular crescent, top left
ctx.saveGState()
let spec = CGMutablePath(); spec.addEllipse(in: disc.insetBy(dx: 18, dy: 18))
ctx.addPath(spec); ctx.clip()
let sp = CGGradient(colorsSpace: cs, colors: [rgb(1, 1, 1, 0.55), rgb(1, 1, 1, 0)] as CFArray, locations: [0, 1])!
ctx.drawRadialGradient(sp, startCenter: CGPoint(x: lc.x - lr * 0.48, y: lc.y + lr * 0.62), startRadius: 0,
                       endCenter: CGPoint(x: lc.x - lr * 0.48, y: lc.y + lr * 0.62), endRadius: lr * 0.45, options: [])
ctx.restoreGState()
ctx.restoreGState()
// rim: bright top-left, faint bottom-right
ctx.saveGState()
ctx.addEllipse(in: disc.insetBy(dx: 2.5, dy: 2.5)); ctx.setLineWidth(5); ctx.replacePathWithStrokedPath(); ctx.clip()
let rimL = CGGradient(colorsSpace: cs, colors: [rgb(1, 1, 1, 0.95), rgb(1, 1, 1, 0.15), rgb(1, 1, 1, 0.55)] as CFArray, locations: [0, 0.55, 1])!
ctx.drawLinearGradient(rimL, start: CGPoint(x: disc.minX, y: disc.maxY), end: CGPoint(x: disc.maxX, y: disc.minY), options: [])
ctx.restoreGState()

let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
print("wrote \(out)")
