import AppKit
import SwiftUI

// Update complete (1.0.1). At the first launch on a newer version (UpdateStore.launched), however the
// update arrived, a window says so: the version, its What's new and earlier updates, and a short
// support card. After a click (our Update button, or Sparkle's Install and Relaunch) it comes to the
// front with the app active. After an automatic install, an install on quit or an update by 1.0.0,
// it is ordered in front without taking focus: the app is not activated and the window is not made
// key. It never opens over the Setup Guide or while an answer plays; it waits for both. With "Show
// this after updates" off nothing opens, and the menu's quiet What's new row stays (WhatsNew.swift).

/// How Update complete comes forward.
enum AfterUpdateFocus: String {
    /// A person just asked for the update: in front and active.
    case activate
    /// It arrived by itself: in front, but nobody's typing is interrupted.
    case quiet

    /// Nil when this launch is no update or the window is switched off. Only a click of ours is
    /// known to be someone waiting for it (UpdateInstalling.kind); everything else is quiet,
    /// including Sparkle's dialog in 1.0.0, which leaves nothing to tell it from an install on quit.
    static func after(updated: Bool, showAfter: Bool, installed: UpdateModel.InstallKind?) -> AfterUpdateFocus? {
        guard updated, showAfter else { return nil }
        return installed == .click ? .activate : .quiet
    }
}

/// Holds Update complete until nothing is in the way, then shows it once.
@MainActor
final class UpdateCompletePresenter {
    private(set) var pending: AfterUpdateFocus?
    private(set) var shown: AfterUpdateFocus?
    /// The Setup Guide is on screen or an answer plays (or is paused, or being prepared).
    private var blocked: () -> Bool = { true }
    private var present: (AfterUpdateFocus) -> Void = { _ in }
    /// Window-close observers while it waits (the Setup Guide closing); speech changes reach
    /// showIfFree through the menu bar icon's refresh.
    private var watchWindows: (Bool) -> Void = { _ in }
    private var watching = false
    /// Nothing shows before the app connected it (the menu bar icon refreshes earlier).
    private var connected = false

    init(pending: AfterUpdateFocus?) { self.pending = pending }

    func connect(blocked: @escaping () -> Bool, present: @escaping (AfterUpdateFocus) -> Void, watchWindows: @escaping (Bool) -> Void) {
        self.blocked = blocked
        self.present = present
        self.watchWindows = watchWindows
        connected = true
    }

    /// One comparison when nothing waits.
    func showIfFree() {
        guard connected, let focus = pending else { return }
        if blocked() {
            if !watching { watching = true; watchWindows(true) }
            return
        }
        pending = nil
        if watching { watching = false; watchWindows(false) }
        shown = focus
        present(focus)
    }
    /// The notes were seen some other way (the menu row or About): no window after all.
    func cancel() {
        pending = nil
        if watching { watching = false; watchWindows(false) }
    }
}

enum UpdateCompleteCopy {
    static let windowTitle = "Update Complete"
    static func title(_ version: String) -> String { "Skydive Voice is updated to \(version)" }
    static let support = "Skydive Voice stays free and runs on your Mac. If it helps you, a coffee helps keep it working when Skydive changes."
    static let coffee = "Buy me a coffee"
    static let star = "Star on GitHub"
    static let thanks = "Thank you for using Skydive Voice."
    static let showAfter = "Show this after updates"
    static let showAfterSetting = "Show what’s new after updates"
}

/// The window's content.
struct UpdateCompleteView: View {
    let version: String
    /// The running version's notes and earlier ones; nil leaves the What's new card out.
    let page: ReleaseNotesPage?
    let icon: NSImage
    let ink: Ink
    @Binding var showAfter: Bool
    var open: (URL) -> Void = { NSWorkspace.shared.open($0) }
    var done: () -> Void = {}
    /// In the window: the notes and the support card scroll when the screen is too short, and the
    /// checkbox and Done stay fixed at the bottom. Off: the natural height, for measuring.
    var scrolls = false

    var body: some View {
        VStack(spacing: 0) {
            if scrolls {
                ScrollView { content }.scrollBounceBehavior(.basedOnSize)
            } else {
                content
            }
            footer
        }
        .foregroundStyle(ink.ink).tint(ink.accent)
        .frame(width: 480).background(ink.canvas)
    }

    /// The whole window at its natural height: what it needs to show everything without scrolling.
    static func naturalHeight(version: String, page: ReleaseNotesPage?, icon: NSImage, ink: Ink) -> CGFloat {
        NSHostingView(rootView: UpdateCompleteView(version: version, page: page, icon: icon, ink: ink, showAfter: .constant(true))).fittingSize.height
    }

    private var footer: some View {
        HStack {
            Toggle(UpdateCompleteCopy.showAfter, isOn: $showAfter).toggleStyle(.checkbox).font(.system(size: 13))
            Spacer()
            Button("Done", action: done).buttonStyle(CapsuleAction(ink: ink, primary: true)).keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, 24).padding(.vertical, 14)
        .overlay(alignment: .top) { Rectangle().fill(ink.line).frame(height: 1) }
    }

    private var content: some View {
        VStack(spacing: 18) {
            VStack(spacing: 10) {
                Image(nsImage: icon).resizable().interpolation(.high).frame(width: 64, height: 64).accessibilityHidden(true)
                Text(UpdateCompleteCopy.title(version)).font(.system(size: 20, weight: .semibold))
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
            }.padding(.top, 4)
            if let page {
                card {
                    Text("What’s new in \(page.current.version)").font(.system(size: 15, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    ReleaseNotesList(page: page, ink: ink)
                }
            }
            card {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "heart.fill").font(.system(size: 14, weight: .semibold)).foregroundStyle(ink.onAccent)
                        .frame(width: 30, height: 30).background(ink.accent, in: Circle()).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 12) {
                        Text(UpdateCompleteCopy.support).font(.system(size: 14)).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 8) {
                            link(UpdateCompleteCopy.coffee, symbol: "cup.and.saucer.fill", Links.coffee, primary: true)
                            link(UpdateCompleteCopy.star, symbol: "star", Links.source, primary: false)
                        }
                    }
                }
            }
            Text(UpdateCompleteCopy.thanks).font(.system(size: 12)).foregroundStyle(ink.detail)
        }
        .padding(.horizontal, 24).padding(.top, 24).padding(.bottom, 18)
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12, content: content)
            .frame(maxWidth: .infinity, alignment: .leading).padding(18)
            .background(ink.surface, in: RoundedRectangle(cornerRadius: 17))
            .overlay(RoundedRectangle(cornerRadius: 17).strokeBorder(ink.line))
    }
    private func link(_ title: String, symbol: String, _ url: URL, primary: Bool) -> some View {
        Button { open(url) } label: { Label(title, systemImage: symbol) }
            .buttonStyle(CapsuleAction(ink: ink, primary: primary, compact: true)).fixedSize()
            .help(Links.label(url)).accessibilityAddTraits(.isLink).accessibilityHint(Links.label(url))
    }
}

/// The window. `show(.quiet)` orders it in front without activating the app or making it key.
final class UpdateCompleteWindow: NSWindow, NSWindowDelegate {
    /// Closed by Done or its close button: the notes count as seen.
    var closed: () -> Void = {}

    init(version: String, page: ReleaseNotesPage?, model: UpdateModel) {
        super.init(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        title = UpdateCompleteCopy.windowTitle
        isReleasedWhenClosed = false
        delegate = self
        let content = UpdateCompleteContent(version: version, page: page, model: model, scrolls: true) { [weak self] in self?.close() }
        // Its natural height, measured without scrolling; on a screen shorter than that (long
        // notes on a small display) the window fits the screen, the notes scroll and the checkbox
        // and Done stay at the bottom.
        let natural = UpdateCompleteView.naturalHeight(version: version, page: page, icon: NSApp.applicationIconImage, ink: Ink(.light, .standard))
        let available = (NSScreen.main?.visibleFrame.height ?? natural) - 80
        contentView = NSHostingView(rootView: content)
        setContentSize(NSSize(width: 480, height: Self.height(natural: natural, available: available)))
        center()
    }
    /// The window's height: natural, unless the screen is shorter; never below 320 pt.
    static func height(natural: CGFloat, available: CGFloat) -> CGFloat { min(natural, max(available, 320)) }
    /// A quiet window may not become key by itself: macOS sometimes makes the only window of a
    /// freshly launched background app key, which takes the keyboard from the app in front.
    /// The first click in the window ends the quiet state and gives it focus normally.
    private(set) var quiet = false
    override var canBecomeKey: Bool { !quiet }
    override var canBecomeMain: Bool { !quiet }
    override func sendEvent(_ event: NSEvent) {
        if quiet, event.type == .leftMouseDown || event.type == .rightMouseDown {
            quiet = false
            NSApp.activate()
            makeKeyAndOrderFront(nil)
        }
        super.sendEvent(event)
    }
    func show(_ focus: AfterUpdateFocus) {
        switch focus {
        case .activate: quiet = false; AppWindows.present(self)
        case .quiet: quiet = true; orderFrontRegardless()
        }
    }
    func windowWillClose(_ notification: Notification) { closed() }
}

/// Follows the app's appearance and increased contrast; the checkbox is the model's setting.
private struct UpdateCompleteContent: View {
    let version: String
    let page: ReleaseNotesPage?
    @ObservedObject var model: UpdateModel
    var scrolls = false
    let done: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    var body: some View {
        UpdateCompleteView(version: version, page: page, icon: NSApp.applicationIconImage, ink: Ink(scheme, contrast),
                           showAfter: $model.showAfterUpdates, done: done, scrolls: scrolls)
    }
}
