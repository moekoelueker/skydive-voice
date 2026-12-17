import CoreAudio
import Foundation

// Stable identity for an output. AudioDeviceID values change across reboots
// and reconnects; kAudioDevicePropertyDeviceUID does not.
enum OutputIdentity {
    static func uid(_ device:AudioDeviceID)->String? {string(device,kAudioDevicePropertyDeviceUID)}
    static func name(_ device:AudioDeviceID)->String? {string(device,kAudioObjectPropertyName)}
    private static func string(_ device:AudioDeviceID,_ selector:AudioObjectPropertySelector)->String? {
        guard device != 0 else {return nil}
        var address = AudioObjectPropertyAddress(mSelector:selector,mScope:kAudioObjectPropertyScopeGlobal,
                                                 mElement:kAudioObjectPropertyElementMain)
        var value:Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device,&address,0,nil,&size,&value) == noErr,
              let text = value?.takeRetainedValue() as String?, !text.isEmpty else {return nil}
        return text
    }
}

// Call guard. A call app capturing microphone input pauses automatic speech; which apps
// count is the caller's decision (CallApps, MicGuard.blocker). Event driven: Core Audio
// property listeners on the process list and on each process's IsRunningInput flag,
// installed only while live monitoring (or the Setup Guide's Try it) runs.
// The snapshot is complete when the list listener is installed, the last list read
// worked and every process has its listener and readable pid, bundle and input state.
// The caller trusts "no call" only from a complete snapshot or a fresh one-time read
// (ProcessAPI.entries), and reads afresh before it trusts an incomplete snapshot. A process whose
// input state cannot be read leaves the snapshot, so no stale "capturing" entry outlives a call.
// When nothing fresh can be read, a capturing entry it could read still counts, so one
// unreadable process never hides a known call; the caller repeats its check while
// automatic audio is queued or playing (AlwaysOn, INS-03).
// A list listener that could not be installed is tried again while the guard is active,
// with growing delays and then at the last delay for as long as it listens (Neon audio 6);
// a list or process that could not be read is tried again a few times (INS-03); a
// process that left the list leaves the snapshot with it, whether or not its listener
// was ever installed (INS-04).
final class InputActivity {
    struct Entry:Equatable {
        let object:AudioObjectID
        let pid:pid_t
        let bundle:String
        var capturing:Bool
    }
    /// The last published state, read under one lock so `complete` and `entries` always
    /// belong to the same snapshot.
    struct Snapshot:Equatable {
        let entries:[Entry]
        let complete:Bool
    }
    /// Core Audio's process objects. A seam so tests can make any call fail; the app
    /// always uses `coreAudio`. Nil from a read means it could not be read.
    struct ProcessAPI {
        var addListListener:(DispatchQueue,@escaping AudioObjectPropertyListenerBlock)->Bool
        var removeListListener:(DispatchQueue,@escaping AudioObjectPropertyListenerBlock)->Void
        var processes:()->[AudioObjectID]?
        var addInputListener:(AudioObjectID,DispatchQueue,@escaping AudioObjectPropertyListenerBlock)->Bool
        var removeInputListener:(AudioObjectID,DispatchQueue,@escaping AudioObjectPropertyListenerBlock)->Void
        var capturing:(AudioObjectID)->Bool?
        var pid:(AudioObjectID)->pid_t?
        /// Daemons and command-line tools have no bundle identifier: empty, not a failure.
        var bundle:(AudioObjectID)->String
    }
    // Whether a snapshot can be trusted to be complete.
    static func complete(installed:Bool,listRead:Bool,failures:Int)->Bool {installed && listRead && failures == 0}

    private let queue = DispatchQueue(label:"skydivevoice.input-activity",qos:.utility)
    private let api:ProcessAPI
    /// Waits before each new attempt after a failure; the attempts start over once a
    /// snapshot is complete. After the last one, the next process-list change tries again.
    private let retryDelays:[Double]
    /// After the growing delays, how often a list listener that could not be installed is tried
    /// again while the guard listens.
    private let keepTrying:Double
    private let lock = NSLock()
    private var snapshot:[Entry] = []
    private var table:[AudioObjectID:Entry] = [:]          // queue only
    private var listeners:[AudioObjectID:AudioObjectPropertyListenerBlock] = [:] // queue only
    private var listListener:AudioObjectPropertyListenerBlock? // queue only
    private var known = Set<AudioObjectID>()              // queue only: the last list read
    private var retry:DispatchWorkItem?                    // queue only
    private var attempts = 0                               // queue only
    private(set) var active = false
    private var listening = false             // guarded by lock: `active`, for the queue
    private var installed = false             // guarded by lock
    private var listRead = false              // guarded by lock
    private var failures = 0                  // guarded by lock
    private var failed = Set<AudioObjectID>() // queue only
    // Delivered on main after any change while active.
    var changed:()->Void = {}
    /// Nil while the listeners are not installed (stopped, starting, or the process
    /// object API refused them). `complete` is false when any part of the last snapshot
    /// could not be read.
    var state:Snapshot? {
        lock.withLock {
            installed ? Snapshot(entries:snapshot,complete:Self.complete(installed:installed,listRead:listRead,failures:failures)) : nil
        }
    }
    init(api:ProcessAPI = .coreAudio,retryDelays:[Double] = [0.5,1,2,4,8,15],keepTrying:Double = 30) {
        self.api = api
        self.retryDelays = retryDelays
        self.keepTrying = keepTrying
    }
    deinit {
        // Listeners must not outlive the object (tests drop these while active). Their
        // blocks hold it weakly, so nothing else touches this state any more.
        retry?.cancel()
        if listListener != nil || !listeners.isEmpty {uninstall(notify:false)}
    }

    func start() {
        guard !active else {return}
        active = true
        lock.withLock {listening = true}
        #if TESTING
        if offline {return}
        #endif
        queue.async {self.install()}
    }
    // The caller stopped listening on purpose and clears its own state, so no change
    // is reported for the teardown (a late report would read as a fresh blocker).
    func stop() {
        guard active else {return}
        active = false
        lock.withLock {listening = false}
        #if TESTING
        if offline {lock.withLock {installed = false;listRead = false;failures = 0;snapshot = []};return}
        #endif
        queue.async {self.uninstall(notify:false)}
    }
    #if TESTING
    /// Tests drive the snapshot with simulate(); start and stop only flip `active`.
    var offline = false
    #endif

    private func install() {
        guard listListener == nil, lock.withLock({listening}) else {return}
        let block:AudioObjectPropertyListenerBlock = { [weak self] _,_ in self?.refreshList() }
        guard api.addListListener(queue,block) else {
            // No process-list notifications: try again soon; until then the caller's
            // conservative check covers automatic audio. Without the list listener no later
            // event could ever restart the attempts, so after the growing delays it keeps
            // trying at the last one while the guard listens (Neon audio 6).
            scheduleRetry(forever:true)
            return
        }
        listListener = block
        lock.withLock {installed = true}
        refreshList()
    }
    private func uninstall(notify:Bool = true) {
        retry?.cancel()
        retry = nil
        attempts = 0
        if let block = listListener {api.removeListListener(queue,block)}
        listListener = nil
        for (object,block) in listeners {api.removeInputListener(object,queue,block)}
        listeners.removeAll()
        table.removeAll()
        failed.removeAll()
        known.removeAll()
        lock.withLock {installed = false;listRead = false;failures = 0;snapshot = []}
        if notify {publish(force:true)}
    }
    // One retry at a time, at most retryDelays.count in a row (queue only); `forever` keeps
    // going every `keepTrying` seconds after that.
    private func scheduleRetry(forever:Bool = false) {
        guard retry == nil, lock.withLock({listening}), !retryDelays.isEmpty, attempts < retryDelays.count || forever else {return}
        let delay = attempts < retryDelays.count ? retryDelays[attempts] : keepTrying
        attempts += 1
        let work = DispatchWorkItem { [weak self] in
            guard let self else {return}
            self.retry = nil
            if self.listListener == nil {self.install()} else {self.refreshList()}
        }
        retry = work
        queue.asyncAfter(deadline:.now()+delay,execute:work)
    }
    private func refreshList() {
        guard listListener != nil else {return}
        guard let objects = api.processes() else {
            // The list could not be read: the snapshot is incomplete until a later read.
            publish(listRead:false,force:true)
            scheduleRetry()
            return
        }
        let current = Set(objects.filter {$0 != kAudioObjectUnknown})
        for (object,block) in listeners where !current.contains(object) {
            api.removeInputListener(object,queue,block)
            listeners[object] = nil
        }
        // Every process that left the list leaves the snapshot, also one whose listener
        // was never installed (INS-04), and its late callbacks are ignored.
        table = table.filter {current.contains($0.key)}
        failed = failed.intersection(current)
        known = current
        // New processes, and any whose listener or first read failed last time (so the
        // guard heals without waiting for that process to exit).
        for object in current where listeners[object] == nil || failed.contains(object) {
            if listeners[object] == nil {
                let block:AudioObjectPropertyListenerBlock = { [weak self] _,_ in self?.update(object) }
                if api.addInputListener(object,queue,block) {listeners[object] = block}
                else {failed.insert(object)}
            }
            update(object,publishing:false)
        }
        publish(listRead:true,force:true)
        if failed.isEmpty {
            attempts = 0
        } else {
            scheduleRetry()
        }
    }
    private func update(_ object:AudioObjectID,publishing:Bool = true) {
        // A callback for a process that already left the list.
        guard known.contains(object) else {return}
        guard let capturing = api.capturing(object) else {
            // Its last state is no longer known: a "capturing" entry kept from before would keep an
            // ended call pausing speech (round 3 verification, Astra). The snapshot is incomplete
            // now, so the caller reads every process again.
            table[object] = nil
            failed.insert(object)
            if publishing {publish(force:true);scheduleRetry()}
            return
        }
        if var entry = table[object] {
            entry.capturing = capturing
            table[object] = entry
        } else {
            let bundle = api.bundle(object)
            guard let pid = api.pid(object), pid > 0 else {
                failed.insert(object)
                if publishing {publish(force:true);scheduleRetry()}
                return
            }
            table[object] = Entry(object:object,pid:pid,bundle:bundle,capturing:capturing)
        }
        if listeners[object] != nil {failed.remove(object)}
        if publishing {publish()}
    }
    // listRead, the entries and the failure count change together, under one lock.
    private func publish(listRead read:Bool? = nil,force:Bool = false) {
        let list = Array(table.values)
        let broken = failed.count
        let differs = lock.withLock { () -> Bool in
            let old = snapshot
            let wasBroken = failures
            if let read {listRead = read}
            snapshot = list
            failures = broken
            return wasBroken != broken || Set(old.map {"\($0.object):\($0.capturing)"}) != Set(list.map {"\($0.object):\($0.capturing)"})
        }
        // Delivered only while the guard still listens: a Core Audio event queued before stop()
        // is not a fresh blocker (Neon audio 6).
        if differs || force {DispatchQueue.main.async { [weak self] in if let self, self.active {self.changed()} }}
    }
    #if TESTING
    func flush() {queue.sync {}}
    /// A snapshot as Core Audio would have produced it, with `failures` objects that
    /// could not be read, for the call guard's completeness tests.
    func simulate(_ entries:[Entry],listRead:Bool = true,failures:Int = 0) {
        lock.withLock {
            installed = true
            self.listRead = listRead
            self.failures = failures
            snapshot = entries
        }
    }
    #endif
}

extension InputActivity.ProcessAPI {
    /// One read of every process that is capturing input right now, without listeners (the call
    /// guard, while its listeners' snapshot is missing or incomplete), or nil when the list or any
    /// process could not be read.
    func entries()->[InputActivity.Entry]? {
        guard let objects = processes() else {return nil}
        var found:[InputActivity.Entry] = []
        for object in objects where object != kAudioObjectUnknown {
            guard let running = capturing(object) else {return nil}
            guard running else {continue}
            guard let id = pid(object), id > 0 else {return nil}
            found.append(InputActivity.Entry(object:object,pid:id,bundle:bundle(object),capturing:true))
        }
        return found
    }
    /// One read of every process's input state, without listeners (MicGuard.inUseNow): the pids
    /// capturing input, or nil when the list or any process could not be read.
    func capturingPids()->[pid_t]? {
        guard let objects = processes() else {return nil}
        var pids:[pid_t] = []
        for object in objects {
            guard let running = capturing(object), let id = pid(object) else {return nil}
            if running {pids.append(id)}
        }
        return pids
    }
}

extension InputActivity.ProcessAPI {
    private static let system = AudioObjectID(kAudioObjectSystemObject)
    private static func property(_ selector:AudioObjectPropertySelector)->AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector:selector,mScope:kAudioObjectPropertyScopeGlobal,mElement:kAudioObjectPropertyElementMain)
    }
    static let coreAudio = InputActivity.ProcessAPI(
        addListListener: { queue,block in
            var address = property(kAudioHardwarePropertyProcessObjectList)
            return AudioObjectAddPropertyListenerBlock(system,&address,queue,block) == noErr
        },
        removeListListener: { queue,block in
            var address = property(kAudioHardwarePropertyProcessObjectList)
            AudioObjectRemovePropertyListenerBlock(system,&address,queue,block)
        },
        processes: {
            var address = property(kAudioHardwarePropertyProcessObjectList)
            var size:UInt32 = 0
            guard AudioObjectGetPropertyDataSize(system,&address,0,nil,&size) == noErr else {return nil}
            guard size > 0 else {return []}
            var objects = [AudioObjectID](repeating:0,count:Int(size)/MemoryLayout<AudioObjectID>.size)
            guard AudioObjectGetPropertyData(system,&address,0,nil,&size,&objects) == noErr else {return nil}
            // A process can exit between the two calls: only the returned part is real.
            return Array(objects.prefix(Int(size)/MemoryLayout<AudioObjectID>.size))
        },
        addInputListener: { object,queue,block in
            var address = property(kAudioProcessPropertyIsRunningInput)
            return AudioObjectAddPropertyListenerBlock(object,&address,queue,block) == noErr
        },
        removeInputListener: { object,queue,block in
            var address = property(kAudioProcessPropertyIsRunningInput)
            AudioObjectRemovePropertyListenerBlock(object,&address,queue,block)
        },
        capturing: { object in
            var flag:UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            var address = property(kAudioProcessPropertyIsRunningInput)
            return AudioObjectGetPropertyData(object,&address,0,nil,&size,&flag) == noErr ? flag != 0 : nil
        },
        pid: { object in
            var pid:pid_t = -1
            var size = UInt32(MemoryLayout<pid_t>.size)
            var address = property(kAudioProcessPropertyPID)
            return AudioObjectGetPropertyData(object,&address,0,nil,&size,&pid) == noErr ? pid : nil
        },
        bundle: { object in
            var bundle:Unmanaged<CFString>?
            var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            var address = property(kAudioProcessPropertyBundleID)
            guard AudioObjectGetPropertyData(object,&address,0,nil,&size,&bundle) == noErr else {return ""}
            return bundle?.takeRetainedValue() as String? ?? ""
        })
}
