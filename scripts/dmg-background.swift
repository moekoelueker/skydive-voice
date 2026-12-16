// Draws the disk image background in Skydive Voice's palette (Sources/Style.swift, Light):
// canvas, ink, detail and the teal accent arrow from the app to Applications.
//   swift scripts/dmg-background.swift <output-directory>
// Writes dmg-background.png (72 dpi) and dmg-background@2x.png (144 dpi). make-dmg.sh hands both to
// dmgbuild, which joins them into one multi-resolution picture. Geometry comes from dmg-layout.json.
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
    let title = NSAttributedString(string: "Drag Skydive Voice to Applications", attributes: [
        .font: NSFont.systemFont(ofSize: 26, weight: .bold), .foregroundColor: ink, .paragraphStyle: center,
    ])
    let titleHeight = title.size().height
    title.draw(in: NSRect(x: 0, y: flipped(64) - titleHeight / 2, width: width, height: titleHeight))
    let note = NSAttributedString(string: "Then open it from Applications. The voice downloads on first run.", attributes: [
        .font: NSFont.systemFont(ofSize: 14, weight: .medium), .foregroundColor: detail, .paragraphStyle: center,
    ])
    let noteHeight = note.size().height
    note.draw(in: NSRect(x: 0, y: flipped(338) - noteHeight / 2, width: width, height: noteHeight))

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

func render(scale: Int, to url: URL) throws {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(width) * scale, pixelsHigh: Int(height) * scale,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    // The point size makes the PNG 72 dpi at 1x and 144 dpi at 2x, which pairs them.
    rep.size = NSSize(width: width, height: height)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSGraphicsContext.current?.cgContext.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
    draw()
    NSGraphicsContext.restoreGraphicsState()
    try rep.representation(using: .png, properties: [:])!.write(to: url)
}

try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
try render(scale: 1, to: outDir.appendingPathComponent("dmg-background.png"))
try render(scale: 2, to: outDir.appendingPathComponent("dmg-background@2x.png"))
