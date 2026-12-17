import Foundation
import Combine

/// Why monitoring did not speak an answer (LastNote, Opus F1 and the owner's field test: a
/// ChatGPT update had erased Skydive's custom instructions and the app gave almost no sign).
enum SkipReason:String,CaseIterable {
    /// Skydive showed an answer without the Voice reply marker.
    case unmarked
    /// Automatic replies wait for an OK to play on the current output.
    case heldForOutput
    /// The answer was ready too late to play by itself.
    case late
    /// A call was using the microphone.
    case call
    /// Several answers in a row paused automatic replies for a minute.
    case echo
    /// The answer was already on screen when monitoring started.
    case baseline
    /// A marked answer that looked like a code, password or link, or was too long.
    case filtered

    /// One sentence for Help.
    var explanation:String {
        switch self {
        case .unmarked: return "Skydive showed an answer without the Voice reply marker. A ChatGPT update may have reset its custom instructions."
        case .heldForOutput: return "Automatic replies are waiting for your OK to play on this output."
        case .late: return "The answer was ready too late to play by itself."
        case .call: return "A call was using the microphone."
        case .echo: return "Several answers came in a row, so automatic replies paused for a minute."
        case .baseline: return "It was already on screen when monitoring started."
        case .filtered: return "It looked like a code, password or link, so it was skipped."
        }
    }
    /// A few words for History's "Not spoken" label.
    var short:String {
        switch self {
        case .unmarked: return "no marker"
        case .heldForOutput: return "waiting for your OK"
        case .late: return "ready too late"
        case .call: return "during a call"
        case .echo: return "paused after several answers"
        case .baseline: return "already on screen"
        case .filtered: return "looked like a code or link"
        }
    }
}

/// What became of the last answer monitoring read. A time and a reason only, never text.
struct LastNote:Equatable {
    enum Outcome:Equatable {
        /// Spoken by itself.
        case spoken
        /// Found while automatic replies were off (manual playback by choice).
        case found
        case skipped(SkipReason)
    }
    let at:Date
    let outcome:Outcome
    var reason:SkipReason? {if case let .skipped(reason) = outcome {return reason};return nil}
}

/// The in-memory record of skipped answers: the last outcome (Help's first row, Copy diagnostics),
/// the reason per History record (History's "Not spoken"), and the unmarked count that raises the
/// one-time "Skydive isn't marking its answers" note. Nothing is written to disk and no answer
/// text is kept; it all ends when the app quits.
@MainActor
final class NoteLog:ObservableObject {
    static let shared = NoteLog()
    @Published private(set) var last:LastNote?
    private var reasons:[UUID:SkipReason] = [:]
    /// Unmarked notes since the last marked answer in this Skydive session, and whether the
    /// one-time note already showed in it.
    private(set) var unmarkedRun = 0
    private var warned = false
    var now:()->Date = Date.init
    static let warnAfter = 2

    /// An answer was not spoken. Returns true when this is the moment for the one-time
    /// "isn't marking its answers" note (the second unmarked note in a row in this session).
    @discardableResult
    func skipped(_ reason:SkipReason,record:UUID? = nil)->Bool {
        last = LastNote(at:now(),outcome:.skipped(reason))
        if let record {
            if reasons.count > 500 {reasons.removeAll()}
            reasons[record] = reason
        }
        guard reason == .unmarked else {return false}
        unmarkedRun += 1
        guard unmarkedRun >= Self.warnAfter, !warned else {return false}
        warned = true
        return true
    }
    /// A marked answer was found (spoken or not): Skydive marks its answers.
    func marked() {unmarkedRun = 0}
    /// Monitoring spoke an answer by itself.
    func spoken(record:UUID?) {
        last = LastNote(at:now(),outcome:.spoken)
        unmarkedRun = 0
        if let record {reasons[record] = nil}
    }
    /// A marked answer found while automatic replies are off by choice.
    func found() {
        last = LastNote(at:now(),outcome:.found)
        unmarkedRun = 0
    }
    /// Another Skydive process, or none: the unmarked count and its one-time note start over.
    func sessionEnded() {
        unmarkedRun = 0
        warned = false
    }
    func reason(for record:UUID)->SkipReason? {reasons[record]}
    /// History's spoken label: "Not spoken, during a call" while this session knows why.
    func historyLabel(spoken:Bool,record:UUID)->String {
        if spoken {return "Spoken"}
        return reason(for:record).map {"Not spoken, \($0.short)"} ?? "Not spoken"
    }
    /// History deleted these records (or everything).
    func forget(_ record:UUID) {reasons[record] = nil}
    func forgetAll() {reasons.removeAll()}
}
