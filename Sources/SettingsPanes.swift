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
    @ObservedObject var updates:UpdateModel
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
                SettingsRow(ink:ink,symbol:"phone",title:SettingsCopy.pauseForCalls) {
                    Toggle(SettingsCopy.pauseForCalls,isOn:$general.pauseForMic).labelsHidden()
                }
                Text(SettingsCopy.pauseForCallsHint)
                    .font(.system(size:13)).foregroundStyle(ink.detail).fixedSize(horizontal:false,vertical:true)
                    .padding(.leading,31).padding(.bottom,14).padding(.top,-6)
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
            SettingsHeading(ink:ink,title:"Updates").padding(.top,6)
            UpdatesCard(general:general,updates:updates,ink:ink)
        }
        .toggleStyle(VoiceSwitch(ink:ink))
        .onAppear {general.refreshLogin()}
        // Back from System Settings > Login Items: the notice shows what is true now (Neon 3).
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.didBecomeActiveNotification)) {_ in general.refreshLogin()}
    }

    // Call apps that never pause automatic speech ("Always allow").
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

// MARK: - Updates

/// Settings > General > Updates (U25): the two switches, the one-time 1.0.1 note (U22) and the
/// status line, never "up to date" without a check that found nothing (U27).
struct UpdatesCard:View {
    @ObservedObject var general:GeneralSettings
    @ObservedObject var updates:UpdateModel
    let ink:Ink
    var body:some View {
        card.onAppear {updates.noticeSeen()}
    }
    private var card:some View {
        SettingsCard(ink:ink) {
            if updates.notice {
                HStack(alignment:.top,spacing:9) {
                    Image(systemName:"info.circle").foregroundStyle(ink.accent).frame(width:21).accessibilityHidden(true)
                    Text(UpdateCopy.notice).font(.system(size:13)).fixedSize(horizontal:false,vertical:true)
                }.padding(.vertical,12)
                SettingsRule(ink:ink)
            }
            SettingsRow(ink:ink,symbol:"arrow.triangle.2.circlepath",title:UpdateCopy.checksTitle) {
                Toggle(UpdateCopy.checksTitle,isOn:$general.checkDaily).labelsHidden()
            }
            SettingsRule(ink:ink)
            SettingsRow(ink:ink,symbol:"arrow.down.circle",title:UpdateCopy.installTitle) {
                Toggle(UpdateCopy.installTitle,isOn:Binding(get:{general.checkDaily && general.installUpdates},
                                                         set:{general.installUpdates = $0}))
                    .labelsHidden().disabled(!general.checkDaily)
            }
            Text(general.checkDaily ? UpdateCopy.installHint : UpdateCopy.checksOffHint)
                .font(.system(size:13)).foregroundStyle(ink.detail).fixedSize(horizontal:false,vertical:true)
                .padding(.leading,31).padding(.bottom,14).padding(.top,-6)
            SettingsRule(ink:ink)
            // The same setting as Update complete's "Show this after updates" checkbox.
            SettingsRow(ink:ink,symbol:"sparkles",title:UpdateCompleteCopy.showAfterSetting) {
                Toggle(UpdateCompleteCopy.showAfterSetting,isOn:$updates.showAfterUpdates).labelsHidden()
            }
            SettingsRule(ink:ink)
            HStack(alignment:.top,spacing:10) {
                Image(systemName:updates.phase.showsUpdate ? "arrow.down.circle.fill" : "clock")
                    .frame(width:21).foregroundStyle(updates.phase.showsUpdate ? ink.accent : ink.detail).accessibilityHidden(true)
                Text(UpdateCopy.status(updates.state)).font(.system(size:13)).foregroundStyle(ink.detail)
                    .fixedSize(horizontal:false,vertical:true)
            }.padding(.vertical,13).accessibilityElement(children:.combine)
        }.toggleStyle(VoiceSwitch(ink:ink))
    }
}

// MARK: - About

struct AboutPane:View {
    let ink:Ink
    var version = AppInfo.version
    var open:(URL)->Void = {NSWorkspace.shared.open($0)}
    /// The update status line, as Settings > General shows it (U27). The update button itself
    /// lives at the bottom of Settings and in the menu.
    var updateStatus = "Not checked yet."
    /// This version's release notes and up to three earlier ones, for What's new (nil: none).
    var notes: ReleaseNotesPage? = nil
    /// What's new was opened: the menu's row goes.
    var openedNotes: () -> Void = {}
    @State var showingNotes = false

    var body:some View {
        Group {
            SettingsCard(ink:ink) {
                SettingsRow(ink:ink,symbol:"info.circle",title:"Version") {
                    HStack(spacing:14) {
                        if let notes {
                            Button {showingNotes = true;openedNotes()} label:{Text("What’s new")}
                                .buttonStyle(.plain).font(.system(size:14,weight:.medium)).foregroundStyle(ink.accent)
                                .help("What’s new in \(notes.current.version) and earlier updates")
                                .accessibilityLabel("What’s new in \(notes.current.version)")
                        }
                        Text(version).monospacedDigit().foregroundStyle(ink.detail).textSelection(.enabled)
                    }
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
                        Text(AboutCopy.privacy)
                            .font(.system(size:14)).foregroundStyle(ink.detail).lineSpacing(2)
                            .fixedSize(horizontal:false,vertical:true)
                    }
                }.padding(.vertical,14)
            }
            Text("Not affiliated with OpenAI. ChatGPT and Skydive are trademarks of OpenAI.")
                .font(.system(size:12)).foregroundStyle(ink.detail).fixedSize(horizontal:false,vertical:true)
                .padding(.horizontal,4)
        }
        .sheet(isPresented:$showingNotes) {
            if let notes {WhatsNewView(page:notes,ink:ink) {showingNotes = false}}
        }
    }

    private func link(_ title:String,symbol:String,_ url:URL)->some View {
        Button {open(url)} label:{Label(title,systemImage:symbol)}
            .buttonStyle(CapsuleAction(ink:ink)).help(Links.label(url))
            .accessibilityAddTraits(.isLink).accessibilityHint(Links.label(url))
    }

    // MARK: Updates
    @ViewBuilder private var updatesRow:some View {
        SettingsRule(ink:ink)
        HStack(alignment:.top,spacing:10) {
            Image(systemName:"arrow.triangle.2.circlepath").frame(width:21).foregroundStyle(ink.detail).accessibilityHidden(true)
            VStack(alignment:.leading,spacing:3) {
                Text("Updates")
                Text(updateStatus).font(.system(size:13)).foregroundStyle(ink.detail).fixedSize(horizontal:false,vertical:true)
            }
            Spacer(minLength:0)
        }.padding(.vertical,13).accessibilityElement(children:.combine)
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

/// About's privacy line. Answers and history never leave the Mac; the daily update check is the
/// one thing that goes online, so the line says so (Neon 3).
/// The call guard's setting (lead decision, fix round 2): only calls pause automatic speech.
enum SettingsCopy {
    static let pauseForCalls = "Pause during calls"
    static let pauseForCallsHint = "Automatic replies wait while FaceTime, Zoom, Teams or another call app uses the mic. Recorders, dictation and Skydive’s own listening never pause them."
}

enum AboutCopy {
    static let privacy = "Your answers and history stay on this Mac. No account, and nothing is uploaded. The voice runs locally, and the app reads only Skydive’s marked notes. Once a day it asks GitHub for a newer version, unless you turn update checks off in General."
}
