import AppKit
import SwiftUI

// Update controls (plan 5.2), written to .build/snapshots in light and dark: Settings > General >
// Updates with every status line, the note and checks off; the footer's update control quiet,
// teal, downloading and waiting, next to the monitoring actions at the 542 pt minimum width;
// About's status line; the badged menu bar icons at 1x and 2x; the teal menu row.

@MainActor
private func save<V: View>(_ root: V, _ title: String, dark: Bool, size: CGSize? = nil) throws {
    let folder = URL(fileURLWithPath: ".build/snapshots", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let host = NSHostingView(rootView: root)
    let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    window.contentView = host
    window.setContentSize(size ?? host.fittingSize)
    window.layoutIfNeeded()
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.15))
    let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
    host.cacheDisplay(in: host.bounds, to: bitmap)
    try bitmap.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent(title + ".png"))
    print(title, host.bounds)
}

@MainActor
func updateSnapshots(prefs: Preferences, display: Display, keys: Shortcuts, icon: NSImage) throws {
    let (defaults, cleanup) = scratchDefaults()
    defer { cleanup() }
    defaults.set(true, forKey: SetupState.completedKey)
    let login = FakeLogin()
    login.status = .enabled
    let switches = UpdatePreferences(defaults: defaults, info: [UpdateStore.checksKey: true, UpdateStore.installKey: true])
    let general = GeneralSettings(defaults: defaults, login: login, needsMove: { false }, updates: switches)
    let model = UpdateModel(store: UpdateStore(defaults: defaults), runningBuild: 6, runningVersion: "1.0.1")
    let offer = UpdateOffer(build: 7, version: "1.0.2", critical: false, found: Date())
    let today = Calendar.current.date(bySettingHour: 9, minute: 41, second: 0, of: Date())!
    display.text = ""

    func settings(_ page: Int, _ height: CGFloat = 652, width: CGFloat = 542) -> some View {
        SettingsView(prefs: prefs, display: display, keys: keys, icon: icon, page: page, general: general, version: "1.0.1 (6)", updates: model)
            .frame(width: width, height: height)
    }
    func card(_ dark: Bool) -> some View {
        let ink = Ink(dark ? .dark : .light, .standard)
        return UpdatesCard(general: general, updates: model, ink: ink).frame(width: 494).padding(24).background(ink.canvas)
    }

    for dark in [false, true] {
        prefs.appearance = dark ? .dark : .light
        let tag = (dark ? "dark" : "light") + "-updates"
        display.service = .init()
        // The whole General page, tall enough to show the Updates card, with the one-time note.
        model.preview(phase: .idle, lastCheck: UpdateCheckRecord(date: today, result: .noUpdate), notice: true)
        try save(settings(3, 820), tag + "-general-note", dark: dark)
        // Every status line, and daily checks off.
        let states: [(String, UpdatePhase, UpdateCheckRecord?, Int, Bool)] = [
            ("not-checked", .idle, nil, 0, false),
            ("latest", .idle, UpdateCheckRecord(date: today, result: .noUpdate), 0, false),
            ("offline", .idle, UpdateCheckRecord(date: today, result: .offline), 0, false),
            ("rejected", .idle, UpdateCheckRecord(date: today, result: .updateRejected), 0, false),
            ("ready", .ready(offer, held: true), nil, 0, false),
            ("failed-once", .ready(offer, held: true), UpdateCheckRecord(date: today, result: .installFailed), 1, true),
            ("failed-twice", .ready(offer, held: true), UpdateCheckRecord(date: today, result: .installFailed), 2, true),
            ("installed", .idle, UpdateCheckRecord(date: today, result: .installed, version: "1.0.1"), 0, false),
        ]
        for (name, phase, last, attempts, failed) in states {
            model.preview(phase: phase, lastCheck: last, attempts: attempts, failed: failed)
            try save(card(dark), tag + "-card-" + name, dark: dark)
        }
        // The app's folder became read-only after the update was staged (Astra 1).
        model.preview(phase: .ready(offer, held: true), clickPending: true, blocker: .notWritable)
        try save(card(dark), tag + "-card-not-writable", dark: dark)
        general.checkDaily = false
        model.preview(phase: .idle, lastCheck: UpdateCheckRecord(date: today, result: .noUpdate))
        try save(card(dark), tag + "-card-checks-off", dark: dark)
        general.checkDaily = true

        // The footer: quiet with monitoring off and on, before setup (disabled), teal with both
        // monitoring actions at 542 pt, downloading, and each waiting reason.
        model.preview(phase: .idle, lastCheck: UpdateCheckRecord(date: today, result: .noUpdate))
        try save(settings(4), tag + "-footer-quiet-off", dark: dark)
        display.service = ServiceState(mode: .automatic, detail: "Watching Skydive")
        try save(settings(4), tag + "-footer-quiet-on", dark: dark)
        model.preview(phase: .idle, started: false, canCheck: false)
        display.service = .init()
        try save(settings(4), tag + "-footer-unavailable", dark: dark)
        var paused = ServiceState(mode: .automatic, detail: "Watching Skydive")
        paused.micApp = "Zoom"
        paused.micAlways = true
        display.service = paused
        model.preview(phase: .ready(offer, held: true))
        try save(settings(4), tag + "-footer-teal-542", dark: dark)
        display.service = ServiceState(mode: .automatic, detail: "Watching Skydive")
        model.preview(phase: .downloading(offer))
        try save(settings(4), tag + "-footer-downloading", dark: dark)
        for blocker in [UpdateBlocker.answer, .skydiveOverlay, .microphone, .setupGuide, .window, .voiceFiles, .recording, .notWritable] {
            model.preview(phase: .ready(offer, held: true), clickPending: true, blocker: blocker)
            try save(settings(4), tag + "-footer-waiting-" + blocker.rawValue, dark: dark)
        }
        model.preview(phase: .restarting(offer))
        try save(settings(4), tag + "-footer-restarting", dark: dark)
    }
    display.service = .init()

    // The badged menu bar icons, at 1x and 2x, on a light and a dark bar: plain and badged,
    // outline and filled, tinted as the menu bar tints templates.
    for (dark, scale) in [(false, 1), (false, 2), (true, 1), (true, 2)] {
        let s = CGFloat(scale), width = 4 * 33 * s, height = 24 * s
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(width), pixelsHigh: Int(height), bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 32)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        (dark ? NSColor(white: 0.16, alpha: 1) : NSColor(white: 0.93, alpha: 1)).setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        for (i, image) in [VoiceIcon.outline, VoiceIcon.outlineBadged, VoiceIcon.filled, VoiceIcon.filledBadged].enumerated() {
            let tinted = NSImage(size: image.size, flipped: false) { rect in
                image.draw(in: rect)
                (dark ? NSColor.white : NSColor.black).set()
                rect.fill(using: .sourceAtop)
                return true
            }
            tinted.draw(in: NSRect(x: (CGFloat(i) * 33 + 6) * s, y: 3 * s, width: 21 * s, height: 18 * s))
        }
        NSGraphicsContext.restoreGraphicsState()
        let folder = URL(fileURLWithPath: ".build/snapshots", isDirectory: true)
        try rep.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent("\(dark ? "dark" : "light")-updates-icons-\(scale)x.png"))
    }

    // The menu's update row on a stand-in menu: teal with its symbol, and plain while highlighted.
    for dark in [false, true] {
        let teal = Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(red: 0x72 / 255, green: 0xdf / 255, blue: 0xcd / 255, alpha: 1)
                : NSColor(red: 0x07 / 255, green: 0x5e / 255, blue: 0x57 / 255, alpha: 1)
        })
        let menu = VStack(alignment: .leading, spacing: 0) {
            Text("Screen Recording settings…").padding(.horizontal, 12).frame(height: 22, alignment: .leading)
            HStack(spacing: 6) {
                Image(systemName: "arrow.down.circle.fill").foregroundStyle(teal)
                Text("Update to 1.0.2…").foregroundStyle(teal)
            }.padding(.horizontal, 12).frame(height: 22, alignment: .leading)
            HStack(spacing: 6) {
                Image(systemName: "arrow.down.circle.fill")
                Text("Update to 1.0.2…")
            }.foregroundStyle(.white).padding(.horizontal, 12).frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
                .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 4)).padding(.horizontal, 5)
            Divider().padding(.vertical, 4)
            Text("Quit Skydive Voice").padding(.horizontal, 12).frame(height: 22, alignment: .leading)
        }
        .font(.system(size: 13)).frame(width: 260, alignment: .leading).padding(.vertical, 5)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .padding(16).background(dark ? Color(white: 0.1) : Color(white: 0.85))
        try save(menu, (dark ? "dark" : "light") + "-updates-menu-row", dark: dark)
    }

    // What's new: the sheet with the repository's notes (1.0.1 and 1.0.0), the same with the most
    // earlier versions it shows, About with its What's new button, and the menu's quiet row.
    let repo = ReleaseNotes.load(URL(fileURLWithPath: "docs/release-notes", isDirectory: true))
    let page = ReleaseNotes.page(repo, running: "1.0.1")!
    let many = ReleaseNotesPage(current: ReleaseNote(version: "1.0.4", summary: "Small fixes.", items: [
        "Answers with long lists read more smoothly.", "The playback pill remembers its place on each display.",
        "Settings opens faster on Macs with many audio devices.",
    ]), earlier: [ReleaseNote(version: "1.0.3", summary: "The Setup Guide checks your headphones before Try it.", items: []),
                  ReleaseNote(version: "1.0.2", summary: "History search finds accented words.", items: [])] + page.earlier)
    for dark in [false, true] {
        prefs.appearance = dark ? .dark : .light
        let tag = (dark ? "dark" : "light") + "-whats-new"
        let ink = Ink(dark ? .dark : .light, .standard)
        try save(WhatsNewView(page: page, ink: ink) {}, tag + "-sheet", dark: dark)
        try save(WhatsNewView(page: many, ink: ink) {}, tag + "-sheet-earlier", dark: dark)
        model.preview(phase: .idle, lastCheck: UpdateCheckRecord(date: today, result: .noUpdate))
        display.service = .init()
        try save(SettingsView(prefs: prefs, display: display, keys: keys, icon: icon, page: 4, general: general, version: "1.0.1 (6)",
                              updates: model, notes: page).frame(width: 542, height: 652), tag + "-about", dark: dark)
        let menu = VStack(alignment: .leading, spacing: 0) {
            Text("Copy Skydive instructions").padding(.horizontal, 12).frame(height: 22, alignment: .leading)
            Text("What’s new in 1.0.1…").padding(.horizontal, 12).frame(height: 22, alignment: .leading)
            Text("Check for Updates…").padding(.horizontal, 12).frame(height: 22, alignment: .leading)
            Divider().padding(.vertical, 4)
            Text("Quit Skydive Voice").padding(.horizontal, 12).frame(height: 22, alignment: .leading)
        }
        .font(.system(size: 13)).frame(width: 260, alignment: .leading).padding(.vertical, 5)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .padding(16).background(dark ? Color(white: 0.1) : Color(white: 0.85))
        try save(menu, tag + "-menu-row", dark: dark)
    }

    // Update complete after an update: with the repository's notes, and for a version without notes.
    for dark in [false, true] {
        prefs.appearance = dark ? .dark : .light
        let tag = (dark ? "dark" : "light") + "-update-complete"
        let ink = Ink(dark ? .dark : .light, .standard)
        var on = true
        let checkbox = Binding(get: { on }, set: { on = $0 })
        try save(UpdateCompleteView(version: "1.0.1", page: page, icon: icon, ink: ink, showAfter: checkbox), tag, dark: dark)
        try save(UpdateCompleteView(version: "1.0.2", page: nil, icon: icon, ink: ink, showAfter: .constant(false)), tag + "-no-notes", dark: dark)
    }
    print("PASS update snapshots written")
}
