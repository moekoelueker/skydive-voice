import AppKit

// Windows in a menu bar app.
//
// While History or Settings is open the app becomes a regular app: Dock icon,
// Command-Tab, and a real menu bar with Edit and Window menus. That is how Mac
// apps with a browsing window behave, it makes the window easy to find again,
// and every standard shortcut (Command-C, V, A, Z, F, W, M, Q) goes through the
// normal responder chain instead of custom key handling. A hidden menu in an
// accessory app would make the shortcuts work but leave the window impossible
// to reach with Command-Tab. When the last such window closes the app returns
// to the menu bar only.
@MainActor
enum AppWindows {
    private static var windows:[NSWindow] = []
    private static var observers:[NSObjectProtocol] = []

    static func present(_ window:NSWindow) {
        installMenu()
        if !windows.contains(where:{$0 === window}) {
            windows.append(window)
            observers.append(NotificationCenter.default.addObserver(forName:NSWindow.willCloseNotification,object:window,queue:.main) { _ in
                DispatchQueue.main.async {MainActor.assumeIsolated {update()}}
            })
        }
        if NSApp.activationPolicy() != .regular {NSApp.setActivationPolicy(.regular)}
        if window.isMiniaturized {window.deminiaturize(nil)}
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }
    static func update() {
        let open = windows.contains {$0.isVisible || $0.isMiniaturized}
        if !open && NSApp.activationPolicy() == .regular {NSApp.setActivationPolicy(.accessory)}
    }

    private static func installMenu() {
        guard NSApp.mainMenu == nil else {return}
        let main = NSMenu()
        func menu(_ title:String,_ items:[NSMenuItem])->NSMenu {
            let item = NSMenuItem(title:title,action:nil,keyEquivalent:"")
            let sub = NSMenu(title:title)
            items.forEach(sub.addItem)
            item.submenu = sub
            main.addItem(item)
            return sub
        }
        func item(_ title:String,_ action:String?,_ key:String = "",_ mods:NSEvent.ModifierFlags = .command)->NSMenuItem {
            let item = NSMenuItem(title:title,action:action.map {Selector($0)},keyEquivalent:key)
            item.keyEquivalentModifierMask = mods
            return item
        }
        _ = menu("Skydive Voice",[
            item("Settings…","openPreferences",","),
            item("History…","openHistory","y"),
            .separator(),
            item("Hide Skydive Voice","hide:","h"),
            item("Hide Others","hideOtherApplications:","h",[.command,.option]),
            item("Show All","unhideAllApplications:"),
            .separator(),
            item("Quit Skydive Voice","terminate:","q")
        ])
        _ = menu("File",[item("Close","performClose:","w")])
        _ = menu("Edit",[
            item("Undo","undo:","z"),
            item("Redo","redo:","z",[.command,.shift]),
            .separator(),
            item("Cut","cut:","x"),
            item("Copy","copy:","c"),
            item("Paste","paste:","v"),
            item("Select All","selectAll:","a"),
            .separator(),
            item("Find…","focusSearchField:","f")
        ])
        let window = menu("Window",[
            item("Minimize","performMiniaturize:","m"),
            item("Zoom","performZoom:"),
            .separator(),
            item("Bring All to Front","arrangeInFront:")
        ])
        NSApp.mainMenu = main
        NSApp.windowsMenu = window
    }
}

enum SingleInstance {
    struct Copy:Equatable {
        let pid:pid_t
        let launched:Date
        let terminated:Bool
    }
    // Only an older copy that is still running wins. Two copies started at the same
    // moment (a login item and a double-click) agree on one of them instead of both
    // quitting, and a copy on its way out (an update relaunch) never makes the new one quit.
    static func copyToYieldTo(me:Copy,others:[Copy])->Copy? {
        others.filter {!$0.terminated && $0.pid != me.pid && ($0.launched < me.launched || ($0.launched == me.launched && $0.pid < me.pid))}
            .min {($0.launched,$0.pid) < ($1.launched,$1.pid)}
    }
    // Another copy with this bundle id (for example one in a disk image and
    // one in Applications) is already running: bring it forward and step aside.
    // Returns true when this process should exit.
    static func yieldToRunningCopy()->Bool {
        guard let id = Bundle.main.bundleIdentifier else {return false}
        let me = ProcessInfo.processInfo.processIdentifier
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier:id)
        func copy(_ app:NSRunningApplication)->Copy {
            // A launch date not known yet counts the same for every copy, so two such copies
            // agree by pid and never both step aside (Neon P1b-5).
            Copy(pid:app.processIdentifier,launched:app.launchDate ?? .distantFuture,terminated:app.isTerminated)
        }
        let mine = Copy(pid:me,launched:NSRunningApplication.current.launchDate ?? .distantFuture,terminated:false)
        guard let chosen = copyToYieldTo(me:mine,others:apps.map(copy)),
              let other = apps.first(where:{$0.processIdentifier == chosen.pid}) else {return false}
        if let url = other.bundleURL {
            // Opening the running copy's own bundle sends it a reopen event,
            // which shows its Settings window.
            let done = DispatchSemaphore(value:0)
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            NSWorkspace.shared.openApplication(at:url,configuration:configuration) {_,_ in done.signal()}
            _ = done.wait(timeout:.now()+2)
        } else {
            other.activate()
        }
        return true
    }
}
