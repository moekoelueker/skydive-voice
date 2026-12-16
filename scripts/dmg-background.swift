// Draws the disk image background in Skydive Voice's palette (Sources/Style.swift, Light):
// canvas, ink, detail and the teal accent arrow from the app to Applications.
//   swift scripts/dmg-background.swift <output-directory>
// Writes dmg-background.png (72 dpi) and dmg-background@2x.png (144 dpi). make-dmg.sh hands both to
// dmgbuild, which joins them into one multi-resolution picture. Geometry comes from dmg-layout.json.
//
// NSGraphicsContext(bitmapImageRep:) already maps points to the rep's pixels using rep.size, so the
// drawing is written in points and must not scale the context as well. 1.0.0 shipped with both, so
// every Retina Mac showed the @2x page at double size: a cropped arrow and half a sentence.
// matchesOneX() below is the regression guard: the @2x page, scaled down, must match the 1x page.
// Finder's window frame includes the title bar, so text stays above y = 340 (top-down).
import AppKit
import Foundation

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write(Data("usage: dmg-background.swift <output-directory>\n".utf8))
    exit(2)
}
let outDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let layoutURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("dmg-layout.json")
let layout = try JSONSerialization.jsonObject(with: Data(contentsOf: layoutURL)) as! [String: Any]
func number(_ dict: [String: Any], _ key: String) -> CGFloat { CGFloat((dict[key] as! NSNumber).doubleValue) }
let window = layout["window"] as! [String: Any]
let width = number(window, "width"), height = number(window, "height")
let iconSize = number(layout, "icon_size")
let appIcon = layout["app_icon"] as! [String: Any], applicationsIcon = layout["applications_icon"] as! [String: Any]

func hex(_ value: Int) -> NSColor {
    NSColor(srgbRed: CGFloat(value >> 16) / 255, green: CGFloat(value >> 8 & 255) / 255, blue: CGFloat(value & 255) / 255, alpha: 1)
}
let canvas = hex(0xf3f6f6), ink = hex(0x12282d), detail = hex(0x46595e), accent = hex(0x075e57)

/// Draws on a canvas of `width` by `height` points; icon positions are measured from the top left.
func draw() {
    canvas.setFill()
    NSBezierPath.fill(NSRect(x: 0, y: 0, width: width, height: height))
    func flipped(_ y: CGFloat) -> CGFloat { height - y }
    let center = NSMutableParagraphStyle()
    center.alignment = .center
    func line(_ text: String, size: CGFloat, weight: NSFont.Weight, color: NSColor, at y: CGFloat) {
        let string = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color, .paragraphStyle: center,
        ])
        let lineHeight = string.size().height
        string.draw(in: NSRect(x: 0, y: flipped(y) - lineHeight / 2, width: width, height: lineHeight))
    }
    line("Drag Skydive Voice to Applications", size: 24, weight: .bold, color: ink, at: 56)
    line("Then open it from Applications. The Setup Guide walks you through the rest.", size: 14, weight: .medium, color: detail, at: 90)
    line("Needs an Apple silicon Mac, macOS 26 or later, and ChatGPT with Skydive access.", size: 12, weight: .medium,
         color: detail, at: 326)

    // The arrow runs between the two icons at the height of their centres, with a gap to each.
    let y = flipped(number(appIcon, "y"))
    let startX = number(appIcon, "x") + iconSize / 2 + 30
    let endX = number(applicationsIcon, "x") - iconSize / 2 - 30
    let thickness: CGFloat = 6, head: CGFloat = 22
    accent.setStroke()
    accent.setFill()
    let shaft = NSBezierPath()
    shaft.move(to: NSPoint(x: startX, y: y))
    shaft.line(to: NSPoint(x: endX - head + 4, y: y))
    shaft.lineWidth = thickness
    shaft.lineCapStyle = .round
    shaft.stroke()
    let tip = NSBezierPath()
    tip.move(to: NSPoint(x: endX, y: y))
    tip.line(to: NSPoint(x: endX - head, y: y + head * 0.62))
    tip.line(to: NSPoint(x: endX - head, y: y - head * 0.62))
    tip.close()
    tip.lineJoinStyle = .round
    tip.lineWidth = 3
    tip.fill()
    tip.stroke()
}

func render(scale: Int) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(width) * scale, pixelsHigh: Int(height) * scale,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    // The point size makes the PNG 72 dpi at 1x and 144 dpi at 2x, which pairs them, and it is also
    // what scales the context: no scaleBy here (see the top of this file).
    rep.size = NSSize(width: width, height: height)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    draw()
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

/// The page at 1x size, as RGBA bytes.
func oneX(_ rep: NSBitmapImageRep) -> [UInt8] {
    let w = Int(width), h = Int(height)
    var bytes = [UInt8](repeating: 0, count: w * h * 4)
    bytes.withUnsafeMutableBytes { buffer in
        let context = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.interpolationQuality = .high
        context.draw(rep.cgImage!, in: CGRect(x: 0, y: 0, width: w, height: h))
    }
    return bytes
}

/// The @2x page scaled down must match the 1x page, and both must carry the drawing.
func matchesOneX(_ one: NSBitmapImageRep, _ two: NSBitmapImageRep) -> Bool {
    let a = oneX(one), b = oneX(two)
    let background = oneX(one).prefix(4)
    var inked = 0, difference = 0
    for i in stride(from: 0, to: a.count, by: 4) {
        if zip(a[i..<i+3], background.prefix(3)).contains(where: { abs(Int($0) - Int($1)) > 24 }) { inked += 1 }
        for c in 0..<3 { difference += abs(Int(a[i+c]) - Int(b[i+c])) }
    }
    let mean = Double(difference) / Double(a.count / 4 * 3)
    print("1x page: \(inked) drawn pixels; @2x page scaled down differs by \(String(format: "%.2f", mean)) on average")
    return inked > 3000 && mean < 3
}

let one = render(scale: 1), two = render(scale: 2)
guard matchesOneX(one, two) else {
    FileHandle.standardError.write(Data("The @2x background does not match the 1x one; check the context scale.\n".utf8))
    exit(1)
}
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
try one.representation(using: .png, properties: [:])!.write(to: outDir.appendingPathComponent("dmg-background.png"))
try two.representation(using: .png, properties: [:])!.write(to: outDir.appendingPathComponent("dmg-background@2x.png"))
