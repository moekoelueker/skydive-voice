import AppKit
import SwiftUI

// What's new (1.0.1). build.sh bundles docs/release-notes/VERSION.txt for every version up to the
// one it builds into Contents/Resources/ReleaseNotes. In each file line 1 is a one-sentence summary
// of that release and every other non-empty line is one item (docs/release-notes/README.md).
// Settings > About shows the running version's items and up to three earlier versions, one line
// each. At the first launch on a newer version (UpdateStore.launched), the menu shows one quiet
// "What's new in X…" row until the notes are seen (this row, About, or Update complete) or seven
// days pass.

/// One version's notes.
struct ReleaseNote: Equatable {
    let version: String
    /// Line 1: the release in one sentence (shown under "Earlier updates").
    let summary: String
    /// Every other non-empty line.
    let items: [String]
}

/// What the What's new sheet shows: the running version's notes, then up to three earlier ones.
struct ReleaseNotesPage: Equatable {
    let current: ReleaseNote
    let earlier: [ReleaseNote]
}

enum ReleaseNotes {
    /// Earlier versions shown under the running one.
    static let earlierShown = 3
    /// Where build.sh puts them in the app.
    static var bundled: URL? { Bundle.main.resourceURL?.appendingPathComponent("ReleaseNotes", isDirectory: true) }

    static func isVersion(_ text: String) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        return !parts.isEmpty && parts.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }
    }
    /// Number by number: 1.0.10 is newer than 1.0.9, and 1.0 equals 1.0.0.
    static func compare(_ a: String, _ b: String) -> ComparisonResult {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l < r ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }
    static func parse(version: String, text: String) -> ReleaseNote? {
        let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let summary = lines.first else { return nil }
        return ReleaseNote(version: version, summary: summary, items: Array(lines.dropFirst()))
    }
    /// Every version's notes in a folder, newest first. Only files named VERSION.txt count.
    static func load(_ folder: URL?) -> [ReleaseNote] {
        guard let folder, let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return [] }
        let notes = names.compactMap { name -> ReleaseNote? in
            guard name.hasSuffix(".txt") else { return nil }
            let version = String(name.dropLast(4))
            guard isVersion(version), let data = FileManager.default.contents(atPath: folder.appendingPathComponent(name).path),
                  let text = String(data: data, encoding: .utf8) else { return nil }
            return parse(version: version, text: text)
        }
        return notes.sorted { compare($0.version, $1.version) == .orderedDescending }
    }
    /// The running version's notes and up to three earlier versions, newest first. Nil when this
    /// version has no notes: then there is nothing to show.
    static func page(_ notes: [ReleaseNote], running: String) -> ReleaseNotesPage? {
        guard let current = notes.first(where: { compare($0.version, running) == .orderedSame }) else { return nil }
        let earlier = notes.filter { compare($0.version, running) == .orderedAscending }
            .sorted { compare($0.version, $1.version) == .orderedDescending }
        return ReleaseNotesPage(current: current, earlier: Array(earlier.prefix(earlierShown)))
    }
}

/// updates.whatsNew: the version the menu's What's new row is about, and when it was installed.
struct WhatsNewRecord: Codable, Equatable {
    let version: String
    let date: Date
}

/// The menu's quiet What's new row. Shown from the first launch on a newer version that has notes,
/// however the update arrived; gone once the notes were seen, or seven days later.
@MainActor
final class WhatsNewModel: ObservableObject {
    static let shownFor: TimeInterval = 7 * 24 * 60 * 60
    let store: UpdateStore
    let running: String
    /// What Settings > About shows, or nil without notes for the running version.
    let page: ReleaseNotesPage?

    init(store: UpdateStore, running: String, notes: [ReleaseNote], updated: Bool, now: Date = Date()) {
        self.store = store
        self.running = running
        page = ReleaseNotes.page(notes, running: running)
        if updated && page != nil {
            store.whatsNew = WhatsNewRecord(version: running, date: now)
        } else if let record = store.whatsNew, record.version != running || page == nil {
            store.whatsNew = nil
        }
        _ = menuRow(now: now)
    }

    /// The version the menu row names, or nil. A record seven days old is removed here.
    func menuRow(now: Date = Date()) -> String? {
        guard let record = store.whatsNew else { return nil }
        guard page != nil, record.version == running, now.timeIntervalSince(record.date) < Self.shownFor else {
            store.whatsNew = nil
            return nil
        }
        return record.version
    }
    /// The notes were seen (the menu row, About's What's new, or Update complete closed): the row
    /// goes for good.
    func opened() {
        if store.whatsNew != nil { store.whatsNew = nil }
        objectWillChange.send()
    }
}

// MARK: - The sheet

/// "What's new in X" with its items, then "Earlier updates", one line per version. Used as the
/// sheet in Settings > About and as the small window the menu row opens.
struct WhatsNewView: View {
    let page: ReleaseNotesPage
    let ink: Ink
    var done: () -> Void

    /// Longer notes scroll instead of growing past a small screen (Neon 3).
    static let listHeight: CGFloat = 440
    /// More lines than fit in that height at the sheet's width: the list scrolls.
    static func scrolls(_ page: ReleaseNotesPage) -> Bool {
        let lines = page.current.items.reduce(0) { $0 + 1 + $1.count / 60 } + page.earlier.count
        return lines > 14
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("What’s new in \(page.current.version)")
                .font(.system(size: 18, weight: .semibold)).accessibilityAddTraits(.isHeader)
            if Self.scrolls(page) {
                ScrollView { ReleaseNotesList(page: page, ink: ink).padding(.trailing, 12) }
                    .scrollBounceBehavior(.basedOnSize).frame(height: Self.listHeight)
            } else {
                ReleaseNotesList(page: page, ink: ink)
            }
            HStack {
                Spacer()
                Button("Done", action: done).buttonStyle(CapsuleAction(ink: ink, primary: true)).keyboardShortcut(.defaultAction)
            }.padding(.top, 2)
            // Esc closes it too, as it does a sheet or a small window on the Mac.
            .background(Button("", action: done).keyboardShortcut(.cancelAction).opacity(0).accessibilityHidden(true))
        }
        .foregroundStyle(ink.ink)
        .padding(24).frame(width: 440, alignment: .leading).background(ink.canvas)
    }
}

/// A version's items, then "Earlier updates" with one line per earlier version (What's new and
/// Update complete).
struct ReleaseNotesList: View {
    let page: ReleaseNotesPage
    let ink: Ink

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 9) {
                ForEach(Array((page.current.items.isEmpty ? [page.current.summary] : page.current.items).enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 9) {
                        Circle().fill(ink.accent).frame(width: 5, height: 5).alignmentGuide(.firstTextBaseline) { $0[.bottom] + 1.5 }
                            .accessibilityHidden(true)
                        Text(item).font(.system(size: 14)).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                    }.accessibilityElement(children: .combine)
                }
            }
            if !page.earlier.isEmpty {
                Rectangle().fill(ink.line).frame(height: 1).accessibilityHidden(true)
                Text("Earlier updates").font(.system(size: 13, weight: .semibold)).foregroundStyle(ink.detail)
                    .accessibilityAddTraits(.isHeader)
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(page.earlier, id: \.version) { note in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(note.version).font(.system(size: 13, weight: .semibold)).monospacedDigit()
                                .frame(minWidth: 40, alignment: .leading)
                            Text(note.summary).font(.system(size: 13)).foregroundStyle(ink.detail)
                                .fixedSize(horizontal: false, vertical: true)
                        }.accessibilityElement(children: .combine)
                    }
                }
            }
        }
    }
}

/// The small window the menu's What's new row opens.
final class WhatsNewWindow: NSWindow {
    init(page: ReleaseNotesPage) {
        super.init(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        title = "What’s New in Skydive Voice"
        isReleasedWhenClosed = false
        let host = NSHostingView(rootView: WhatsNewWindowContent(page: page) { [weak self] in self?.close() })
        contentView = host
        setContentSize(host.fittingSize)
        center()
    }
}

/// The window's view, following the app's light or dark appearance and increased contrast.
private struct WhatsNewWindowContent: View {
    let page: ReleaseNotesPage
    let done: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    var body: some View { WhatsNewView(page: page, ink: Ink(scheme, contrast), done: done) }
}
