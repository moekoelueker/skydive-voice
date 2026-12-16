import AppKit
import SwiftUI

enum Placement:String,CaseIterable {
    case bottom = "Bottom center", top = "Top center", left = "Bottom left", right = "Bottom right"
    func origin(size:CGSize,in frame:CGRect)->CGPoint {
        let inset:CGFloat = 24
        let x = self == .left ? frame.minX+inset : self == .right ? frame.maxX-size.width-inset : frame.midX-size.width/2
        return CGPoint(x:x.rounded(),y:self == .top ? frame.maxY-size.height-inset : frame.minY+inset)
    }
}
enum VoiceStyle {
    static let panelWidth:CGFloat = 342
    static let settingsWidth:CGFloat = 542
    static let hit:CGFloat = 32
    static let row:CGFloat = 44
    static let gap:CGFloat = 12
    static let radius:CGFloat = 18
    static let skips = [3,5,10,15]
    static let speeds = 0.75...3.0
    static func speedLabel(_ value:Double)->String {
        value.formatted(.number.precision(.fractionLength(0...2))) + "×"
    }
}

final class Preferences:ObservableObject {
    private let defaults:UserDefaults
    var changed:()->Void = {}
    @Published var appearance:VoiceAppearance {
        didSet {
            defaults.set(appearance.rawValue,forKey:"appearance")
            themeChanged(appearance)
        }
    }
    var themeChanged:(VoiceAppearance)->Void = {_ in}
    @Published var speed:Double {didSet {store(speed,"speed")}}
    @Published var skip:Int {didSet {store(skip,"skip")}}
    @Published var placement:Placement {didSet {store(placement.rawValue,"placement")}}
    @Published var pill:Bool {didSet {store(pill,"pill")}}
    @Published var captions:Bool {didSet {store(captions,"captions")}}
    init(defaults:UserDefaults = .standard) {
        self.defaults = defaults
        appearance = VoiceAppearance(rawValue:defaults.string(forKey:"appearance") ?? "") ?? .light
        let rate = defaults.double(forKey:"speed")
        speed = VoiceStyle.speeds.contains(rate) ? rate : 1
        let seconds = defaults.integer(forKey:"skip")
        skip = VoiceStyle.skips.contains(seconds) ? seconds : 5
        placement = Placement(rawValue:defaults.string(forKey:"placement") ?? "") ?? .bottom
        pill = defaults.object(forKey:"pill") as? Bool ?? true
        captions = defaults.object(forKey:"captions") as? Bool ?? true
    }
    func adjust(_ delta:Double) {
        speed = min(3,max(0.75,((speed+delta)*20).rounded()/20))
    }
    private func store(_ value:Any,_ key:String) {defaults.set(value,forKey:key); changed()}
}

final class Display:ObservableObject {
    @Published var text = ""
    @Published var paused = false
    @Published var buffered = false
    @Published var progress = 0.0
    @Published var status = "Voice idle"
    @Published var service = ServiceState()
    var permission:()->Void = {}
    var disable:()->Void = {}
    var retry:()->Void = {}
    /// The status footer's main button for the state it was drawn with (INS-02): the
    /// output or app that drawing named travels with the click, so a route or microphone
    /// change between drawing and clicking can never approve or allow something else. The
    /// controller checks it against what is current and refuses a stale one.
    func primaryAction(for state:ServiceState)->()->Void {
        switch state.action {
        case .start,.manual,.tryAuto: return { [weak self] in self?.auto() }
        case .access: return { [weak self] in self?.permission() }
        case .retry: return { [weak self] in self?.retry() }
        case .approve: let uid = state.askOutputUID; return { [weak self] in self?.approve(uid) }
        case .allowMic: let app = state.micApp; return { [weak self] in self?.allowMic(app) }
        }
    }
    /// "Always allow while <app> uses the mic", bound to the app that drawing named.
    func allowMicAlwaysAction(for state:ServiceState)->()->Void {
        let bundle = state.micBundle
        return { [weak self] in self?.allowMicAlways(bundle) }
    }
    /// The output's UID the question named.
    var approve:(String)->Void = {_ in}
    /// The app name the pause named.
    var allowMic:(String)->Void = {_ in}
    /// The app's bundle identifier the button named.
    var allowMicAlways:(String)->Void = {_ in}
    var action:(VoiceAction)->Void = {_ in}
    var preview:()->Void = {}
    var copy:(Bool)->Void = {_ in}
    var auto:()->Void = {}
}

private struct Tool:View {
    let title:String
    let symbol:String
    var main = false
    let run:()->Void
    @Environment(\.voiceHighContrast) private var highContrast
    @Environment(\.colorScheme) var scheme
    @Environment(\.colorSchemeContrast) var contrast
    @State private var hover = false
    var body:some View {
        let ink = Ink(scheme,highContrast ? .increased : contrast)
        Button(action:run) {
            Image(systemName:symbol).font(.system(size:main ? 14 : 15,weight:.semibold))
                .frame(width:VoiceStyle.hit,height:VoiceStyle.hit)
                .foregroundStyle(main ? ink.onAccent : ink.ink)
                .background(Circle().fill(main ? ink.accent : Color.primary.opacity(hover ? 0.1 : 0)))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(title).help(title).onHover {hover = $0}
    }
}

struct VoicePill:View {
    @ObservedObject var prefs:Preferences
    @ObservedObject var display:Display
    @Environment(\.accessibilityReduceTransparency) var solid
    @Environment(\.voiceHighContrast) private var highContrast
    @Environment(\.voiceSolid) private var forceSolid
    @Environment(\.colorScheme) var scheme
    @Environment(\.colorSchemeContrast) var contrast
    private var skip:String {String(prefs.skip)}
    private func symbol(_ direction:String)->String {
        let name = "go\(direction).\(skip)"
        return NSImage(systemSymbolName:name,accessibilityDescription:nil) == nil ? "go\(direction)" : name
    }
    var body:some View {
        let ink = Ink(scheme,highContrast ? .increased : contrast)
        let shape = RoundedRectangle(cornerRadius:VoiceStyle.radius,style:.continuous)
        VStack(spacing:9) {
            if prefs.captions {
                Text(verbatim:display.text)
                    .font(.system(size:16,weight:.medium)).lineSpacing(3)
                    .fixedSize(horizontal:false,vertical:true).multilineTextAlignment(.center)
                    .padding(.horizontal,6).padding(.top,4)
            }
            GeometryReader { g in
                ZStack(alignment:.leading) {
                    Capsule().fill(ink.well)
                    Capsule().fill(ink.accent).frame(width:g.size.width*display.progress)
                }
            }.frame(height:3).padding(.horizontal,5).accessibilityHidden(true)
            HStack(spacing:3) {
                Tool(title:"Back \(skip) seconds",symbol:symbol("backward")) {display.action(.back)}.disabled(!display.buffered)
                Tool(title:display.paused ? "Resume" : "Pause",symbol:display.paused ? "play.fill" : "pause.fill",main:true) {display.action(.pause)}
                Tool(title:"Forward \(skip) seconds",symbol:symbol("forward")) {display.action(.forward)}.disabled(!display.buffered)
                Spacer(minLength:1)
                HStack(spacing:0) {
                    Tool(title:"Slower",symbol:"minus") {display.action(.slower)}.disabled(prefs.speed <= 0.75)
                    Button(VoiceStyle.speedLabel(prefs.speed)) {display.action(.settings)}
                        .buttonStyle(.plain).font(.system(size:14,weight:.semibold,design:.rounded))
                        .monospacedDigit().frame(width:50,height:VoiceStyle.hit).help("Open playback settings")
                    Tool(title:"Faster",symbol:"plus") {display.action(.faster)}.disabled(prefs.speed >= 3)
                }.background(.primary.opacity(0.06),in:Capsule())
                Spacer(minLength:1)
                Tool(title:"Stop speaking",symbol:"xmark") {display.action(.stop)}
            }
        }
        .padding(.horizontal,14).padding(.vertical,11).frame(width:VoiceStyle.panelWidth)
        .foregroundStyle(ink.ink)
        .background {
            if forceSolid || solid || ink.strong {shape.fill(ink.surface)}
            else {shape.fill(.regularMaterial).overlay(shape.fill(ink.surface.opacity(0.92)))}
        }
        .overlay(shape.strokeBorder(ink.border.opacity(ink.strong ? 1 : 0.55)))
    }
}

private final class PillHost:NSHostingView<VoicePill> {
    override func acceptsFirstMouse(for event:NSEvent?)->Bool {true}
}

final class VoicePanel:NSPanel {
    override var canBecomeKey:Bool {false}
    override var canBecomeMain:Bool {false}
    private var host:NSHostingView<VoicePill>?
    private var screenID:NSScreen?
    private var ticker:Timer?
    // The display that showed the answer, when known. Otherwise the pointer's.
    var preferredScreen:NSScreen?
    init() {
        super.init(contentRect:.zero,styleMask:[.nonactivatingPanel,.borderless],backing:.buffered,defer:false)
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary,.stationary,.ignoresCycle]
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        animationBehavior = .none
        title = "Skydive Voice playback"
    }
    func update(_ prefs:Preferences,_ display:Display,_ speech:Speech) {
        guard prefs.pill, speech.playing else {
            ticker?.invalidate();ticker = nil
            if isVisible {orderOut(nil)}
            contentView = nil
            host = nil
            screenID = nil
            return
        }
        if host == nil {
            let view = PillHost(rootView:VoicePill(prefs:prefs,display:display))
            host = view
            contentView = view
            screenID = preferredScreen.flatMap {NSScreen.screens.contains($0) ? $0 : nil}
                ?? NSScreen.screens.first {$0.frame.contains(NSEvent.mouseLocation)} ?? NSScreen.main
        }
        if let screen = screenID, !NSScreen.screens.contains(screen) {screenID = NSScreen.main}
        if let frame = screenID?.visibleFrame, let size = host?.fittingSize {
            setFrame(NSRect(origin:prefs.placement.origin(size:size,in:frame),size:size),display:true)
        }
        if !isVisible {orderFrontRegardless()}
        if ticker == nil {
            let timer = Timer(timeInterval:0.12,repeats:true) { [weak display,weak speech] _ in
                guard let display,let speech,!speech.paused else {return}
                display.progress = speech.progress
            }
            RunLoop.main.add(timer,forMode:.common)
            ticker = timer
        }
    }
}


enum VoiceIcon {
    static let outline = bubble(filled:false)
    static let filled = bubble(filled:true)

    private static func bubble(filled:Bool)->NSImage {
        let image = NSImage(size:NSSize(width:21,height:18),flipped:false) { _ in
            let path = NSBezierPath()
            path.move(to:.init(x:4,y:1))
            path.line(to:.init(x:5.1,y:4.2))
            path.curve(to:.init(x:1.5,y:10),controlPoint1:.init(x:2.8,y:5.6),controlPoint2:.init(x:1.5,y:7.4))
            path.curve(to:.init(x:10.5,y:17),controlPoint1:.init(x:1.5,y:14.1),controlPoint2:.init(x:5.3,y:17))
            path.curve(to:.init(x:19.5,y:10),controlPoint1:.init(x:15.7,y:17),controlPoint2:.init(x:19.5,y:14.1))
            path.curve(to:.init(x:8.5,y:3.1),controlPoint1:.init(x:19.5,y:5.2),controlPoint2:.init(x:14.1,y:2.2))
            path.close()
            path.lineWidth = 1.4
            path.lineJoinStyle = .round
            NSColor.black.set()
            path.stroke()
            if filled {path.fill()}
            let ctx = NSGraphicsContext.current!.cgContext
            ctx.saveGState()
            if filled {ctx.setBlendMode(.clear)}
            for (i,height) in [2.5,5.5,9,5.5,2.5].enumerated() {
                let rect = CGRect(x:4.75+CGFloat(i)*2.5,y:10-height/2,width:1.5,height:height)
                NSBezierPath(roundedRect:rect,xRadius:0.75,yRadius:0.75).fill()
            }
            ctx.restoreGState()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Skydive Voice"
        return image
    }
}

