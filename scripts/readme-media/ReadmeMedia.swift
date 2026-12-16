// Renders the README's pictures from the app's own SwiftUI views and snapshots:
//   scripts/readme-media/render.sh
// It writes PNG frames for the playback demo (turned into GIFs by render.sh), framed
// screenshots from .build/snapshots, the disk image window, the app icon and the
// download button to docs/images. Nothing is played, saved to the app's folders or
// read from the network.
import AppKit
import SwiftUI

private func hex(_ n:Int, _ alpha:Double = 1)->Color {
    Color(.sRGB,red:Double(n>>16)/255,green:Double(n>>8 & 255)/255,blue:Double(n & 255)/255,opacity:alpha)
}
/// GitHub's page colors, so the GIF's square edges disappear into the README.
private func page(_ dark:Bool)->Color {dark ? hex(0x0d1117) : hex(0xffffff)}

@MainActor
private func render<V:View>(_ view:V, dark:Bool)->NSBitmapImageRep {
    let host = NSHostingView(rootView:view.environment(\.colorScheme,dark ? .dark : .light))
    let window = NSWindow(contentRect:.zero,styleMask:.borderless,backing:.buffered,defer:false)
    window.appearance = NSAppearance(named:dark ? .darkAqua : .aqua)
    window.isOpaque = false
    window.backgroundColor = .clear
    window.contentView = host
    window.setContentSize(host.fittingSize)
    window.layoutIfNeeded()
    let bitmap = host.bitmapImageRepForCachingDisplay(in:host.bounds)!
    host.cacheDisplay(in:host.bounds,to:bitmap)
    return bitmap
}
private func write(_ bitmap:NSBitmapImageRep, _ url:URL) throws {
    try bitmap.representation(using:.png,properties:[:])!.write(to:url)
}
/// A snapshot at its point size, so a 2x render keeps every pixel.
private func picture(_ path:String)->NSImage {
    let image = NSImage(contentsOfFile:path)!
    let rep = image.representations.first!
    image.size = NSSize(width:rep.pixelsWide/2,height:rep.pixelsHigh/2)
    return image
}

/// A screenshot as a card: rounded corners, a hairline edge and a soft shadow on a clear background.
private struct Card<Content:View>:View {
    let dark:Bool
    var radius:CGFloat = 14
    @ViewBuilder let content:Content
    var body:some View {
        let shape = RoundedRectangle(cornerRadius:radius,style:.continuous)
        content.clipShape(shape)
            .overlay(shape.strokeBorder(dark ? Color.white.opacity(0.14) : Color.black.opacity(0.12),lineWidth:1))
            .shadow(color:.black.opacity(dark ? 0.5 : 0.16),radius:22,y:10)
            .padding(.horizontal,48).padding(.top,40).padding(.bottom,60)
    }
}

// MARK: Playback demo

private func ease(_ t:Double)->Double {let x = min(1,max(0,t)); return x*x*(3-2*x)}
private func lerp(_ a:CGPoint,_ b:CGPoint,_ t:Double)->CGPoint {
    CGPoint(x:a.x+(b.x-a.x)*t,y:a.y+(b.y-a.y)*t)
}

private struct DemoFrame {
    var opacity = 0.0
    var rise:CGFloat = 0
    var progress = 0.0
    var paused = false
    var speed = 1.25
    var cursor:CGPoint?
    var pressed = false
    var ripple:(CGPoint,Double)?
}

private struct Stage:View {
    static let size = CGSize(width:600,height:270)
    let dark:Bool
    let frame:DemoFrame
    let prefs:Preferences
    let display:Display
    let cursor:NSImage
    var body:some View {
        let stage = RoundedRectangle(cornerRadius:24,style:.continuous)
        let accent = dark ? 0x72dfcd : 0x075e57
        ZStack {
            page(dark)
            stage.fill(LinearGradient(colors:dark ? [hex(0x18262a),hex(0x10181b)] : [hex(0xf5f9f8),hex(0xe6efec)],
                                      startPoint:.top,endPoint:.bottom))
                .overlay(stage.fill(RadialGradient(colors:[hex(accent,dark ? 0.16 : 0.12),hex(accent,0)],
                                                   center:.center,startRadius:10,endRadius:260)))
                .overlay(stage.strokeBorder(dark ? Color.white.opacity(0.08) : Color.black.opacity(0.07)))
                .padding(10)
            VoicePill(prefs:prefs,display:display)
                .shadow(color:.black.opacity(dark ? 0.45 : 0.09),radius:16,y:6)
                .opacity(frame.opacity).offset(y:frame.rise)
            if let ripple = frame.ripple {
                Circle().strokeBorder(hex(accent),lineWidth:2)
                    .frame(width:14+40*ripple.1,height:14+40*ripple.1).opacity(0.9*(1-ripple.1))
                    .position(ripple.0)
            }
            if let point = frame.cursor {
                let hot = NSCursor.arrow.hotSpot
                Image(nsImage:cursor)
                    .scaleEffect(frame.pressed ? 0.9 : 1,anchor:.topLeading)
                    .position(x:point.x-hot.x+cursor.size.width/2,y:point.y-hot.y+cursor.size.height/2)
            }
        }
        .frame(width:Stage.size.width,height:Stage.size.height)
    }
}

/// Ten seconds at 20 frames a second: the pill plays, the pointer pauses and
/// resumes it, clicks Faster once, and the answer plays to the end.
@MainActor
private func playbackDemo(dark:Bool, into folder:URL) throws {
    let domain = UUID().uuidString
    let defaults = UserDefaults(suiteName:domain)!
    defer {defaults.removePersistentDomain(forName:domain)}
    let prefs = Preferences(defaults:defaults)
    prefs.appearance = dark ? .dark : .light
    prefs.speed = 1.25
    let display = Display()
    display.text = "Golden hour starts at 6:42 PM, and sunset is at 7:32. Want me to set a reminder for six thirty?"
    display.buffered = true
    display.status = "Speaking"
    let pillSize = NSHostingView(rootView:VoicePill(prefs:prefs,display:display)).fittingSize
    let origin = CGPoint(x:(Stage.size.width-pillSize.width)/2,y:(Stage.size.height-pillSize.height)/2)
    let row = origin.y+pillSize.height-11-VoiceStyle.hit/2
    let pause = CGPoint(x:origin.x+14+VoiceStyle.hit+3+VoiceStyle.hit/2,y:row)
    let plusX = origin.x+14+3*VoiceStyle.hit+3*3+((pillSize.width-28)-(3*VoiceStyle.hit+114+VoiceStyle.hit+18))/2+3+VoiceStyle.hit+50+VoiceStyle.hit/2
    let plus = CGPoint(x:plusX,y:row)
    let enter = CGPoint(x:Stage.size.width+20,y:Stage.size.height-20)
    let away = CGPoint(x:Stage.size.width+30,y:Stage.size.height+10)
    let cursor = NSCursor.arrow.image
    // Ten seconds at 20 frames a second. The pill is on screen from the first frame (what
    // GitHub shows while the GIF loads): it plays, the pointer pauses and resumes it, then
    // clicks Faster once, which adds 0.1x as in the app (Sources/main.swift, .faster). The
    // answer ends, the pill fades out and comes back at the start, so the loop is seamless.
    let fps = 20.0, total = 200
    let pauseAt = 2.0, resumeAt = 3.0, fasterAt = 3.7
    let slow = 1.25, fast = 1.35
    // Progress per second at 1.25x, so the whole answer lasts about eight seconds.
    let base = 0.13
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
    var progress = 0.0
    var end:Double?
    for i in 0..<total {
        let t = Double(i)/fps
        var f = DemoFrame()
        f.opacity = 1
        f.paused = t >= pauseAt && t < resumeAt
        f.speed = t >= fasterAt ? fast : slow
        if let done = end {
            // Out, a beat with nothing, then back in for the loop's first frame.
            let out = ease((t-done-0.3)/0.4), back = ease((t-done-1.1)/0.45)
            f.opacity = back > 0 ? back : 1-out
            f.rise = back > 0 ? CGFloat(12*(1-back)) : CGFloat(-8*out)
            if back > 0 {f.speed = slow; progress = 0}
        } else if !f.paused {
            progress = min(1,progress+base*(f.speed/slow)/fps)
            if progress >= 1 {end = t}
        }
        f.progress = progress
        switch t {
        case (pauseAt-1.0)..<pauseAt: f.cursor = lerp(enter,pause,ease(t-(pauseAt-1.0)))
        case pauseAt..<resumeAt: f.cursor = pause
        case resumeAt..<fasterAt: f.cursor = lerp(pause,plus,ease((t-resumeAt)/(fasterAt-resumeAt)))
        case fasterAt..<(fasterAt+0.4): f.cursor = plus
        case (fasterAt+0.4)..<(fasterAt+1.5): f.cursor = lerp(plus,away,ease((t-fasterAt-0.4)/1.1))
        default: f.cursor = nil
        }
        for (click,point) in [(pauseAt,pause),(resumeAt,pause),(fasterAt,plus)] where t >= click && t < click+0.5 {
            f.ripple = (point,(t-click)/0.5)
            f.pressed = t < click+0.12
        }
        prefs.speed = f.speed
        display.paused = f.paused
        display.progress = f.progress
        let bitmap = render(Stage(dark:dark,frame:f,prefs:prefs,display:display,cursor:cursor),dark:dark)
        try write(bitmap,folder.appendingPathComponent(String(format:"%04d.png",i)))
    }
    precondition(end != nil && end! < 8.6, "the answer must finish with time left for the loop")
}

// MARK: Disk image window

/// Icon positions and sizes come from scripts/dmg-layout.json, as in the real disk image.
@MainActor
private func diskImage(background:String, dark:Bool)->some View {
    let layout = try! JSONSerialization.jsonObject(with:Data(contentsOf:URL(fileURLWithPath:"scripts/dmg-layout.json"))) as! [String:Any]
    func number(_ dict:Any?,_ key:String)->CGFloat {CGFloat(((dict as! [String:Any])[key] as! NSNumber).doubleValue)}
    let window = layout["window"], size = number(layout,"icon_size"), text = number(layout,"text_size")
    let width = number(window,"width"), height = number(window,"height")
    let bg = picture(background)
    let app = NSImage(contentsOfFile:"Assets/AppIcon.icns")!
    let folder = NSWorkspace.shared.icon(forFile:"/Applications")
    func item(_ image:NSImage,_ name:String,_ x:CGFloat,_ y:CGFloat)->some View {
        VStack(spacing:6) {
            Image(nsImage:image).resizable().frame(width:size,height:size)
            Text(name).font(.system(size:text)).foregroundStyle(hex(0x12282d))
        }.position(x:x,y:y+16)
    }
    return Card(dark:dark,radius:12) {
        ZStack(alignment:.topLeading) {
            Image(nsImage:bg).frame(width:width,height:height)
            item(app,"Skydive Voice",number(layout["app_icon"],"x"),number(layout["app_icon"],"y"))
            item(folder,"Applications",number(layout["applications_icon"],"x"),number(layout["applications_icon"],"y"))
        }.frame(width:width,height:height)
    }
}

// MARK: Download button

private struct DownloadButton:View {
    let dark:Bool
    var body:some View {
        let fill = dark ? hex(0x72dfcd) : hex(0x075e57)
        let text = dark ? hex(0x0b2927) : Color.white
        HStack(spacing:12) {
            ZStack {
                Circle().fill(text.opacity(0.16))
                Path { p in
                    p.move(to:CGPoint(x:13,y:6)); p.addLine(to:CGPoint(x:13,y:19))
                    p.move(to:CGPoint(x:7.5,y:14)); p.addLine(to:CGPoint(x:13,y:19.5)); p.addLine(to:CGPoint(x:18.5,y:14))
                }.stroke(text,style:StrokeStyle(lineWidth:2.4,lineCap:.round,lineJoin:.round))
            }.frame(width:26,height:26)
            VStack(alignment:.leading,spacing:1) {
                Text("Download for Mac").font(.system(size:17,weight:.semibold))
                Text("Free  ·  Apple silicon  ·  macOS 26+").font(.system(size:11.5,weight:.medium)).opacity(0.82)
            }.foregroundStyle(text)
        }
        .padding(.leading,16).padding(.trailing,24).padding(.vertical,11)
        .background(Capsule().fill(fill))
        .padding(6)
    }
}

@main
struct ReadmeMedia {
    @MainActor static func main() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let args = CommandLine.arguments
        guard args.count == 4 else {
            FileHandle.standardError.write(Data("usage: readme-media <docs/images> <frames dir> <dmg background@2x.png>\n".utf8))
            exit(2)
        }
        let out = URL(fileURLWithPath:args[1],isDirectory:true)
        let frames = URL(fileURLWithPath:args[2],isDirectory:true)
        try FileManager.default.createDirectory(at:out,withIntermediateDirectories:true)
        let snaps = ".build/snapshots/"
        // App icon at 256 points.
        let icon = NSImage(contentsOfFile:"Assets/AppIcon.icns")!
        try write(render(Image(nsImage:icon).resizable().frame(width:256,height:256),dark:false),out.appendingPathComponent("icon.png"))
        // One-theme pictures: the disk image window is always light, and Settings shows
        // approved outputs and an approval waiting, which only the light snapshot has.
        try write(render(diskImage(background:args[3],dark:false),dark:false),out.appendingPathComponent("install.png"))
        try write(render(Card(dark:false) {Image(nsImage:picture(snaps+"light-playback-outputs-full.png"))},dark:false),
                  out.appendingPathComponent("settings.png"))
        for dark in [false,true] {
            let tag = dark ? "dark" : "light"
            try write(render(DownloadButton(dark:dark),dark:dark),out.appendingPathComponent("download-\(tag).png"))
            let shots:[(String,String)] = [
                ("\(tag)-history.png","history"),
                ("setup-instructions-\(tag).png","setup"),
                ("setup-done-approved-\(tag).png","setup-done"),
            ]
            for (file,name) in shots {
                let image = picture(snaps+file)
                let card = Card(dark:dark) {Image(nsImage:image)}
                try write(render(card,dark:dark),out.appendingPathComponent("\(name)-\(tag).png"))
            }
            try playbackDemo(dark:dark,into:frames.appendingPathComponent(tag))
            print("rendered",tag)
        }
    }
}
