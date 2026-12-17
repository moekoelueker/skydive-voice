import SwiftUI
import AppKit

enum VoiceAppearance:String,CaseIterable {
    case light = "Light", dark = "Dark", system = "System"
    var symbol:String {
        switch self {
        case .light: return "sun.max"
        case .dark: return "moon"
        case .system: return "circle.lefthalf.filled"
        }
    }
    @MainActor func apply() {
        switch self {
        case .light: NSApp.appearance = NSAppearance(named:.aqua)
        case .dark: NSApp.appearance = NSAppearance(named:.darkAqua)
        case .system: NSApp.appearance = nil
        }
    }
}

struct Ink {
    let dark:Bool
    let strong:Bool
    init(_ scheme:ColorScheme, _ contrast:ColorSchemeContrast) {
        dark = scheme == .dark
        strong = contrast == .increased
    }
    private func pair(_ light:Int,_ night:Int)->Color {
        let n = dark ? night : light
        return Color(.sRGB,red:Double(n>>16)/255,green:Double(n>>8 & 255)/255,blue:Double(n & 255)/255)
    }
    var canvas:Color {pair(0xf3f6f6,0x151a1c)}
    var surface:Color {pair(0xffffff,0x202729)}
    var ink:Color {strong ? pair(0x000000,0xffffff) : pair(0x12282d,0xf4f8f7)}
    var detail:Color {strong ? ink : pair(0x46595e,0xcdd8da)}
    var accent:Color {pair(0x075e57,0x72dfcd)}
    var onAccent:Color {pair(0xffffff,0x0b2927)}
    var well:Color {pair(0xe6ebeb,0x323c3f)}
    var border:Color {strong ? ink : pair(0x698081,0x95a8a9)}
    var line:Color {strong ? border : pair(0xd4dddd,0x414d50)}
    var warning:Color {pair(0xa63b1b,0xffae90)}
}

enum ReplyMode:String {
    case off = "Monitoring off", manual = "Manual playback", automatic = "Automatic replies on"
}
enum Recovery:String {
    case permission = "Screen Recording needed"
    case output = "Check your audio output"
    case voice = "Voice unavailable"
}
enum NextAction:String {
    case tryAuto = "Try again"
    case start = "Start automatic replies…", manual = "Switch to manual", access = "Open System Settings", retry = "Retry voice"
    case approve = "Speak here"
    case allowMic = "Allow anyway for this session"
}
struct ServiceState:Equatable {
    var mode:ReplyMode = .off
    var failure:Recovery?
    var detail = ""
    var failedAutomaticStart = false
    // Waiting for Skydive to open (automatic replies arm by themselves then).
    // `hint` replaces the explanation. `askOutput` names an output that needs
    // a one-click OK before automatic speech.
    var waiting = false
    var hint = ""
    var askOutput = ""
    // The UID of that output, so the click approves exactly the output it named.
    var askOutputUID = ""
    // Another app is using the mic: automatic speech is paused. micAlways
    // means the app is known, so it can be allowed permanently.
    var micApp = ""
    var micAlways = false
    // That app's bundle identifier, so "Always allow" allows exactly the app it named.
    var micBundle = ""
    var label:String {
        if let failure {return failure.rawValue}
        if waiting {return "Waiting for Skydive"}
        if !micApp.isEmpty {return "Automatic speech paused"}
        if mode == .manual && !askOutput.isEmpty {return "Waiting for your OK"}
        return mode.rawValue
    }
    var actionTitle:String {action.rawValue}
    var action:NextAction {
        switch failure {
        case .permission: return .access
        case .output: return failedAutomaticStart ? .tryAuto : .retry
        case .voice: return .retry
        case nil:
            if !micApp.isEmpty {return .allowMic}
            if mode == .manual && !askOutput.isEmpty {return .approve}
            return mode == .automatic ? .manual : .start
        }
    }
    var canDisable:Bool {mode != .off}
    var explanation:String {
        if failure == .permission {return "Allow access, then reopen Skydive Voice."}
        if failure == .output {return "Select a working output, then retry."}
        if failure == .voice {return detail}
        if !micApp.isEmpty {return "\(micApp) is using the microphone."}
        if !hint.isEmpty {return hint}
        if mode == .off {return "Only marked answers are read aloud."}
        return detail
    }
}

struct CapsuleAction:ButtonStyle {
    let ink:Ink
    var primary = false
    /// The small capsule of the Settings footer's update button: 28 pt high, 13 pt text.
    var compact = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration:Configuration)->some View {
        configuration.label
            .font(.system(size:compact ? 13 : 14,weight:.semibold)).foregroundStyle(primary ? ink.onAccent : ink.ink)
            .padding(.horizontal,compact ? 12 : 15).frame(minHeight:compact ? 28 : 36)
            .background(Capsule().fill(primary ? ink.accent : ink.surface))
            .overlay(Capsule(style:.circular).strokeBorder(primary ? Color.clear : ink.border.opacity(ink.strong ? 1 : 0.7)))
            .opacity(!enabled ? 0.5 : configuration.isPressed ? 0.7 : 1)
            .contentShape(Capsule())
    }
}


extension VoiceIssue {
    static let allFailures = [VoiceIssue.missing,.signature,.timeout,.malformed,.stopped,.failed].map(\.rawValue)
}

extension EnvironmentValues {
    @Entry var voiceHighContrast = false
    @Entry var voiceSolid = false
}

struct VoiceSwitch:ToggleStyle {
    let ink:Ink
    func makeBody(configuration:Configuration)->some View {
        Button {configuration.isOn.toggle()} label:{
            ZStack(alignment:configuration.isOn ? .trailing : .leading) {
                Capsule().fill(configuration.isOn ? ink.accent : ink.well)
                    .overlay(Capsule(style:.circular).strokeBorder(configuration.isOn ? .clear : ink.border))
                    .frame(width:48,height:26)
                Circle().fill(configuration.isOn ? ink.onAccent : ink.detail).frame(width:20,height:20).padding(3)
            }.frame(height:40).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityRepresentation {
            Toggle(isOn:configuration.$isOn) {configuration.label}.toggleStyle(.switch)
        }
    }
}

// Native Slider owns focus, drag tracking, keyboard access and VoiceOver.
// Preserve a distinct thumb even when macOS de-emphasizes an inactive window.
struct SpeedTrack:View {
    let speed:Double
    let ink:Ink
    var body:some View {
        GeometryReader { proxy in
            let range = VoiceStyle.speeds
            let part = (speed - range.lowerBound)/(range.upperBound - range.lowerBound)
            let thumb:CGFloat = 19
            let x = max(0,proxy.size.width-thumb)*part
            ZStack(alignment:.leading) {
                Capsule().fill(ink.well).frame(height:6)
                    .overlay(Capsule(style:.circular).strokeBorder(ink.border))
                Capsule().fill(ink.accent).frame(width:x + thumb/2,height:6)
                Circle().fill(ink.surface).frame(width:thumb,height:thumb)
                    .overlay(Circle().strokeBorder(ink.accent,lineWidth:3))
                    .offset(x:x)
            }.frame(maxHeight:.infinity).background(ink.surface)
        }.allowsHitTesting(false).accessibilityHidden(true)
    }
}

