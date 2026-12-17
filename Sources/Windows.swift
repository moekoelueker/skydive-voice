import AppKit
import Security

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
            // The app delegate's quit(): an explicit Quit is never held back by an update (U11).
            item("Quit Skydive Voice","quit","q")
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
    // Used only for copies of a version before the instance lock, which do not hold it.
    static func copyToYieldTo(me:Copy,others:[Copy])->Copy? {
        others.filter {!$0.terminated && $0.pid != me.pid && ($0.launched < me.launched || ($0.launched == me.launched && $0.pid < me.pid))}
            .min {($0.launched,$0.pid) < ($1.launched,$1.pid)}
    }

    /// Where a copy runs. One on a disk image or a path macOS translocated is transient: it
    /// exists only to be moved to Applications.
    enum Place:Equatable { case applications, other, transient }
    static func place(_ url:URL?)->Place {
        guard let url else {return .other}
        if AppLocation.translocated(url) || url.path.hasPrefix("/Volumes/") || AppLocation.readOnly(url) {return .transient}
        let folder = url.deletingLastPathComponent().standardizedFileURL.path
        let home = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").standardizedFileURL.path
        return folder == "/Applications" || folder == home ? .applications : .other
    }

    /// What a new copy does about the copy that holds the instance lock (nil: none does).
    /// It steps aside only for this very app, signed the same way and not quitting; an installed
    /// copy never steps aside for one on a disk image or translocated, it asks that one to quit
    /// (Neon 3 #1).
    enum Decision:Equatable { case run, yield, askToQuit }
    static func decide(me:Place,holder:(place:Place,sameSigner:Bool,quitting:Bool)?)->Decision {
        guard let holder, holder.sameSigner, !holder.quitting else {return .run}
        if me == .applications && holder.place == .transient {return .askToQuit}
        return .yield
    }

    /// The instance lock: an exclusive flock(2) on ~/Library/Caches/<bundle id>/instance.lock, so
    /// rehearsal builds have their own. Not the temporary folder: macOS deletes files there that
    /// were not touched for days, and a second copy would then lock a new file (Opus N3). The kernel drops it when the
    /// process ends, however it ends. The file says who holds it and whether that copy is
    /// quitting: a copy still tearing down (an update or Move to Applications relaunch) is waited
    /// for, never yielded to, so the new copy is never the one that quits (Neon 3 #1).
    final class Lock {
        let fd:Int32
        init?(path:String) {
            fd = open(path,O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW,0o600)
            guard fd >= 0 else {return nil}
        }
        func tryLock()->Bool {flock(fd,LOCK_EX | LOCK_NB) == 0}
        /// The holder writes its pid and state; only the holder ever writes.
        func stamp(_ pid:pid_t,quitting:Bool) {
            let text = "\(pid) \(quitting ? "quitting" : "running")\n"
            _ = ftruncate(fd,0)
            _ = text.withCString {pwrite(fd,$0,strlen($0),0)}
        }
        func holder()->(pid:pid_t,quitting:Bool)? {
            var buffer = [UInt8](repeating:0,count:64)
            let count = pread(fd,&buffer,buffer.count,0)
            guard count > 0 else {return nil}
            let parts = String(decoding:buffer.prefix(count),as:UTF8.self).split(whereSeparator:\.isWhitespace)
            guard parts.count >= 2, let pid = pid_t(parts[0]), pid > 0 else {return nil}
            return (pid,parts[1] == "quitting")
        }
        func close() {_ = Darwin.close(fd)}
    }

    /// Takes the lock, retrying for `wait` seconds, or for `quittingWait` while the holder says
    /// it is quitting. False when another copy kept it.
    static func acquire(_ lock:Lock,wait:Double = 2,quittingWait:Double = 20,
                        sleep:(Double)->Void = {Thread.sleep(forTimeInterval:$0)},
                        clock:()->Double = {ProcessInfo.processInfo.systemUptime})->Bool {
        let start = clock()
        while true {
            if lock.tryLock() {return true}
            let limit = lock.holder()?.quitting == true ? quittingWait : wait
            if clock() - start >= limit {return false}
            sleep(0.05)
        }
    }

    /// This user's Caches folder.
    static var defaultCaches:URL {
        FileManager.default.urls(for:.cachesDirectory,in:.userDomainMask).first
            ?? URL(fileURLWithPath:NSHomeDirectory()).appendingPathComponent("Library/Caches",isDirectory:true)
    }
    /// The lock file's path, its folder created private to this user; nil when that fails.
    static func lockPath(id:String,caches:URL = defaultCaches)->String? {
        let folder = caches.appendingPathComponent(id,isDirectory:true)
        do {
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        } catch {return nil}
        return folder.appendingPathComponent("instance.lock").path
    }

    private static var held:Lock?
    /// applicationWillTerminate: the lock stays held until the process ends, but a copy opened
    /// meanwhile waits for this one instead of stepping aside for it.
    static func quitting() {held?.stamp(getpid(),quitting:true)}

    /// This process runs the app, unless another copy does: then that copy comes forward and this
    /// one exits. Returns true when this process should exit.
    static func yieldToRunningCopy()->Bool {
        guard let id = Bundle.main.bundleIdentifier else {return false}
        let me = ProcessInfo.processInfo.processIdentifier
        let mine = place(Bundle.main.bundleURL)
        guard let path = lockPath(id:id), let lock = Lock(path:path) else {return yieldToEarlierVersion(id:id,me:me,place:mine)}
        if acquire(lock) {
            lock.stamp(me,quitting:false)
            held = lock
            // A copy of a version before the lock does not hold it: the process list decides.
            return yieldToEarlierVersion(id:id,me:me,place:mine)
        }
        let stamp = lock.holder()
        let running = stamp.flatMap {NSRunningApplication(processIdentifier:$0.pid)}
            .flatMap {$0.bundleIdentifier == id && !$0.isTerminated ? $0 : nil}
        switch decide(me:mine,holder:running.map {(place($0.bundleURL),sameSigner($0.processIdentifier),stamp?.quitting == true)}) {
        case .yield:
            lock.close()
            bringForward(running!)
            return true
        case .askToQuit:
            // The disk image's copy waits in its Move step: it quits, and this copy runs.
            running!.terminate()
            if acquire(lock,wait:5) {lock.stamp(me,quitting:false);held = lock} else {lock.close()}
            return false
        case .run:
            lock.close()
            return false
        }
    }

    /// Copies from before the instance lock: the oldest still running wins, after a copy on its
    /// way out had two seconds to go, and only under the same rules as a lock holder.
    private static func yieldToEarlierVersion(id:String,me:pid_t,place mine:Place)->Bool {
        func copy(_ app:NSRunningApplication)->Copy {
            // A launch date not known yet counts the same for every copy, so two such copies
            // agree by pid and never both step aside (Neon P1b-5).
            Copy(pid:app.processIdentifier,launched:app.launchDate ?? .distantFuture,terminated:app.isTerminated)
        }
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier:id)
        let myCopy = Copy(pid:me,launched:NSRunningApplication.current.launchDate ?? .distantFuture,terminated:false)
        guard let chosen = copyToYieldTo(me:myCopy,others:apps.map(copy)),
              let other = apps.first(where:{$0.processIdentifier == chosen.pid}) else {return false}
        for _ in 0..<40 where !other.isTerminated && kill(other.processIdentifier,0) == 0 {Thread.sleep(forTimeInterval:0.05)}
        guard !other.isTerminated, kill(other.processIdentifier,0) == 0,
              decide(me:mine,holder:(place(other.bundleURL),sameSigner(other.processIdentifier),false)) == .yield else {return false}
        bringForward(other)
        return true
    }

    /// The running process is this app, signed the same way (its designated requirement).
    static func sameSigner(_ pid:pid_t)->Bool {
        var me:SecCode?, mine:SecStaticCode?, requirement:SecRequirement?, guest:SecCode?
        let attributes = [kSecGuestAttributePid as String:NSNumber(value:pid)] as CFDictionary
        guard SecCodeCopySelf([],&me) == errSecSuccess, let me,
              SecCodeCopyStaticCode(me,[],&mine) == errSecSuccess, let mine,
              SecCodeCopyDesignatedRequirement(mine,[],&requirement) == errSecSuccess, let requirement,
              SecCodeCopyGuestWithAttributes(nil,attributes,[],&guest) == errSecSuccess, let guest else {return false}
        return SecCodeCheckValidity(guest,[],requirement) == errSecSuccess
    }

    private static func bringForward(_ other:NSRunningApplication) {
        if let url = other.bundleURL {
            // Opening the running copy's own bundle sends it a reopen event, which
            // continues an unfinished Setup Guide, or shows its Settings window.
            let done = DispatchSemaphore(value:0)
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            NSWorkspace.shared.openApplication(at:url,configuration:configuration) {_,_ in done.signal()}
            _ = done.wait(timeout:.now()+2)
        } else {
            other.activate()
        }
    }
}
