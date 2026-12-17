import AppKit
import Combine
import SwiftUI

struct SettingsView:View {
    @ObservedObject var prefs:Preferences
    @ObservedObject var display:Display
    @ObservedObject var keys:Shortcuts
    let icon:NSImage
    /// General first, as the tab row shows it (Neon 3 #2): Settings opens on the page where the
    /// one-time update note is.
    @State var page = SettingsView.firstPage
    @ObservedObject var general:GeneralSettings = .shared
    var version = AppInfo.version
    /// Updates: the footer's bottom-left button, Settings > General > Updates and About.
    @ObservedObject var updates:UpdateModel = Updates.shared.model
    /// About's What's new: this version's release notes (nil without them).
    var notes:ReleaseNotesPage? = Updates.shared.whatsNew.page
    @State private var copied = false
    @State private var compactCopied = false
    @State private var topicCopied = false
    @Environment(\.voiceHighContrast) private var highContrast
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    private var ink:Ink {Ink(scheme,highContrast ? .increased : contrast)}
    private var bodyText:Font {.system(size:15,weight:.medium)}
    private var hint:Font {.system(size:13)}
    // Page numbers stay stable (0 Playback, 1 Shortcuts, 2 Setup); General is
    // shown first, as on most Mac apps.
    static let firstPage = 3
    private let sections = ["Playback","Shortcuts","Setup","General","About"]
    private let order = [3,0,1,2,4]
    private let side:CGFloat = 24

    var body:some View {
        VStack(spacing:0) {
            header
            if page == 1 {
            Text(keys.problem.isEmpty ? Shortcuts.hint : keys.problem)
                .font(.system(size:14)).foregroundStyle(keys.problem.isEmpty ? ink.detail : ink.warning)
                .fixedSize(horizontal:false,vertical:true)
                .frame(maxWidth:.infinity,alignment:.leading)
                .padding(.horizontal,side).padding(.top,16)
            }
            ScrollView {
                VStack(alignment:.leading,spacing:16) {
                    if page == 0 {playback}
                    else if page == 1 {shortcuts}
                    else if page == 2 {setup}
                    else if page == 3 {GeneralPane(general:general,updates:updates,ink:ink)}
                    else {AboutPane(ink:ink,version:version,updateStatus:UpdateCopy.status(updates.state),notes:notes,
                                    openedNotes:{Updates.shared.whatsNew.opened();Updates.shared.complete.cancel()})}
                }.frame(maxWidth:.infinity,alignment:.leading).padding(.horizontal,side).padding(.vertical,18)
            }.id(page).scrollBounceBehavior(.basedOnSize)
            footer
        }
        .font(bodyText).foregroundStyle(ink.ink)
        .frame(minWidth:VoiceStyle.settingsWidth,idealWidth:VoiceStyle.settingsWidth,maxWidth:660,
               minHeight:460,idealHeight:652,maxHeight:820)
        .background(ink.canvas).tint(ink.accent)
        .onChange(of:page) {keys.cancel();copied = false;compactCopied = false;topicCopied = false}
        .onDisappear {keys.cancel()}
    }

    private var header:some View {
        VStack(spacing:17) {
            HStack(spacing:10) {
                Image(nsImage:icon).resizable().frame(width:62,height:62).accessibilityHidden(true)
                VStack(alignment:.leading,spacing:3) {
                    Text("Skydive Voice").font(.system(size:22,weight:.bold))
                    Text(display.text.isEmpty ? "Kokoro  ·  Heart  ·  On this Mac" : display.status)
                        .font(hint).foregroundStyle(ink.detail)
                }
                Spacer()
                Button {
                    if display.text.isEmpty {display.preview()} else {display.action(.stop)}
                } label: {
                    Label(display.text.isEmpty ? "Test voice" : "Stop",systemImage:display.text.isEmpty ? "play.fill" : "stop.fill")
                }.buttonStyle(CapsuleAction(ink:ink)).help("Play or stop a local voice sample")
            }
            HStack(spacing:6) {
                HStack(spacing:2) {
                    ForEach(order,id:\.self) { i in
                        Button {page = i} label:{
                            Text(sections[i])
                                .font(.system(size:14,weight:page == i ? .semibold : .medium))
                                .padding(.horizontal,10).frame(height:33)
                                .background(Capsule().fill(page == i ? ink.surface : Color.clear))
                                .overlay(Capsule(style:.circular).strokeBorder(page == i ? ink.border : .clear))
                                .contentShape(Capsule())
                        }.buttonStyle(.plain).accessibilityAddTraits(page == i ? .isSelected : [])
                    }
                }.padding(3).background(ink.well,in:Capsule()).fixedSize()
                Spacer(minLength:0)
                Menu {
                    Picker("Appearance",selection:$prefs.appearance) {
                        ForEach(VoiceAppearance.allCases,id:\.self) { choice in
                            Label(choice.rawValue,systemImage:choice.symbol).tag(choice)
                        }
                    }.pickerStyle(.inline)
                } label:{
                    HStack(spacing:6) {
                        Image(systemName:prefs.appearance.symbol)
                        Text(prefs.appearance.rawValue)
                        Image(systemName:"chevron.up.chevron.down").font(.caption)
                    }.font(.system(size:14,weight:.medium)).padding(.horizontal,10).frame(height:34)
                        .background(ink.surface,in:Capsule()).overlay(Capsule().strokeBorder(ink.line))
                }.menuStyle(.borderlessButton).menuIndicator(.visible).fixedSize()
                    .accessibilityLabel("Appearance").accessibilityValue(prefs.appearance.rawValue).help("Light, Dark or System appearance")
            }
        }.padding(.top,14).padding(.horizontal,side)
    }

    private func card<Content:View>(@ViewBuilder _ content:()->Content)->some View {
        VStack(alignment:.leading,spacing:0) {content()}
            .frame(maxWidth:.infinity,alignment:.leading)
            .padding(.horizontal,18).padding(.vertical,6)
            .background(ink.surface,in:RoundedRectangle(cornerRadius:17))
            .overlay(RoundedRectangle(cornerRadius:17).strokeBorder(ink.line))
    }
    private var rule:some View {Rectangle().fill(ink.line).frame(height:1).accessibilityHidden(true)}
    private func row<T:View>(_ symbol:String,_ title:String, @ViewBuilder _ control:()->T)->some View {
        HStack(spacing:10) {
            Image(systemName:symbol).frame(width:21).foregroundStyle(ink.detail).accessibilityHidden(true)
            Text(title)
            Spacer()
            control()
        }.frame(minHeight:52)
    }
    private var playback:some View {
        Group {
            card {
                HStack {
                    Label("Speaking speed",systemImage:"waveform").font(.system(size:16,weight:.semibold))
                    Spacer()
                    if abs(prefs.speed-1) > 0.001 {
                        Button("Reset") {prefs.speed = 1}.buttonStyle(.plain).foregroundStyle(ink.accent)
                            .font(.system(size:14,weight:.medium)).help("Return to normal speed")
                    }
                    Text(VoiceStyle.speedLabel(prefs.speed)).monospacedDigit().font(.system(size:22,weight:.semibold,design:.rounded))
                        .foregroundStyle(ink.accent).padding(.leading,4)
                }.frame(height:48)
                HStack(spacing:12) {
                    Text("0.75×")
                    Slider(value:Binding(get:{prefs.speed},set:{prefs.speed = ($0*20).rounded()/20}),in:VoiceStyle.speeds) {Text("Speaking speed")}
                        .labelsHidden().frame(height:24)
                        .overlay(SpeedTrack(speed:prefs.speed,ink:ink))
                        .accessibilityValue(VoiceStyle.speedLabel(prefs.speed))
                        .accessibilityAdjustableAction {prefs.adjust($0 == .increment ? 0.05 : -0.05)}
                        .onKeyPress(.leftArrow) {prefs.adjust(-0.05);return .handled}
                        .onKeyPress(.rightArrow) {prefs.adjust(0.05);return .handled}
                    Text("3×")
                }.font(hint).foregroundStyle(ink.detail).padding(.bottom,15)
                rule
                row("goforward","Skip interval") {
                    HStack(spacing:2) {
                        ForEach(VoiceStyle.skips,id:\.self) { n in
                            let selected = prefs.skip == n
                            Button {prefs.skip = n} label:{
                                Text("\(n)s").font(.system(size:14,weight:.semibold)).monospacedDigit()
                                    .foregroundStyle(selected ? ink.onAccent : ink.ink)
                                    .frame(width:47,height:30)
                                    .background(Capsule().fill(selected ? ink.accent : .clear)).contentShape(Capsule())
                            }.buttonStyle(.plain).accessibilityLabel("Skip \(n) seconds")
                                .accessibilityAddTraits(selected ? .isSelected : [])
                        }
                    }.padding(3).background(ink.well,in:Capsule())
                }
            }
            card {
                row("play.rectangle","Show playback pill") {
                    Toggle("Show playback pill",isOn:$prefs.pill).labelsHidden()
                }
                if prefs.pill {
                    rule
                    row("text.bubble","Show reply text") {
                        Toggle("Show reply text",isOn:$prefs.captions).labelsHidden()
                    }
                    rule
                    row("rectangle.inset.bottomleft.filled","Position") {
                        Picker("Position",selection:$prefs.placement) {
                            ForEach(Placement.allCases,id:\.self) {Text($0.rawValue).tag($0)}
                        }.labelsHidden().fixedSize().controlSize(.large)
                    }
                }
            }.toggleStyle(VoiceSwitch(ink:ink))
            outputs
            HStack(alignment:.top,spacing:9) {
                Image(systemName:"headphones")
                Text("Use headphones so Skydive doesn’t hear its own replies.")
                    .fixedSize(horizontal:false,vertical:true)
            }.font(.system(size:14)).foregroundStyle(ink.detail).padding(.horizontal,4)
        }
    }
    // Outputs allowed for automatic speech, by stable device UID.
    private var outputs:some View {
        card {
            HStack {
                Label("Outputs for automatic replies",systemImage:"checkmark.circle").font(.system(size:16,weight:.semibold))
                Spacer()
            }.frame(height:48)
            if general.approved.isEmpty {
                Text("None yet. The first time automatic replies start on an output, you get a one-click OK.")
                    .font(hint).foregroundStyle(ink.detail).fixedSize(horizontal:false,vertical:true).padding(.bottom,14)
            }
            ForEach(general.approved) { output in
                rule
                HStack(spacing:10) {
                    Image(systemName:"speaker.wave.2").frame(width:21).foregroundStyle(ink.detail).accessibilityHidden(true)
                    Text(output.name).lineLimit(1)
                    Spacer()
                    Button("Remove") {general.remove(output.uid)}
                        .buttonStyle(.plain).font(.system(size:14,weight:.medium)).foregroundStyle(ink.accent)
                        .accessibilityLabel("Remove \(output.name)")
                }.frame(minHeight:46)
            }
        }
    }

    private var shortcuts:some View {
        Group {
            card {
                ForEach(VoiceAction.allCases) { action in
                    if action != .stop {rule}
                    HStack(spacing:10) {
                        Image(systemName:action.symbol).foregroundStyle(ink.detail).frame(width:20).accessibilityHidden(true)
                        Text(action.title)
                        Spacer()
                        Button {keys.record(action)} label:{
                            Text(keys.recording == action ? "Press keys…" : keys.keys[action.id]?.display ?? "Record")
                                .frame(minWidth:86)
                        }.buttonStyle(CapsuleAction(ink:ink,primary:keys.recording == action))
                            .accessibilityLabel("Change shortcut for \(action.title)")
                            .accessibilityValue(keys.keys[action.id]?.display ?? "Unassigned")
                        if keys.keys[action.id] != nil {
                            Button {keys.assign(nil,to:action)} label:{
                                Image(systemName:"xmark.circle").frame(width:30,height:32).contentShape(Rectangle())
                            }.buttonStyle(.plain).foregroundStyle(ink.detail)
                                .help("Clear shortcut").accessibilityLabel("Clear shortcut for \(action.title)")
                        } else {Color.clear.frame(width:30,height:32).accessibilityHidden(true)}
                    }.frame(height:44)
                }
            }
        }
    }
    private func step(_ number:String,_ title:String,_ detail:String)->some View {
        HStack(alignment:.top,spacing:12) {
            Text(number).font(.system(size:14,weight:.semibold)).frame(width:26,height:26)
                .background(ink.well,in:Circle())
            VStack(alignment:.leading,spacing:6) {
                Text(title).font(.system(size:15,weight:.semibold))
                Text(detail).font(.system(size:14)).foregroundStyle(ink.detail).lineSpacing(2)
                    .fixedSize(horizontal:false,vertical:true)
            }
        }.padding(.vertical,14)
    }
    private var setup:some View {
        Group {
            card {
                step("1","Add the instructions once","In ChatGPT Settings → Skydive → Custom instructions, append the copied text and save. Skip this if replies already work.")
                Button {display.copy(false);copied = true;compactCopied = false} label:{
                    Label(copied ? "Instructions copied" : "Copy Skydive instructions",systemImage:copied ? "checkmark" : "doc.on.doc")
                }.buttonStyle(CapsuleAction(ink:ink)).padding(.leading,38).padding(.bottom,14)
                rule
                if general.autoStart {
                    step("2","Open Skydive","Automatic replies turn on when Skydive opens. The first time, click OK to speak on your output. If macOS asks, allow Screen Recording for Skydive Voice.")
                } else {
                    step("2","Start automatic replies","Confirm your audio output. If macOS asks, allow Screen Recording for Skydive Voice, then reopen the app.")
                }
                rule
                step("3","Ask Skydive a question","Try “What’s two plus two?” The voice reads only the answer between the reply markers. Drawings alone stay quiet.")
            }
            VoiceFilesCard(ink:ink) // Release: download or remove the voice files (VoiceFilesCard.swift)
            DisclosureGroup("Optional compact markers") {
                Text("To use [[Answer]] instead, replace the standard paragraph in Skydive. Keep your existing instructions if they work.")
                    .font(hint).foregroundStyle(ink.detail).fixedSize(horizontal:false,vertical:true)
                Button {display.copy(true);copied = false;compactCopied = true} label:{
                    Label(compactCopied ? "Compact instructions copied" : "Copy compact instructions",systemImage:compactCopied ? "checkmark" : "doc.on.doc")
                }
                    .buttonStyle(CapsuleAction(ink:ink))
            }.padding(.horizontal,6)
            DisclosureGroup("Optional topic labels") {
                Text("Adds a short topic line above each answer. History uses it as the title. It is never read aloud. To use it, replace the standard paragraph in Skydive with this version.")
                    .font(hint).foregroundStyle(ink.detail).fixedSize(horizontal:false,vertical:true)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(topicInstructionText(),forType:.string)
                    copied = false;compactCopied = false;topicCopied = true
                } label:{
                    Label(topicCopied ? "Topic instructions copied" : "Copy instructions with topics",systemImage:topicCopied ? "checkmark" : "doc.on.doc")
                }
                    .buttonStyle(CapsuleAction(ink:ink))
            }.padding(.horizontal,6)
        }
    }
    private var footer:some View {
        let state = display.service
        return VStack(alignment:.leading,spacing:7) {
            HStack(spacing:10) {
                VStack(alignment:.leading,spacing:5) {
                    HStack(spacing:7) {
                        Image(systemName:state.failure != nil ? "exclamationmark.triangle.fill" : !state.micApp.isEmpty ? "pause.circle.fill" :
                                !state.askOutput.isEmpty ? "hand.raised.circle.fill" : state.canDisable ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(state.failure != nil ? ink.warning : !state.micApp.isEmpty ? ink.detail :
                                state.canDisable ? ink.accent : ink.detail)
                        Text(state.label).font(.system(size:15,weight:.semibold))
                    }
                    Text(state.explanation).font(hint).foregroundStyle(ink.detail)
                        .fixedSize(horizontal:false,vertical:true)
                }
                Spacer(minLength:0)
                Button(state.actionTitle,action:display.primaryAction(for:state))
                    .buttonStyle(CapsuleAction(ink:ink,primary:true)).fixedSize()
            }
            // Bottom left, always: the update control (U26). Right: the monitoring actions when
            // shown. Narrow windows move "Always allow…" to its own line, then stack the rest.
            let always = state.canDisable && state.failure == nil && state.micAlways
            ViewThatFits(in:.horizontal) {
                HStack(spacing:12) {
                    updateControl
                    Spacer(minLength:8)
                    if state.canDisable && state.failure != nil {Text(state.mode.rawValue).foregroundStyle(ink.detail)}
                    if always {allowAlways(state)}
                    if state.canDisable {turnOff}
                }
                VStack(alignment:.leading,spacing:6) {
                    HStack(spacing:12) {
                        updateControl
                        Spacer(minLength:8)
                        if state.canDisable {turnOff}
                    }
                    if always {allowAlways(state).frame(maxWidth:.infinity,alignment:.trailing)}
                }
                VStack(alignment:.leading,spacing:6) {
                    updateControl
                    if state.canDisable {turnOff.frame(maxWidth:.infinity,alignment:.trailing)}
                    if always {allowAlways(state).frame(maxWidth:.infinity,alignment:.trailing)}
                }
            }.font(hint)
        }.padding(.horizontal,side).padding(.vertical,15).background(ink.surface)
        .overlay(alignment:.top) {rule}
    }
}

extension SettingsView {
    /// Quiet "Check for Updates" while nothing is offered; a small filled teal "Update to 1.0.2"
    /// once one is (U15, U26); the same capsule, disabled, while it downloads, restarts or waits.
    @ViewBuilder fileprivate var updateControl:some View {
        let model = updates.state
        let offered = model.phase.showsUpdate && !model.clickPending
        let busy = model.clickPending || {
            switch model.phase {case .downloading, .restarting: return true; default: return false}
        }()
        if busy {
            // Downloading, restarting or waiting: a quiet status capsule in readable text, not a
            // faded button.
            Label(UpdateCopy.footerTitle(model),systemImage:"hourglass").lineLimit(1)
                .font(.system(size:13,weight:.semibold)).foregroundStyle(ink.detail)
                .padding(.horizontal,12).frame(minHeight:28).background(ink.well,in:Capsule()).fixedSize()
                .help(UpdateCopy.help(model)).accessibilityElement(children:.combine)
        } else if offered {
            Button {updates.click()} label:{
                Label(UpdateCopy.footerTitle(model),systemImage:"arrow.down.circle.fill").lineLimit(1)
            }
            .buttonStyle(CapsuleAction(ink:ink,primary:true,compact:true)).fixedSize()
            .disabled(!updates.actionable)
            .help(UpdateCopy.help(model))
            .accessibilityLabel(UpdateCopy.accessibilityLabel(model))
            .accessibilityHint(UpdateCopy.accessibilityHint(model))
        } else {
            Button {updates.click()} label:{
                Label(UpdateCopy.check,systemImage:"arrow.triangle.2.circlepath").lineLimit(1)
            }
            .buttonStyle(.plain).font(.system(size:13)).foregroundStyle(ink.detail).fixedSize()
            .disabled(!updates.actionable)
            .help(updates.started ? UpdateCopy.checkHelp : UpdateCopy.unavailableHelp)
        }
    }
    fileprivate var turnOff:some View {
        Button("Turn off and clear recent answers") {display.disable()}
            .buttonStyle(.plain).foregroundStyle(ink.accent)
    }
    // Bound to the app this footer was drawn with (INS-02).
    fileprivate func allowAlways(_ state:ServiceState)->some View {
        Button("Always allow while \(state.micApp) uses the mic",action:display.allowMicAlwaysAction(for:state))
            .buttonStyle(.plain).foregroundStyle(ink.accent).fontWeight(.semibold)
            .help("Automatic speech keeps playing while this app uses the microphone. Remove it in Settings, General.")
    }
}

final class PreferencesWindow:NSWindow {
    let keys:Shortcuts
    /// The "Screen Recording needed" footer checks by itself while Settings is on screen.
    private var access:AccessWatch?
    private var serviceChanges:AnyCancellable?
    init(_ prefs:Preferences,_ display:Display,_ keys:Shortcuts,general:GeneralSettings = .shared) {
        self.keys = keys
        super.init(contentRect:.zero,styleMask:[.titled,.closable,.miniaturizable,.resizable],backing:.buffered,defer:false)
        title = "Skydive Voice Settings"
        isReleasedWhenClosed = false
        let host = NSHostingView(rootView:SettingsView(prefs:prefs,display:display,keys:keys,icon:NSApp.applicationIconImage,general:general))
        contentView = host
        setContentSize(NSSize(width:VoiceStyle.settingsWidth,height:min(652,(NSScreen.main?.visibleFrame.height ?? 730)-48)))
        center()
        let watch = AccessWatch(window:self,needed:{[weak display] in display?.service.failure == .permission},
                                onScreen:{[weak self] in self.map {$0.isVisible && !$0.isMiniaturized} ?? false},
                                check:{[weak display] in display?.recheckAccess()})
        access = watch
        // @Published reports before the change lands: look once it has.
        serviceChanges = display.$service.receive(on:RunLoop.main).sink {[weak watch] _ in watch?.update()}
    }
    override func resignKey() {keys.cancel();super.resignKey()}
    private var closing:NSObjectProtocol?
    /// The one-time update note counts as seen once its card is on screen (UpdatesCard), not when
    /// Settings opens on another page; it stays until this window closes (U22, Neon 3 #2).
    func show() {
        if closing == nil {
            closing = NotificationCenter.default.addObserver(forName:NSWindow.willCloseNotification,object:self,queue:.main) { _ in
                MainActor.assumeIsolated {Updates.shared.model.settingsClosed()}
            }
        }
        AppWindows.present(self)
        access?.update()
    }
}

