import AppKit
import SwiftUI

// Synthetic previews of the History window and the new Settings pages.
// Written to .build/snapshots next to the existing previews.

@MainActor
private func render<V:View>(_ root:V,_ title:String,dark:Bool,size:CGSize? = nil) throws {
    let folder = URL(fileURLWithPath:".build/snapshots",isDirectory:true)
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
    let host = NSHostingView(rootView:root)
    let window = NSWindow(contentRect:.zero,styleMask:.borderless,backing:.buffered,defer:false)
    window.appearance = NSAppearance(named:dark ? .darkAqua : .aqua)
    window.contentView = host
    window.setContentSize(size ?? host.fittingSize)
    window.layoutIfNeeded()
    RunLoop.current.run(until:Date(timeIntervalSinceNow:0.15))
    let bitmap = host.bitmapImageRepForCachingDisplay(in:host.bounds)!
    host.cacheDisplay(in:host.bounds,to:bitmap)
    try bitmap.representation(using:.png,properties:[:])!.write(to:folder.appendingPathComponent(title+".png"))
    print(title,host.bounds)
}

@MainActor
func extraSnapshots(prefs:Preferences,display:Display,keys:Shortcuts,icon:NSImage) throws {
    let (defaults,cleanup) = scratchDefaults()
    defer {cleanup()}
    defaults.set(true,forKey:SetupState.completedKey)
    let login = FakeLogin()
    login.status = .enabled
    let general = GeneralSettings(defaults:defaults,login:login)
    display.text = ""
    display.service = .init()

    // Settings: General and About, light and dark.
    for dark in [false,true] {
        prefs.appearance = dark ? .dark : .light
        let tag = dark ? "dark" : "light"
        var waiting = ServiceState()
        waiting.waiting = true
        waiting.hint = "Automatic replies turn on when you open Skydive."
        display.service = waiting
        try render(SettingsView(prefs:prefs,display:display,keys:keys,icon:icon,page:3,general:general,version:"1.0.0 (5)")
            .frame(width:542,height:652),tag+"-general",dark:dark)
        display.service = .init()
        try render(SettingsView(prefs:prefs,display:display,keys:keys,icon:icon,page:4,general:general,version:"1.0.0 (5)",updatesAvailable:true)
            .frame(width:542,height:652),tag+"-about",dark:dark)
    }
    // Mic pause with both actions, and the always-allowed list.
    general.allowMicApp("com.obsproject.obs-studio",name:"OBS")
    general.allowMicApp("com.example.podcast-recorder",name:"Podcast Recorder")
    var micPaused = ServiceState(mode:.automatic,detail:"Watching Skydive")
    micPaused.micApp = "Zoom"
    micPaused.micAlways = true
    display.service = micPaused
    for dark in [false,true] {
        prefs.appearance = dark ? .dark : .light
        try render(SettingsView(prefs:prefs,display:display,keys:keys,icon:icon,page:3,general:general,version:"1.0.0 (5)")
            .frame(width:542,height:820),(dark ? "dark" : "light")+"-mic-paused",dark:dark)
    }
    general.removeMicApp("com.obsproject.obs-studio")
    general.removeMicApp("com.example.podcast-recorder")
    display.service = .init()
    // Login item waiting for approval.
    let approval = FakeLogin()
    approval.status = .requiresApproval
    let needs = GeneralSettings(defaults:defaults,login:approval)
    prefs.appearance = .light
    try render(SettingsView(prefs:prefs,display:display,keys:keys,icon:icon,page:3,general:needs,version:"1.0.0 (5)")
        .frame(width:542,height:652),"light-general-approval",dark:false)
    try render(SettingsView(prefs:prefs,display:display,keys:keys,icon:icon,page:3,general:general,version:"1.0.0 (5)")
        .frame(width:542,height:820),"light-general-full",dark:false)

    // Playback: approved outputs list. Footer: one-click speaker prompt.
    general.approve(OutputInfo(uid:"AIRPODS-UID",name:"AirPods Pro",kind:.unknown))
    general.approve(OutputInfo(uid:"BuiltInHeadphoneOutputDevice",name:"External Headphones",kind:.headphones))
    var ask = ServiceState(mode:.manual,detail:"Watching Skydive")
    let speakers = OutputInfo(uid:"BuiltInSpeakerDevice",name:"MacBook Pro Speakers",kind:.speaker)
    ask.askOutput = speakers.name
    ask.hint = speakers.promptTitle + " " + speakers.promptDetail
    display.service = ask
    for dark in [false,true] {
        prefs.appearance = dark ? .dark : .light
        let root = SettingsView(prefs:prefs,display:display,keys:keys,icon:icon,page:0,general:general,version:"1.0.0 (5)")
        try render(root.frame(width:542,height:652),(dark ? "dark" : "light")+"-playback-outputs",dark:dark)
    }
    // The same page scrolled to the list, as a tall render.
    prefs.appearance = .light
    try render(SettingsView(prefs:prefs,display:display,keys:keys,icon:icon,page:0,general:general,version:"1.0.0 (5)")
        .frame(width:542,height:820),"light-playback-outputs-full",dark:false)
    try render(SettingsView(prefs:prefs,display:display,keys:keys,icon:icon,page:2,general:general,version:"1.0.0 (5)")
        .frame(width:542,height:760),"light-setup-topics",dark:false)
    display.service = .init()

    // History window with realistic sample data.
    let folder = scratchFolder()
    defer {try? FileManager.default.removeItem(at:folder)}
    let archive = HistoryArchive(location:folder,prepare:{try AppSupport.ensurePrivateDirectory($0)},defaults:defaults)
    var calendar = Calendar.current
    calendar.timeZone = .current
    let now = calendar.date(bySettingHour:17,minute:5,second:0,of:Date())!
    func at(_ days:Int,_ hour:Int,_ minute:Int)->Date {
        calendar.date(bySettingHour:hour,minute:minute,second:0,of:calendar.date(byAdding:.day,value:-days,to:now)!)!
    }
    var notes:[(UUID,String)] = []
    var spoken:[UUID] = []
    func add(_ text:String,_ date:Date,topic:String? = nil,note:String? = nil,said:Bool = true) {
        let id = archive.record(text,topic:topic,at:date,skydive:nil)
        if let note {notes.append((id,note))}
        if said {spoken.append(id)}
    }
    add("It looks like rain on Saturday morning, then clear skies by the afternoon.",at(0,16,41),topic:"Weekend weather",note:"Will it rain this weekend?")
    add("Bring a light jacket. Sunday looks dry and warm, around 68 degrees.",at(0,16,43),topic:"Weekend weather")
    add("Sunset on Saturday is at 4:52, so plan the hike to finish before then.",at(0,16,46),said:false)
    archive.closeSession()
    add("Click Share in the upper right corner, next to the comments icon.",at(0,9,12),note:"Where is the share button?")
    add("Your next meeting starts at 2:30 in the small conference room.",at(0,9,15),said:false)
    archive.closeSession()
    add("Use about 15 grams of coffee for every 250 grams of water.",at(1,8,3),topic:"Pour-over coffee")
    add("Pour slowly in circles and let it bloom for 30 seconds before the second pour.",at(1,8,5),topic:"Pour-over coffee")
    archive.closeSession()
    add("Press Command, Shift and 4, then drag to capture part of the screen.",at(1,14,20),note:"How do I take a screenshot?")
    archive.closeSession()
    add("Paris is the capital of France, on the river Seine.",at(4,11,30))
    add("The Louvre is closed on Tuesdays.",at(4,11,33),said:false)
    archive.closeSession()
    add("A haiku has three lines with five, seven and five syllables.",at(12,20,10),topic:"Poetry forms")
    archive.closeSession()
    add("The project budget left for December is about 1,200 dollars.",at(40,10,0),topic:"December budget")
    archive.flush()
    for (id,note) in notes {archive.setNote(id,note)}
    for id in spoken {archive.markSpoken(id)}
    archive.flush()

    func model(_ source:HistoryArchive,ready:Bool = true)->HistoryModel {
        let m = HistoryModel(settings:general,archive:source)
        m.now = {now}
        m.voiceCheck = {ready}
        m.reload()
        return m
    }
    let size = CGSize(width:920,height:620)
    for dark in [false,true] {
        prefs.appearance = dark ? .dark : .light
        let m = model(archive)
        m.entry = m.selected?.answers.first?.id
        try render(HistoryView(model:m,settings:general,display:display).frame(width:size.width,height:size.height),(dark ? "dark" : "light")+"-history",dark:dark,size:size)
    }
    prefs.appearance = .light
    let searching = model(archive)
    searching.query = "coffee pour"
    try render(HistoryView(model:searching,settings:general,display:display).frame(width:size.width,height:size.height),"light-history-search",dark:false,size:size)
    let none = model(archive)
    none.query = "zeppelin"
    try render(HistoryView(model:none,settings:general,display:display).frame(width:size.width,height:size.height),"light-history-no-results",dark:false,size:size)
    let voiceless = model(archive,ready:false)
    try render(HistoryView(model:voiceless,settings:general,display:display).frame(width:size.width,height:size.height),"light-history-voice-missing",dark:false,size:size)

    let emptyFolder = scratchFolder()
    defer {try? FileManager.default.removeItem(at:emptyFolder)}
    let empty = HistoryArchive(location:emptyFolder,prepare:{try AppSupport.ensurePrivateDirectory($0)},defaults:defaults)
    for dark in [false,true] {
        prefs.appearance = dark ? .dark : .light
        try render(HistoryView(model:model(empty),settings:general,display:display).frame(width:size.width,height:size.height),(dark ? "dark" : "light")+"-history-empty",dark:dark,size:size)
    }
    prefs.appearance = .light
    general.saveHistory = false
    try render(HistoryView(model:model(empty),settings:general,display:display).frame(width:size.width,height:size.height),"light-history-off",dark:false,size:size)
    let paused = model(archive)
    try render(HistoryView(model:paused,settings:general,display:display).frame(width:size.width,height:size.height),"light-history-saving-off",dark:false,size:size)
    general.saveHistory = true
    // INS-06: setup not finished yet: History and Save history say saving starts after setup.
    defaults.set(false,forKey:SetupState.completedKey)
    general.reload()
    try render(HistoryView(model:model(empty),settings:general,display:display).frame(width:size.width,height:size.height),"light-history-before-setup",dark:false,size:size)
    try render(SettingsView(prefs:prefs,display:display,keys:keys,icon:icon,page:3,general:general,version:"1.0.0 (5)")
        .frame(width:542,height:900),"light-general-before-setup",dark:false)
    defaults.set(true,forKey:SetupState.completedKey)
    general.reload()
    print("PASS History window, General, About, approval, outputs and topic previews")
}

