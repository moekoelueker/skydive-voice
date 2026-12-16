import AppKit
import Carbon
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
        guard !flags.intersection([.control,.option,.command]).isEmpty else {return nil}
        let special:[Int:String] = [kVK_LeftArrow:"←",kVK_RightArrow:"→",kVK_UpArrow:"↑",kVK_DownArrow:"↓",kVK_Space:"Space"]
        guard let key = special[Int(event.keyCode)] ?? event.characters(byApplyingModifiers:[])?.uppercased(),
              !key.isEmpty, key.rangeOfCharacter(from:.controlCharacters) == nil else {return nil}
        code = UInt32(event.keyCode)
        name = ""
        modifiers = 0
        for (flag,bit,glyph) in [(NSEvent.ModifierFlags.control,controlKey,"⌃"),(.option,optionKey,"⌥"),(.shift,shiftKey,"⇧"),(.command,cmdKey,"⌘")] where flags.contains(flag) {
            name += glyph
            modifiers |= UInt32(bit)
        }
        name += key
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
            if owner.recording != nil {owner.problem = "Already assigned to \(action.title)."}
            else {owner.perform(action)}
            return noErr
        },1,&type,Unmanaged.passUnretained(self).toOpaque(),&handler) == noErr else {
            problem = "Shortcuts unavailable. Use the menu bar."
            return
        }
        let saved = Self.saved(in:defaults)
        for action in VoiceAction.allCases {
            if let chord = saved[action.id] {assign(chord,to:action,save:false)}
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
            guard !keys.values.contains(chord), chord.modifiers != 0,
                  !(chord.code == kVK_Space && chord.modifiers == controlKey),
                  !(chord.code == kVK_ANSI_D && chord.modifiers == cmdKey),
                  let ref = register(chord,action) else {
                problem = "\(chord.name) is unavailable. Choose a different shortcut."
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
            if event.keyCode == kVK_Escape {self.cancel()}
            else if event.keyCode == kVK_Delete {self.assign(nil,to:action)}
            else if let chord = Chord(event) {self.assign(chord,to:action)}
            else {self.problem = "Include Control, Option or Command."}
            return nil
        }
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

