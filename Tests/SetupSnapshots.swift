import AppKit
import SwiftUI

/// Renders every Setup Guide step and state, and the Help window, in Light and Dark
/// under .build/snapshots/setup-*.png and help-*.png.
@MainActor
func setupSnapshots() throws {
    let folder = URL(fileURLWithPath:".build/snapshots",isDirectory:true)
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
    func save<V:View>(_ root:V,_ name:String,dark:Bool) throws {
        let host = NSHostingView(rootView:root)
        let window = NSWindow(contentRect:.zero,styleMask:.borderless,backing:.buffered,defer:false)
        window.appearance = NSAppearance(named:dark ? .darkAqua : .aqua)
        window.contentView = host
        window.setContentSize(host.fittingSize)
        window.layoutIfNeeded()
        let bitmap = host.bitmapImageRepForCachingDisplay(in:host.bounds)!
        host.cacheDisplay(in:host.bounds,to:bitmap)
        try bitmap.representation(using:.png,properties:[:])!.write(to:folder.appendingPathComponent(name+".png"))
    }
    let icon = NSImage(contentsOfFile:"Assets/AppIcon.icns")!
    let suite = "skydive-voice-snapshots-\(UUID().uuidString)"
    defer {UserDefaults(suiteName:suite)?.removePersistentDomain(forName:suite)}
    let installer = VoiceInstaller(root:FileManager.default.temporaryDirectory.appendingPathComponent("skydive-voice-none"))
    let display = Display()
    display.status = "Kokoro ready"
    var count = 0

    // Fixed outputs, so previews never show this Mac's own device names.
    let headphones = OutputInfo(uid:"preview-headphones",name:"External Headphones",kind:.headphones)
    let speakers = OutputInfo(uid:"preview-speakers",name:"MacBook Pro Speakers",kind:.speaker)
    // Bluetooth or USB: Core Audio can't say whether it's headphones (INS-01).
    let unknown = OutputInfo(uid:"preview-bluetooth",name:"Conference Speaker",kind:.unknown)
    typealias Scene = (name:String,step:SetupGuideModel.Step,setup:(SetupGuideModel) -> Void)
    func scenes(upgrading:Bool) -> [Scene] {[
        ("move",.move,{_ in installer.preview(.missing)}),
        ("welcome",.welcome,{_ in}),
        ("voice",.voice,{_ in installer.preview(.missing)}),
        ("voice-progress",.voice,{_ in installer.preview(.installing,received:41_300_000)}),
        ("voice-failed",.voice,{_ in installer.preview(.failed(VoiceInstallError.offline.message))}),
        ("voice-ready",.voice,{_ in installer.preview(.installed)}),
        ("permission",.permission,{$0.permission = false}),
        ("permission-asked",.permission,{$0.permission = false;$0.askedPermission = true}),
        // Check again: "Checking…" for a moment, then what it found.
        ("permission-checking",.permission,{$0.permission = false;$0.askedPermission = true;$0.checking = true}),
        ("permission-still-off",.permission,{$0.permission = false;$0.askedPermission = true;$0.checkResult = .stillOff}),
        // macOS has the switch on, this run sees it after a relaunch.
        ("permission-relaunch",.permission,{$0.permission = false;$0.askedPermission = true;$0.probeGranted = true}),
        // Asked before the relaunch and still off: an older copy's switch, with the reset.
        ("permission-stale",.permission,{$0.permission = false;$0.askedEarlier = true}),
        // Seen on in the earlier run: the reset leads (Opus F6).
        ("permission-stale-seen",.permission,{$0.permission = false;$0.askedEarlier = true;$0.seenEarlier = true}),
        ("permission-reset-done",.permission,{$0.permission = false;$0.askedPermission = true;$0.checkResult = .resetDone}),
        ("permission-reset-failed",.permission,{$0.permission = false;$0.askedEarlier = true;$0.checkResult = .resetFailed}),
        ("permission-on",.permission,{$0.permission = true}),
        ("instructions",.instructions,{$0.copied = false}),
        ("test",.test,{_ in installer.preview(.installed)}),
        ("test-cold",.test,{$0.tested = true;display.status = "Warming up Kokoro"}),
        ("try-idle",.tryIt,{$0.tryIt = .idle;display.status = "Kokoro ready"}),
        ("try-watching",.tryIt,{$0.tryIt = .watching}),
        ("try-heard",.tryIt,{$0.tryIt = .heard("Two plus two is four.",spoken:true)}),
        // Played, but its audio was not confirmed: I heard it (Astra 7).
        ("try-unconfirmed",.tryIt,{ model in
            model.tryIt = .heard("Two plus two is four.",spoken:false)
            model.speak = {_,_,_ in 41}
            model.playHeard(on:"preview-headphones")
            model.playback(.ended(Utterance(id:41,text:"x",uuid:nil,automatic:false),audible:false))
        }),
        ("try-playing",.tryIt,{ model in
            model.tryIt = .heard("Two plus two is four.",spoken:false)
            model.speak = {_,_,_ in 42}
            model.playHeard(on:"preview-headphones")
        }),
        // An answer without the marker, said within seconds while still listening (Opus F5).
        ("try-unmarked",.tryIt,{$0.tryIt = .unmarked}),
        ("try-play",.tryIt,{$0.tryIt = .heard("Two plus two is four.",spoken:false)}),
        ("try-play-speakers",.tryIt,{$0.output = {speakers};$0.refreshOutput();$0.tryIt = .heard("Two plus two is four.",spoken:false)}),
        ("try-no-voice",.tryIt,{$0.tryIt = .problem(.noVoice)}),
        ("test-speakers",.test,{$0.output = {speakers};$0.refreshOutput();installer.preview(.installed)}),
        ("try-play-unknown",.tryIt,{$0.output = {unknown};$0.refreshOutput();$0.tryIt = .heard("Two plus two is four.",spoken:false)}),
        ("test-unknown",.test,{$0.output = {unknown};$0.refreshOutput();installer.preview(.installed)}),
        ("try-marker",.tryIt,{$0.tryIt = .problem(.noMarker)}),
        ("try-not-running",.tryIt,{$0.tryIt = .problem(.notRunning)}),
        ("done",.done,{$0.permission = true;installer.preview(.installed)}),
        ("done-approved",.done,{$0.permission = true;$0.general.approve(headphones);installer.preview(.installed)}),
        ("done-missing",.done,{$0.permission = false;installer.preview(.missing)}),
        // FINAL-01: only Screen Recording missing; the footer says Finish later and only closes.
        ("done-no-permission",.done,{$0.permission = false;installer.preview(.installed)}),
    ].filter {!upgrading || ["welcome","permission","instructions"].contains($0.name)}}

    for upgrading in [false,true] {
        let defaults = UserDefaults(suiteName:suite)!
        defaults.removePersistentDomain(forName:suite)
        if upgrading {defaults.set(1.25,forKey:"speed")}
        for scene in scenes(upgrading:upgrading) {
            let model = SetupGuideModel(defaults:defaults,needsMove:scene.step == .move,
                                        general:GeneralSettings(defaults:defaults,login:FakeLogin(),needsMove:{scene.step == .move},
                                                                        // As the app's Info.plist: updates on by default.
                                                                        updates:UpdatePreferences(defaults:defaults,info:[UpdateStore.checksKey:true,UpdateStore.installKey:true])))
            model.voiceReady = {installer.installed}
            model.checkPermission = {model.permission}
            model.output = {headphones}
            scene.setup(model)
            model.show(scene.step)
            scene.setup(model)
            for dark in [false,true] {
                let view = SetupGuideView(model:model,installer:installer,display:display,icon:icon,coldStart:{true})
                try save(view,"setup-\(upgrading ? "upgrade-" : "")\(scene.name)-\(dark ? "dark" : "light")",dark:dark)
                count += 1
            }
        }
    }

    let help = TroubleshootingModel()
    help.snapshot = {
        var d = Diagnostics()
        d.skydiveVersion = "26.1220.1003000"
        d.skydiveInstalled = true
        d.skydiveRunning = true
        d.skydiveVerified = true
        d.permission = true
        d.captureStatus = "Waiting for a visible Skydive window"
        d.voiceStatus = "Kokoro ready"
        d.voiceFiles = VoiceFiles.files.count
        return d
    }
    help.noticeActive = {true}
    help.lastNote = {LastNote(at:Date(timeIntervalSince1970:1_800_000_000),outcome:.skipped(.unmarked))}
    help.output = {("Headphones",true)}
    help.refresh()
    for dark in [false,true] {
        help.removed = nil
        try save(TroubleshootingView(model:help),"help-\(dark ? "dark" : "light")",dark:dark)
        help.removed = .removed
        try save(TroubleshootingView(model:help),"help-removed-\(dark ? "dark" : "light")",dark:dark)
        count += 2
    }
    print("PASS \(count) Setup Guide and Help previews")
}
