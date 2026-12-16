import Foundation
import CryptoKit

func now() -> Double { ProcessInfo.processInfo.systemUptime }

/// What makes two readings of one note the same note. OCR of the same bubble can differ in
/// case, end punctuation, curly or straight apostrophes, dashes and comma spacing. ReplyGate
/// keys notes on it, and so do the notes monitoring shares with Try it and the check for an
/// answer already playing (VERIFY-02). Display, history and synthesis keep the original text.
func noteIdentity(_ text:String)->String {
    text.lowercased().replacingOccurrences(of:"’",with:"'").replacingOccurrences(of:"–",with:"-")
        .replacingOccurrences(of:"—",with:"-").replacingOccurrences(of:", ",with:" ")
        .trimmingCharacters(in:CharacterSet(charactersIn:".!? "))
}
func sameNote(_ a:String,_ b:String)->Bool {noteIdentity(a) == noteIdentity(b)}

struct ReplyGate {
    private let secret = SymmetricKey(size:.bits256)
    private var previous = Set<Data>() {
        didSet {if previous.isEmpty {previousOwners.removeAll()}}
    }
    private var visible = Set<Data>()
    private var absentSince: [Data:Double] = [:]
    private var mirrored: [Data:Set<UInt32>] = [:]
    private var previousOwners: [Data:Set<UInt32>] = [:]
    private var origins: [Data:Set<UInt32>] = [:]
    private var sizes: [Data:Set<Int>] = [:]
    private var baseline = true
    private(set) var needsConfirmation = false
    private var gapSince:Double?
    var needsRecognition:Bool {needsConfirmation || !absentSince.isEmpty}
    private var lastScan = -Double.infinity
    private(set) var recent: [(String, Double)] = []
    // Every answer confirmed by the last read, including silent baseline notes
    // and simultaneous answers that are never spoken. History records these;
    // the return value of read() stays the only automatic-speech candidate.
    private(set) var accepted: [String] = []
    // Set by arm(). A missing overlay cannot clear this baseline, so a note
    // already on screen when monitoring turns on is recorded but never spoken.
    private var holdBaseline = false
    // Every marked answer the last confirmed read showed, for the notes monitoring shares with
    // the Setup Guide (AlwaysOn.overlayObserved, FINAL-03): [] once Skydive had no overlay
    // window, nil while the last read proves nothing (not yet confirmed by a second identical
    // read, or an occupied frame whose OCR may have missed a marker). An unchanged frame
    // keeps it.
    private(set) var shown: Set<String>?

    private func key(_ text: String) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for:Data(noteIdentity(text).utf8),using:secret))
    }
    mutating func reset(clear: Bool = false) {
        if clear { self = ReplyGate(); return }
        shown = nil
        baseline = true
        gapSince = nil
        needsConfirmation = false
        previous.removeAll()
        absentSince.removeAll()
    }
    // Every off -> armed transition (Skydive open, unlock, wake, start).
    // Keeps the digests of notes already seen, so a note restored after a
    // suspension is not new.
    mutating func arm() {
        reset()
        holdBaseline = true
    }
    mutating func clearHistory() {
        recent.removeAll()
        baseline = true
        absentSince.removeAll()
        visible.formUnion(previous)
    }
    mutating func expire(at t: Double) { recent.removeAll { t - $0.1 >= 600 } }
    // The overlay is back after standby, where only the metadata probe ran and verified
    // its absence. That was not a scan gap: keep the current baseline (and the digests
    // of every note already seen), so a new answer already complete in the first frames
    // is spoken, while a restored old note still is not.
    mutating func resumeFromStandby(at t: Double) {
        lastScan = t
        gapSince = nil
    }

    // No visible window is a gap, not evidence that the old note was cleared.
    // Preserve digests and readiness across changes of display or window ID.
    mutating func overlayGone(at t: Double) {
        if gapSince == nil || t - lastScan > 2 {gapSince = t}
        if let gapSince,t-gapSince >= 1.2,!holdBaseline {baseline = false}
        needsConfirmation = false
        lastScan = t
        previous.removeAll()
        absentSince.removeAll()
        shown = []
    }
    mutating func read(_ frame: Frame, at t: Double) -> String? {
        accepted = []
        expire(at:t)
        gapSince = nil
        if t - lastScan > 2 {
            baseline = true
            previous.removeAll()
            absentSince.removeAll()
        }
        lastScan = t
        if frame.unchanged {return nil}
        let scanned = Set(frame.ids)
        var texts: [Data:String] = [:]
        var owners: [Data:Set<UInt32>] = [:]
        var widths: [Data:Set<Int>] = [:]
        for answer in frame.replies {
            let digest = key(answer)
            texts[digest] = answer
            owners[digest,default:[]].formUnion(frame.origins[answer] ?? scanned)
            widths[digest,default:[]].formUnion(frame.sizes[answer] ?? [])
        }
        func ambiguous(_ priorWidths:Set<Int>) -> Bool {
            frame.occupied || priorWidths.contains { width in
                frame.unmarkedWidths.contains { abs($0-width) <= max(8,width/10) }
            }
        }
        // Keep the conservative union across a partial move. Once two real
        // reads locate the same note, only those displays need prove clearance.
        for (digest,windows) in owners {
            // A note seen simultaneously on two screens may still exist on
            // a disconnected one. Do not mistake that for a relocation.
            if windows.count > 1 {mirrored[digest,default:[]].formUnion(windows)}
            let oldWidths = sizes[digest] ?? []
            let missingCopies = (mirrored[digest] ?? []).subtracting(scanned)
            if previousOwners[digest] == windows && !ambiguous(oldWidths) {
                origins[digest] = windows.union(missingCopies)
                if mirrored[digest] != nil {mirrored[digest] = origins[digest]}
                if missingCopies.isEmpty {sizes[digest] = []}
            } else {origins[digest,default:[]].formUnion(windows)}
            sizes[digest,default:[]].formUnion(widths[digest] ?? [])
        }
        let current = Set(texts.keys)
        needsConfirmation = !current.isEmpty && current != previous
        defer {
            previous = current
            previousOwners = owners
            origins = origins.filter {visible.contains($0.key) || current.contains($0.key)}
            mirrored = mirrored.filter {origins[$0.key] != nil}
            sizes = sizes.filter { visible.contains($0.key) || current.contains($0.key) }
        }
        for digest in visible.subtracting(current) {
            // A partial display disconnect cannot prove an answer disappeared.
            guard let owners = origins[digest], owners.isSubset(of:scanned) else {
                absentSince[digest] = nil
                continue
            }
            // A bubble-sized region with degraded OCR is not evidence of removal.
            if ambiguous(sizes[digest] ?? []) {absentSince[digest] = nil;continue}
            if t - absentSince[digest,default:t] >= 1.2 {
                visible.remove(digest)
                absentSince[digest] = nil
            } else if absentSince[digest] == nil {absentSince[digest] = t}
        }
        for digest in current {absentSince[digest] = nil}
        shown = current == previous && !frame.occupied ? Set(texts.values) : nil
        guard current == previous, !frame.occupied || !current.isEmpty else {return nil}
        let added = current.subtracting(visible)
        visible.formUnion(current)
        let silent = baseline
        baseline = false
        holdBaseline = false
        accepted = added.compactMap {texts[$0]}.sorted()
        guard added.count == 1, let digest = added.first, let answer = texts[digest] else {return nil}
        recent.insert((answer,t),at:0)
        recent = Array(recent.prefix(5))
        return silent ? nil : answer
    }
}


struct Controls {
    var enabled = false
    var automatic = false
    var epoch = 0
    private var admissions: [Double] = []
    private var failures: [Double] = []
    mutating func stop() { epoch &+= 1 }
    mutating func disable() { stop(); enabled = false; automatic = false }
    mutating func routeChange() { stop(); automatic = false }
    mutating func allowAuto(at t: Double) -> Bool {
        guard enabled, automatic else { return false }
        admissions.removeAll { t - $0 >= 60 }
        if admissions.count >= 3 { automatic = false; return false }
        admissions.append(t)
        return true
    }
    mutating func failed(at t: Double) { failures = Array((failures + [t]).suffix(3)) }
    mutating func retry() { failures.removeAll() }
    func canStart(at t: Double) -> Bool { failures.filter {t - $0 < 60}.count < 3 }
    func valid(_ ticket: Int, since start: Double?, at t: Double) -> Bool {
        ticket == epoch && (start.map { enabled && automatic && t - $0 < 4 } ?? true)
    }
}

// Timing is measured from scan start. Only an unconfirmed candidate
// requests a burst. Unchanged frames cannot confirm or clear text.
enum ScanCadence {
    static let active = 0.2
    static let idle = 0.4
    static let confirm = 0.11
    static func interval(candidate:Bool, regions:Int, unchanged:Bool) -> Double {
        if candidate {return confirm}
        return regions == 0 || unchanged ? idle : active
    }
    static func delay(_ interval:Double, elapsed:Double)->Double {
        max(0.04,interval-elapsed)
    }
}

struct WorkerLifetime {
    private var lastOverlay:Double?
    private var absentFrom:Double?
    private var absenceChecked:Double?
    // A verified "no overlay" at time t. Checks closer together than `within` seconds
    // count as one continuous absence: scans come every 0.4 s, standby probes every 1.5 s.
    mutating func noWindow(at t:Double,within:Double = 2) {
        if absentFrom == nil || t - (absenceChecked ?? t) > within {absentFrom = t}
        absenceChecked = t
    }
    mutating func uncertain() {absentFrom = nil;absenceChecked = nil}
    private var idleSince:Double?
    private var warmRequested = false
    enum Action {case none, warm, unload}
    mutating func overlay(at t:Double,auto:Bool) -> Action {
        uncertain()
        lastOverlay = t
        guard auto, !warmRequested else {return .none}
        warmRequested = true
        return .warm
    }
    mutating func activity() {idleSince = nil}
    mutating func update(at t:Double,automatic:Bool,loaded:Bool,inUse:Bool) -> Action {
        if !automatic {lastOverlay = nil;warmRequested = false;uncertain()}
        if !loaded && !inUse {warmRequested = false}
        if !loaded || inUse {idleSince = nil;return .none}
        if idleSince == nil {idleSince = t}
        let idle = idleSince ?? t
        if automatic, let lastOverlay {
            // A failed capture breaks verified absence. A separate ten-minute
            // inactivity limit bounds memory if capture never recovers.
            let gone = (absenceChecked ?? t) - max(absentFrom ?? t,idle)
            guard gone >= 300 || t - max(lastOverlay,idle) >= 600 else {return .none}
        } else if t - idle < 60 {return .none}
        self = WorkerLifetime()
        return .unload
    }
}
