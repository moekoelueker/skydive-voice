import AppKit
import Carbon
import Combine
import SwiftUI

enum VoiceAction:Int, CaseIterable, Identifiable {
    case stop = 1, pause, back, forward, slower, faster, replay, settings
    var id:Int {rawValue}
    var title:String {
        switch self {
        case .stop: return "Stop speaking"
        case .pause: return "Play or pause"
        case .back: return "Skip backward"
        case .forward: return "Skip forward"
        case .slower: return "Decrease speed"
        case .faster: return "Increase speed"
        case .replay: return "Replay last answer"
        case .settings: return "Open Settings"
        }
    }
    var symbol:String {
        switch self {
        case .stop: return "stop.fill"
        case .pause: return "playpause.fill"
        case .back: return "gobackward"
        case .forward: return "goforward"
        case .slower: return "minus"
        case .faster: return "plus"
        case .replay: return "arrow.counterclockwise"
        case .settings: return "gearshape"
        }
    }
}

struct Chord:Codable,Equatable {
    var code:UInt32
    var modifiers:UInt32
    var name:String
    static let stop = Chord(code:UInt32(kVK_ANSI_Period),modifiers:UInt32(controlKey|optionKey),name:"⌃⌥.")
    static func ==(a:Chord,b:Chord)->Bool {a.code == b.code && a.modifiers == b.modifiers}
    init(code:UInt32,modifiers:UInt32,name:String) {
        self.code = code; self.modifiers = modifiers; self.name = name
    }
    init?(_ event:NSEvent) {
        let flags = event.modifierFlags
        guard !flags.intersection([.control,.option,.command]).isEmpty,
              let key = Self.keyName(Int(event.keyCode)) ?? Self.typed(event) else {return nil}
        code = UInt32(event.keyCode)
        modifiers = 0
        for (flag,bit) in [(NSEvent.ModifierFlags.control,controlKey),(.option,optionKey),(.shift,shiftKey),(.command,cmdKey)] where flags.contains(flag) {
            modifiers |= UInt32(bit)
        }
        name = Self.glyphs(modifiers) + key
    }

    /// What Settings shows: the modifiers, then the key as the current keyboard layout names it,
    /// so a shortcut recorded on one layout reads right on another (the hotkey is the physical key).
    var display:String {
        Self.glyphs(modifiers) + (Self.keyName(Int(code)) ?? Self.layoutName(Int(code)) ?? String(name.drop {"⌃⌥⇧⌘".contains($0)}))
    }
    static func glyphs(_ modifiers:UInt32)->String {
        [(controlKey,"⌃"),(optionKey,"⌥"),(shiftKey,"⇧"),(cmdKey,"⌘")].filter {modifiers & UInt32($0.0) != 0}.map(\.1).joined()
    }

    /// Keys whose typed character is invisible or a private-use glyph (arrows, function keys,
    /// Delete): named by symbol, the same on every layout. Nil for a key the layout names.
    static func keyName(_ code:Int)->String? {
        let special:[Int:String] = [
            kVK_LeftArrow:"←",kVK_RightArrow:"→",kVK_UpArrow:"↑",kVK_DownArrow:"↓",kVK_Space:"Space",
            kVK_Return:"↩",kVK_ANSI_KeypadEnter:"⌤",kVK_Tab:"⇥",kVK_Delete:"⌫",kVK_ForwardDelete:"⌦",
            kVK_Home:"↖",kVK_End:"↘",kVK_PageUp:"⇞",kVK_PageDown:"⇟",kVK_Escape:"⎋",
            kVK_F1:"F1",kVK_F2:"F2",kVK_F3:"F3",kVK_F4:"F4",kVK_F5:"F5",kVK_F6:"F6",kVK_F7:"F7",kVK_F8:"F8",
            kVK_F9:"F9",kVK_F10:"F10",kVK_F11:"F11",kVK_F12:"F12",kVK_F13:"F13",kVK_F14:"F14",kVK_F15:"F15",
            kVK_F16:"F16",kVK_F17:"F17",kVK_F18:"F18",kVK_F19:"F19",kVK_F20:"F20",
        ]
        return special[code]
    }
    /// The key's character in the current keyboard layout without modifiers (UCKeyTranslate), so
    /// Option or Command never change it and a non-US layout shows its own letter.
    static func layoutName(_ code:Int)->String? {
        for source in [TISCopyCurrentKeyboardLayoutInputSource(),TISCopyCurrentASCIICapableKeyboardLayoutInputSource()] {
            guard let source = source?.takeRetainedValue(),
                  let raw = TISGetInputSourceProperty(source,kTISPropertyUnicodeKeyLayoutData) else {continue}
            let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
            let typed:String? = data.withUnsafeBytes { bytes in
                guard let layout = bytes.baseAddress?.assumingMemoryBound(to:UCKeyboardLayout.self) else {return nil}
                var dead:UInt32 = 0
                var chars = [UniChar](repeating:0,count:4)
                var length = 0
                let status = UCKeyTranslate(layout,UInt16(code),UInt16(kUCKeyActionDisplay),0,UInt32(LMGetKbdType()),
                                            OptionBits(kUCKeyTranslateNoDeadKeysBit),&dead,chars.count,&length,&chars)
                guard status == noErr, length > 0 else {return nil}
                return String(utf16CodeUnits:chars,count:length)
            }
            if let typed = visible(typed) {return typed}
        }
        return nil
    }
    private static func typed(_ event:NSEvent)->String? {
        layoutName(Int(event.keyCode)) ?? visible(event.characters(byApplyingModifiers:[]))
    }
    /// Upper case, and nil for control characters and private-use glyphs (they draw as boxes).
    private static func visible(_ text:String?)->String? {
        guard let text = text?.trimmingCharacters(in:.whitespacesAndNewlines).uppercased(), !text.isEmpty,
              text.rangeOfCharacter(from:.controlCharacters) == nil,
              !text.unicodeScalars.contains(where:{(0xE000...0xF8FF).contains($0.value)}) else {return nil}
        return text
    }

    /// Why a chord cannot be a global shortcut, or nil. A global hotkey takes the keys away from
    /// every app, so Command alone (or with Shift) is refused: it would break Save, Print or Copy
    /// everywhere (Neon 3 #3). macOS's own chords (input sources, Spotlight's neighbours, the
    /// emoji picker, Lock Screen, Mission Control's arrows, Force Quit) are refused too.
    static func refusal(_ chord:Chord)->String? {
        let m = chord.modifiers, c = Int(chord.code)
        guard m & UInt32(controlKey | optionKey) != 0 else {
            return "Add ⌃ Control or ⌥ Option. Command alone would take \(chord.display) away from other apps."
        }
        let ctrl = UInt32(controlKey), opt = UInt32(optionKey), cmd = UInt32(cmdKey)
        let reserved:[(Int,UInt32)] = [
            (kVK_Space,ctrl),(kVK_Space,ctrl | opt),(kVK_Space,ctrl | cmd),(kVK_Space,opt | cmd),
            (kVK_ANSI_Q,ctrl | cmd),(kVK_ANSI_F,ctrl | cmd),(kVK_Escape,opt | cmd),
            (kVK_LeftArrow,ctrl),(kVK_RightArrow,ctrl),(kVK_UpArrow,ctrl),(kVK_DownArrow,ctrl),
        ]
        if reserved.contains(where:{$0.0 == c && $0.1 == m}) || c == kVK_Escape {
            return "\(chord.display) belongs to macOS. Choose a different shortcut."
        }
        return nil
    }
}

final class Shortcuts:ObservableObject {
    @Published private(set) var keys:[Int:Chord] = [:]
    @Published var recording:VoiceAction?
    @Published var problem = ""
    private var registrations:[Int:EventHotKeyRef] = [:]
    private var monitor:Any?
    private var handler:EventHandlerRef?
    private let defaults:UserDefaults
    var perform:(VoiceAction)->Void = {_ in}
    init(defaults:UserDefaults = .standard) {self.defaults = defaults}
    static func saved(in defaults:UserDefaults)->[Int:Chord] {
        defaults.data(forKey:"shortcuts").flatMap { try? JSONDecoder().decode([Int:Chord].self,from:$0) } ?? [VoiceAction.stop.id:Chord.stop]
    }
    func install() {
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        guard InstallEventHandler(GetApplicationEventTarget(),{ _, event, context in
            var key = EventHotKeyID()
            guard let context,let event, GetEventParameter(event,EventParamName(kEventParamDirectObject),
                  EventParamType(typeEventHotKeyID),nil,MemoryLayout<EventHotKeyID>.size,nil,&key) == noErr,
                  key.signature == 0x53564F43, let action = VoiceAction(rawValue:Int(key.id)) else {return OSStatus(eventNotHandledErr)}
            let owner = Unmanaged<Shortcuts>.fromOpaque(context).takeUnretainedValue()
            // Recording: the action's own shortcut keeps it; another action's is taken.
            if let recording = owner.recording {
                if recording == action {owner.cancel()} else {owner.problem = "Already assigned to \(action.title)."}
            } else {owner.perform(action)}
            return noErr
        },1,&type,Unmanaged.passUnretained(self).toOpaque(),&handler) == noErr else {
            problem = "Shortcuts unavailable. Use the menu bar."
            return
        }
        let saved = Self.saved(in:defaults)
        var dropped:[String] = []
        for action in VoiceAction.allCases {
            guard let chord = saved[action.id] else {continue}
            // An earlier version allowed Command alone (for example ⌘S): it took the keys away
            // from every app, so it is not registered again and Settings says why.
            if Chord.refusal(chord) != nil {dropped.append(chord.display);continue}
            assign(chord,to:action,save:false)
        }
        if !dropped.isEmpty {
            defaults.set(try? JSONEncoder().encode(keys),forKey:"shortcuts")
            problem = Self.droppedMessage(dropped)
        }
    }
    private func register(_ chord:Chord,_ action:VoiceAction) -> EventHotKeyRef? {
        var ref:EventHotKeyRef?
        let id = EventHotKeyID(signature:0x53564F43,id:UInt32(action.id))
        guard handler != nil, RegisterEventHotKey(chord.code,chord.modifiers,id,GetApplicationEventTarget(),0,&ref) == noErr else {return nil}
        return ref
    }
    func assign(_ chord:Chord?,to action:VoiceAction,save:Bool = true) {
        if save {problem = ""}
        guard keys[action.id] != chord else {cancel();return}
        var replacement:EventHotKeyRef?
        if let chord {
            if let refusal = Chord.refusal(chord) {problem = refusal;return}
            if let other = keys.first(where:{$0.value == chord && $0.key != action.id}).flatMap({VoiceAction(rawValue:$0.key)}) {
                problem = "Already assigned to \(other.title)."
                return
            }
            guard let ref = register(chord,action) else {
                problem = "\(chord.display) is unavailable. Choose a different shortcut."
                return
            }
            replacement = ref
        }
        if let old = registrations[action.id] {UnregisterEventHotKey(old)}
        registrations[action.id] = replacement
        keys[action.id] = chord
        if save {defaults.set(try? JSONEncoder().encode(keys),forKey:"shortcuts")}
        cancel()
    }
    func record(_ action:VoiceAction) {
        let previous = recording
        cancel()
        problem = ""
        guard action != previous else {return}
        recording = action
        // Only events sent to this app while the shortcut editor is active.
        monitor = NSEvent.addLocalMonitorForEvents(matching:.keyDown) { [weak self] event in
            guard let self, self.recording == action, NSApp.keyWindow != nil else {return event}
            let plain = event.modifierFlags.intersection([.control,.option,.command,.shift]).isEmpty
            if event.keyCode == kVK_Escape && plain {self.cancel()}
            else if event.keyCode == kVK_Delete && plain {self.assign(nil,to:action)}
            else {self.press(Chord(event),for:action)}
            return nil
        }
    }
    /// A key pressed while recording `action`: a chord is assigned (or refused with a reason).
    func press(_ chord:Chord?,for action:VoiceAction) {
        if let chord {assign(chord,to:action)} else {problem = Self.hint}
    }
    static let hint = "Include ⌃ Control or ⌥ Option. Esc cancels, Delete clears."
    static func droppedMessage(_ names:[String])->String {
        "\(names.joined(separator:", ")) took keys away from other apps, so \(names.count == 1 ? "it was" : "they were") removed. Choose another with ⌃ Control or ⌥ Option."
    }
    func cancel() {
        if let monitor {NSEvent.removeMonitor(monitor)}
        monitor = nil
        recording = nil
    }
    deinit {
        if let monitor {NSEvent.removeMonitor(monitor)}
        for ref in registrations.values {UnregisterEventHotKey(ref)}
        if let handler {RemoveEventHandler(handler)}
    }
}


/// Calls `ended` once each time a shortcut recording ends (Escape, a new shortcut, Delete, or
/// Settings losing focus), on the next main-queue turn so `recording` already reads nil. An update
/// click that waited for the recording looks again at once instead of waiting for some later
/// event (Astra 5).
final class RecordingWatch {
    private var sink: AnyCancellable?
    init(_ keys: Shortcuts, ended: @escaping () -> Void) {
        var was = keys.recording != nil
        sink = keys.$recording.sink { value in
            let now = value != nil
            if was && !now { DispatchQueue.main.async(execute: ended) }
            was = now
        }
    }
}
