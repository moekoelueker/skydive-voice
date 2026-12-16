import AppKit
import SwiftUI

// Shared building blocks that match the Playback card style in Settings.swift.
struct SettingsCard<Content:View>:View {
    let ink:Ink
    @ViewBuilder let content:Content
    var body:some View {
        VStack(alignment:.leading,spacing:0) {content}
            .frame(maxWidth:.infinity,alignment:.leading)
            .padding(.horizontal,18).padding(.vertical,6)
            .background(ink.surface,in:RoundedRectangle(cornerRadius:17))
            .overlay(RoundedRectangle(cornerRadius:17).strokeBorder(ink.line))
    }
}
struct SettingsRule:View {
    let ink:Ink
    var body:some View {Rectangle().fill(ink.line).frame(height:1).accessibilityHidden(true)}
}
struct SettingsRow<Control:View>:View {
    let ink:Ink
    let symbol:String
    let title:String
    @ViewBuilder let control:Control
    var body:some View {
        HStack(spacing:10) {
            Image(systemName:symbol).frame(width:21).foregroundStyle(ink.detail).accessibilityHidden(true)
            Text(title).fixedSize(horizontal:false,vertical:true)
            Spacer(minLength:8)
            control
        }.frame(minHeight:52)
    }
}
struct SettingsHeading:View {
    let ink:Ink
    let title:String
    var body:some View {
        Text(title).font(.system(size:13,weight:.semibold)).foregroundStyle(ink.detail)
            .padding(.leading,6).padding(.bottom,-6).accessibilityAddTraits(.isHeader)
    }
}

// MARK: - General

struct GeneralPane:View {
    @ObservedObject var general:GeneralSettings
    let ink:Ink
    @State private var confirmClear = false
    @State private var shorter:HistoryKeep?

    var body:some View {
        Group {
            SettingsHeading(ink:ink,title:"Start")
            SettingsCard(ink:ink) {
                SettingsRow(ink:ink,symbol:"power",title:"Open at login") {
                    Toggle("Open at login",isOn:Binding(get:{general.openAtLogin == .on || general.openAtLogin == .needsApproval},
                                                        set:{general.setOpenAtLogin($0)}))
                        .labelsHidden().disabled(general.openAtLogin == .unavailable || (!general.setupComplete && general.openAtLogin == .off))
                }
                if general.openAtLogin == .needsApproval || general.openAtLogin == .unavailable || !general.loginProblem.isEmpty {
                    loginNotice.padding(.bottom,12)
                } else if !general.setupComplete && general.openAtLogin == .off {
                    Text("Available once setup is finished.")
                        .font(.system(size:13)).foregroundStyle(ink.detail).fixedSize(horizontal:false,vertical:true)
                        .padding(.leading,31).padding(.bottom,14).padding(.top,-6)
                }
                SettingsRule(ink:ink)
                SettingsRow(ink:ink,symbol:"bolt",title:"Turn on automatic replies when Skydive opens") {
                    Toggle("Turn on automatic replies when Skydive opens",isOn:$general.autoStart).labelsHidden()
                }
                Text("Speaks only on outputs you approved. Locking your Mac, sleep or a new output pauses it.")
                    .font(.system(size:13)).foregroundStyle(ink.detail).fixedSize(horizontal:false,vertical:true)
                    .padding(.leading,31).padding(.bottom,14).padding(.top,-6)
                SettingsRule(ink:ink)
                SettingsRow(ink:ink,symbol:"mic.slash",title:"Pause while another app uses the mic") {
                    Toggle("Pause while another app uses the mic",isOn:$general.pauseForMic).labelsHidden()
                }
                if !general.micAllowed.isEmpty {micAllowList}
            }
            SettingsHeading(ink:ink,title:"History").padding(.top,6)
            SettingsCard(ink:ink) {
                SettingsRow(ink:ink,symbol:"clock.arrow.circlepath",title:"Save history") {
                    Toggle("Save history",isOn:$general.saveHistory).labelsHidden()
                }
                if !general.setupComplete && general.saveHistory {
                    Text("Starts once setup is finished.")
                        .font(.system(size:13)).foregroundStyle(ink.detail).fixedSize(horizontal:false,vertical:true)
                        .padding(.leading,31).padding(.bottom,14).padding(.top,-6)
                }
                SettingsRule(ink:ink)
                SettingsRow(ink:ink,symbol:"calendar",title:"Keep history") {
                    Picker("Keep history",selection:Binding(get:{general.keep},set:{ value in
                        if value.shortens(general.keep) {shorter = value} else {general.setKeep(value)}
                    })) {
                        ForEach(HistoryKeep.allCases) {Text($0.title).tag($0)}
                    }.labelsHidden().fixedSize().controlSize(.large)
                }
                SettingsRule(ink:ink)
                HStack(spacing:10) {
                    Button {general.openHistory()} label:{
                        Label("Open History…",systemImage:"clock")
                    }.buttonStyle(CapsuleAction(ink:ink))
                    Spacer()
                    Button("Clear all history…") {confirmClear = true}
                        .buttonStyle(.plain).font(.system(size:14,weight:.medium)).foregroundStyle(ink.warning)
                }.padding(.vertical,12)
            }
            // `presenting:` hands the button the period the alert opened for, so the
            // deletion happens even if dismissing clears `shorter` first.
            .alert("Keep only the last \(shorter?.title ?? "")?",isPresented:Binding(get:{shorter != nil},set:{if !$0 {shorter = nil}}),
                   presenting:shorter) { value in
                Button("Delete Older Answers",role:.destructive) {
                    general.setKeep(value)
                    shorter = nil
                }
                Button("Cancel",role:.cancel) {shorter = nil}
            } message: { value in
                Text("Saved answers older than \(value.title) are removed from this Mac now.")
            }
            .alert("Clear all history?",isPresented:$confirmClear) {
                Button("Clear History",role:.destructive) {general.clearHistory()}
                Button("Cancel",role:.cancel) {}
            } message: {
                Text("Every saved answer and question is removed from this Mac. You can’t undo this.")
            }
            HStack(alignment:.top,spacing:9) {
                Image(systemName:"lock").accessibilityHidden(true)
                Text("History stays on this Mac and isn’t included in Time Machine backups. Audio and screen images are never saved.")
                    .fixedSize(horizontal:false,vertical:true)
            }.font(.system(size:14)).foregroundStyle(ink.detail).padding(.horizontal,4)
        }
        .toggleStyle(VoiceSwitch(ink:ink))
        .onAppear {general.refreshLogin()}
    }

    // Apps that never pause automatic speech (recorders, streaming tools).
    private var micAllowList:some View {
        VStack(alignment:.leading,spacing:0) {
            Text("Always allowed").font(.system(size:13,weight:.semibold)).foregroundStyle(ink.detail)
                .padding(.bottom,4).accessibilityAddTraits(.isHeader)
            ForEach(general.micAllowed) { app in
                HStack(spacing:9) {
                    AppIcon(bundle:app.bundle).frame(width:20,height:20).accessibilityHidden(true)
                    Text(app.name).lineLimit(1)
                    Spacer()
                    Button("Remove") {general.removeMicApp(app.bundle)}
                        .buttonStyle(.plain).font(.system(size:14,weight:.medium)).foregroundStyle(ink.accent)
                        .accessibilityLabel("Remove \(app.name)")
                }.frame(minHeight:36)
            }
        }
        .padding(.leading,31).padding(.top,-4).padding(.bottom,10)
    }

    private var loginNotice:some View {
        HStack(alignment:.top,spacing:9) {
            Image(systemName:"exclamationmark.triangle.fill").foregroundStyle(ink.warning).accessibilityHidden(true)
            VStack(alignment:.leading,spacing:8) {
                Text(general.openAtLogin == .unavailable ? "macOS can’t open this copy at login. Move Skydive Voice to Applications and try again." :
                     general.loginProblem.isEmpty ? "Allow Skydive Voice in System Settings → General → Login Items." : general.loginProblem)
                    .font(.system(size:13)).foregroundStyle(ink.ink).fixedSize(horizontal:false,vertical:true)
                if general.openAtLogin != .unavailable {
                    Button("Open Login Items") {general.openLoginItems()}.buttonStyle(CapsuleAction(ink:ink))
                }
            }
        }.padding(.leading,2)
    }
}

// MARK: - About

struct AboutPane:View {
    let ink:Ink
    var version = AppInfo.version
    var open:(URL)->Void = {NSWorkspace.shared.open($0)}
    /// Sparkle's Check for Updates, the same action as the menu item. Updates run only
    /// from Applications once setup is done or skipped; until then the button is off.
    var canCheckForUpdates = false
    var checkForUpdates:()->Void = {}

    var body:some View {
        Group {
            SettingsCard(ink:ink) {
                SettingsRow(ink:ink,symbol:"info.circle",title:"Version") {
                    Text(version).monospacedDigit().foregroundStyle(ink.detail).textSelection(.enabled)
                }
                updatesRow
                SettingsRule(ink:ink)
                VStack(alignment:.leading,spacing:10) {
                    Text("Skydive Voice is free and open source.").font(.system(size:15,weight:.semibold))
                    HStack(spacing:8) {
                        link("View on GitHub",symbol:"chevron.left.forwardslash.chevron.right",Links.source)
                        link("Website",symbol:"globe",Links.website)
                    }
                }.padding(.vertical,14)
                SettingsRule(ink:ink)
                SettingsRow(ink:ink,symbol:"cup.and.saucer",title:"Enjoying it?") {
                    Button {open(Links.coffee)} label:{Text("Buy me a coffee")}
                        .buttonStyle(.plain).font(.system(size:14,weight:.medium)).foregroundStyle(ink.accent)
                        .accessibilityAddTraits(.isLink).help(Links.label(Links.coffee))
                }
            }
            SettingsCard(ink:ink) {
                HStack(alignment:.top,spacing:10) {
                    Image(systemName:"lock.shield").frame(width:21).foregroundStyle(ink.detail).accessibilityHidden(true)
                    VStack(alignment:.leading,spacing:6) {
                        Text("Private on this Mac").font(.system(size:15,weight:.semibold))
                        Text("Everything stays on this Mac. No account, and nothing is uploaded. The voice runs locally, and the app reads only Skydive’s marked notes.")
                            .font(.system(size:14)).foregroundStyle(ink.detail).lineSpacing(2)
                            .fixedSize(horizontal:false,vertical:true)
                    }
                }.padding(.vertical,14)
            }
            Text("Not affiliated with OpenAI. ChatGPT and Skydive are trademarks of OpenAI.")
                .font(.system(size:12)).foregroundStyle(ink.detail).fixedSize(horizontal:false,vertical:true)
                .padding(.horizontal,4)
        }
    }

    private func link(_ title:String,symbol:String,_ url:URL)->some View {
        Button {open(url)} label:{Label(title,systemImage:symbol)}
            .buttonStyle(CapsuleAction(ink:ink)).help(Links.label(url))
            .accessibilityAddTraits(.isLink).accessibilityHint(Links.label(url))
    }

    // MARK: Check for Updates
    @ViewBuilder private var updatesRow:some View {
        SettingsRule(ink:ink)
        SettingsRow(ink:ink,symbol:"arrow.triangle.2.circlepath",title:"Updates") {
            Button("Check for Updates…") {checkForUpdates()}
                .buttonStyle(CapsuleAction(ink:ink)).disabled(!canCheckForUpdates)
                .help(canCheckForUpdates ? "Signed updates from the GitHub releases"
                                         : "Available once Skydive Voice runs from Applications and setup is done")
        }
    }
}

// The app's own icon when it is installed, otherwise a neutral symbol.
private struct AppIcon:View {
    let bundle:String
    var body:some View {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier:bundle) {
            Image(nsImage:NSWorkspace.shared.icon(forFile:url.path)).resizable().interpolation(.high)
        } else {
            Image(systemName:"app.dashed").font(.system(size:15)).foregroundStyle(.secondary)
        }
    }
}
