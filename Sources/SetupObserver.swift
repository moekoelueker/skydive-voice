import Foundation

/// A short, foreground-only observation session for the Setup Guide's "Try it" step.
///
/// Start it only after Screen Recording is granted and only while the guide is on
/// screen; cancel it when the guide closes. It reads Skydive's overlay with the same
/// verified capture path as monitoring, establishes a silent baseline first (a note
/// already visible is ignored), then reports the first newly recognized marked answer
/// once and stops. It never requests permission, never speaks, and never turns on
/// automatic mode, login items or any background behavior. To read the answer aloud,
/// use the normal playback path, which keeps output approval
/// (GeneralSettings.isApproved / AlwaysOn.approvePrompt).
///
///     let observer = SetupObserver()
///     observer.start(timeout: 90) { event in ... }   // .found, .timedOut, .cancelled, .unavailable
///     observer.cancel()                               // on close; reports .cancelled
@MainActor
final class SetupObserver {
    enum Event:Equatable {
        case found(answer:String,topic:String?)
        case timedOut
        case cancelled
        case unavailable(String)
    }
    typealias Scan = (_ pid:pid_t,_ requireRecognition:Bool) async throws -> Frame

    private let scan:Scan
    private let skydive:()->pid_t?
    private let clock:()->Double
    private var task:Task<Void,Never>?
    private var report:((Event)->Void)?
    var running:Bool {task != nil}
    /// A verified Skydive overlay with text but no marked answer was read during this
    /// session, so a timeout means the instruction is missing (even if the note closed).
    private(set) var sawUnmarkedOverlay = false

    init(scan:Scan? = nil,skydive:@escaping ()->pid_t? = {Identity.sky()},
         clock:@escaping ()->Double = {ProcessInfo.processInfo.systemUptime}) {
        let source = OverlaySource()
        self.scan = scan ?? {pid,recognize in try await source.scan(pid:pid,requireRecognition:recognize)}
        self.skydive = skydive
        self.clock = clock
    }

    func start(timeout:TimeInterval = 90,_ result:@escaping (Event)->Void) {
        cancel()
        report = result
        sawUnmarkedOverlay = false
        let deadline = clock() + timeout
        task = Task { @MainActor [weak self] in
            // A silent baseline that a verified gap can clear: a note already on screen
            // when listening starts is ignored, but once Skydive's overlay was gone (or
            // Skydive was not running) for a moment, the next note is the person's new
            // answer even if it is complete in its very first frame.
            var gate = ReplyGate()
            while let self, !Task.isCancelled {
                let began = self.clock()
                if began >= deadline {self.finish(.timedOut);return}
                var interval = ScanCadence.idle
                if let pid = self.skydive() {
                    do {
                        let frame = try await self.scan(pid,gate.needsRecognition)
                        guard !Task.isCancelled else {return}
                        if frame.regionCount > 0 && frame.replies.isEmpty && !frame.unchanged {self.sawUnmarkedOverlay = true}
                        if let answer = gate.read(frame,at:self.clock()) {
                            self.finish(.found(answer:answer,topic:frame.topics[answer]))
                            return
                        }
                        interval = ScanCadence.interval(candidate:gate.needsConfirmation,regions:frame.regionCount,unchanged:frame.unchanged)
                    } catch {
                        guard !Task.isCancelled else {return}
                        if CaptureIssue.permissionLost(error) {
                            self.finish(.unavailable(CaptureIssue.denied.rawValue))
                            return
                        }
                        if error as? CaptureIssue == .noWindow {gate.overlayGone(at:self.clock())} else {gate.reset();interval = 1}
                    }
                } else {
                    gate.overlayGone(at:self.clock())
                }
                try? await Task.sleep(for:.seconds(ScanCadence.delay(interval,elapsed:self.clock()-began)))
            }
        }
    }

    func cancel() {
        guard task != nil else {return}
        finish(.cancelled)
    }

    private func finish(_ event:Event) {
        task?.cancel()
        task = nil
        let callback = report
        report = nil
        callback?(event)
    }
}

/// The Setup Guide's Try it step (SetupObserving) on top of SetupObserver.
///   found        -> onAnswer; the guide speaks it only on an approved output
///   timedOut     -> onTimeout(nil); the guide works out why (Skydive, overlay, marker)
///   unavailable  -> onTimeout(.permission); Screen Recording stopped working
///   cancelled    -> nothing; the guide already moved on
@MainActor
final class SetupObserverAdapter:SetupObserving {
    let observer:SetupObserver
    /// The guide tells people it stops after a minute.
    let timeout:TimeInterval
    /// True while a watch runs (the app's call guard listens then), false once it ends.
    var activityChanged:(Bool)->Void = {_ in}

    init(observer:SetupObserver? = nil,timeout:TimeInterval = 60) {
        self.observer = observer ?? SetupObserver()
        self.timeout = timeout
    }

    func start(onAnswer:@escaping (String)->Void,onTimeout:@escaping (TryItProblem?)->Void) {
        // An earlier watch ends first, so its "activity off" can never land after this
        // watch's "on" and leave the new watch without the call guard.
        observer.cancel()
        let changed = activityChanged, observer = observer
        changed(true)
        // The observer drops this callback once it reports, so holding it here is no cycle.
        observer.start(timeout:timeout) { event in
            // Activity ends only after the guide handled the event: the call guard is still
            // listening when the guide decides whether a found answer may play by itself,
            // and an answer that does play keeps it listening until it ends (REV-04).
            defer {changed(false)}
            switch event {
            case let .found(answer,_): onAnswer(answer)
            case .timedOut: onTimeout(observer.sawUnmarkedOverlay ? .noMarker : nil)
            case .unavailable: onTimeout(.permission)
            case .cancelled: break
            }
        }
    }
    func cancel() {observer.cancel()}
}
