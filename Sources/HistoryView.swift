import AppKit
import SwiftUI

// MARK: - Model

final class HistoryModel:ObservableObject {
    enum Confirm:Equatable {
        case entry(UUID), session(UUID)
    }
    @Published private(set) var sessions:[HistorySession] = []
    // Search results and groups are computed once per change, not per render.
    @Published private(set) var results:[HistorySession] = []
    @Published private(set) var groups:[HistoryGroup] = []
    @Published var query = "" {
        didSet {if oldValue != query {queryChanged()}}
    }
    /// Up to this many answers a search filters at once. A larger history is filtered off the
    /// main thread once typing pauses, so typing never freezes the window (Neon 4 #2).
    static let instantLimit = 500
    static let typingPause = 0.15
    private var filterWork:DispatchWorkItem?
    private var filterToken = 0
    @Published var selection:UUID?
    @Published var entry:UUID?
    @Published var editing:UUID?
    @Published var draft = ""
    @Published var renaming:UUID?
    @Published var renameText = ""
    @Published var confirm:Confirm?
    @Published var searchFocused = false
    @Published private(set) var voiceReady = true
    @Published private(set) var unavailable = false
    /// A deletion, retention prune or Clear all that did not finish (HistoryArchive.problem).
    @Published private(set) var problem:String?

    let settings:GeneralSettings
    var load:()->[HistorySession]
    var archive:HistoryArchive?
    var replay:(HistoryEntry)->Void = {_ in}
    var stop:()->Void = {}
    var forget:(UUID)->Void = {_ in}
    var voiceCheck:()->Bool = {true}
    var failedCheck:()->Bool = {false}
    var problemCheck:()->String? = {nil}
    /// Loads off the main thread; delivers on any queue. Set from the archive.
    var loadAsync:((@escaping ([HistorySession])->Void)->Void)?
    /// Called on main after each background reload is applied (tests count these).
    var reloaded:()->Void = {}
    private var loading = false
    private var reloadAgain = false
    /// Advanced by release() and by every synchronous reload: a background load started
    /// before then is dropped when it arrives, so closed windows stay empty and removed
    /// answers never come back from an older read (INS-10).
    private var generation = 0
    var now:()->Date = Date.init
    var copyText:(String)->Void = { text in
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text,forType:.string)
    }

    init(settings:GeneralSettings,archive:HistoryArchive?,load:(()->[HistorySession])? = nil) {
        self.settings = settings
        self.archive = archive
        self.load = load ?? { [weak archive, weak settings] in archive?.sessions(since:settings?.cutoff()) ?? [] }
        if load == nil, let archive {
            loadAsync = { [weak archive, weak settings] done in
                guard let archive else {done([]);return}
                archive.loadSessions(since:settings?.cutoff(),done)
            }
            problemCheck = { [weak archive] in archive?.problem }
        }
    }

    var hasHistory:Bool {!sessions.isEmpty}
    /// The warning banner: a removal or Clear all that did not finish stays visible in every
    /// state, the empty ones included (deleting the last answer, a search with no matches).
    /// Only the "can't be opened" page shows it in place instead.
    var banner:String? {unavailable && !hasHistory ? nil : problem}
    var ordered:[HistorySession] {groups.flatMap(\.sessions)}
    var selected:HistorySession? {
        let list = ordered
        return list.first {$0.id == selection} ?? list.first
    }
    var terms:[String] {HistorySearch.terms(query)}
    func full(_ id:UUID)->HistorySession? {sessions.first {$0.id == id}}

    func reload() {
        generation &+= 1
        loading = false
        reloadAgain = false
        sessions = load()
        voiceReady = voiceCheck()
        unavailable = failedCheck()
        problem = problemCheck()
        refilter()
    }
    // Archive changes while the window is open (a new answer, spoken, a note). Many in a
    // row cost one load: the read, the folding, search and grouping run off the main
    // thread, and main only swaps in the results. Falls back to reload() without an archive.
    func scheduleReload() {
        guard let loadAsync else {reload();return}
        if loading {reloadAgain = true;return}
        loading = true
        let query = self.query, now = self.now(), generation = self.generation
        loadAsync { [weak self] sessions in
            let results = HistorySearch.filter(sessions,query:query)
            let groups = HistoryGroup.make(results,now:now)
            DispatchQueue.main.async {
                guard let self, self.generation == generation else {return}
                self.loading = false
                self.sessions = sessions
                if self.query == query {
                    self.results = results
                    self.groups = groups
                    self.keepSelection()
                } else {self.refilter()}
                self.voiceReady = self.voiceCheck()
                self.unavailable = self.failedCheck()
                self.problem = self.problemCheck()
                self.reloaded()
                if self.reloadAgain {self.reloadAgain = false;self.scheduleReload()}
            }
        }
    }
    private func queryChanged() {
        guard sessions.reduce(0,{$0 + $1.answers.count}) > Self.instantLimit else {refilter();return}
        filterWork?.cancel()
        filterToken &+= 1
        let query = self.query, sessions = self.sessions, now = self.now(), token = filterToken
        let work = DispatchWorkItem {
            DispatchQueue.global(qos:.userInitiated).async {
                let results = HistorySearch.filter(sessions,query:query)
                let groups = HistoryGroup.make(results,now:now)
                DispatchQueue.main.async { [weak self] in
                    // A newer query, reload or release replaced this one.
                    guard let self, self.filterToken == token, self.query == query else {return}
                    self.results = results
                    self.groups = groups
                    self.keepSelection()
                }
            }
        }
        filterWork = work
        DispatchQueue.main.asyncAfter(deadline:.now()+Self.typingPause,execute:work)
    }
    private func refilter() {
        filterWork?.cancel()
        filterToken &+= 1
        results = HistorySearch.filter(sessions,query:query)
        groups = HistoryGroup.make(results,now:now())
        keepSelection()
    }
    // Closing the window drops the loaded text so idle memory stays flat, including a
    // question or title being typed, and any load still on its way (INS-10).
    func release() {
        generation &+= 1
        loading = false
        reloadAgain = false
        draft = ""
        renameText = ""
        sessions = []
        results = []
        groups = []
        query = ""
        selection = nil
        entry = nil
        editing = nil
        renaming = nil
        confirm = nil
    }
    private func keepSelection() {
        let list = ordered
        if !list.contains(where:{$0.id == selection}) {selection = list.first?.id}
        if let entry, !(selected?.answers.contains {$0.id == entry} ?? false) {self.entry = nil}
    }

    func select(_ id:UUID) {
        guard selection != id else {return}
        selection = id
        entry = nil
        editing = nil
    }
    func moveSession(_ step:Int) {
        let list = ordered
        guard !list.isEmpty else {return}
        let index = list.firstIndex {$0.id == selected?.id} ?? 0
        select(list[max(0,min(list.count-1,index+step))].id)
    }
    func moveEntry(_ step:Int) {
        guard let answers = selected?.answers, !answers.isEmpty else {return}
        guard let index = answers.firstIndex(where:{$0.id == entry}) else {
            entry = (step > 0 ? answers.first : answers.last)?.id
            return
        }
        entry = answers[max(0,min(answers.count-1,index+step))].id
    }
    var current:HistoryEntry? {selected?.answers.first {$0.id == entry}}

    func play(_ item:HistoryEntry) {
        entry = item.id
        guard voiceReady else {return}
        replay(item)
    }
    func copy(_ item:HistoryEntry) {entry = item.id;copyText(item.text)}
    func copyAll(_ session:HistorySession) {
        let lines = (full(session.id) ?? session).answers.map { item in
            [item.note.map {"Q: \($0)"}, item.text].compactMap {$0}.joined(separator:"\n")
        }
        copyText(([session.title] + lines).joined(separator:"\n\n"))
    }
    func beginNote(_ item:HistoryEntry) {
        entry = item.id
        draft = item.note ?? ""
        editing = item.id
    }
    func saveNote() {
        guard let id = editing else {return}
        editing = nil
        archive?.setNote(id,draft)
    }
    func cancelNote() {editing = nil}
    func beginRename(_ session:HistorySession) {
        // The whole session's title, also while a search shows only some answers.
        renameText = (full(session.id) ?? session).title
        renaming = session.id
    }
    func commitRename() {
        guard let id = renaming else {return}
        commitRename(id)
    }
    /// The alert passes the session it was opened for, so the rename never depends on
    /// whether SwiftUI cleared `renaming` before running the button.
    func commitRename(_ id:UUID) {
        guard let session = full(id) else {return}
        renaming = nil
        let text = renameText.trimmingCharacters(in:.whitespacesAndNewlines)
        archive?.rename(id,to:text.isEmpty || text == session.autoTitle ? nil : text)
    }
    func askDelete(_ target:Confirm) {confirm = target}
    func confirmDelete() {
        guard let target = confirm else {return}
        confirmDelete(target)
    }
    func confirmDelete(_ target:Confirm) {
        confirm = nil
        switch target {
        case let .entry(id):
            let answers = selected?.answers ?? []
            if let index = answers.firstIndex(where:{$0.id == id}) {
                let rest = answers.filter {$0.id != id}
                entry = rest.isEmpty ? nil : rest[min(index,rest.count-1)].id
            }
            // The question editor of a deleted answer closes, so the arrow keys work again (Neon 4 #7).
            if editing == id {editing = nil}
            forget(id)
            archive?.delete(id)
        case let .session(id):
            let list = ordered
            if let index = list.firstIndex(where:{$0.id == id}) {
                let rest = list.filter {$0.id != id}
                selection = rest.isEmpty ? nil : rest[min(index,rest.count-1)].id
            }
            if let editing, full(id)?.answers.contains(where:{$0.id == editing}) == true {self.editing = nil}
            for item in full(id)?.answers ?? [] {forget(item.id)}
            archive?.delete(session:id)
        }
    }
    var confirmTitle:String {
        switch confirm {
        case .session?: return "Delete this session?"
        default: return "Delete this answer?"
        }
    }
    var confirmMessage:String {
        if case let .session(id)? = confirm, let count = full(id)?.answers.count {
            return count == 1 ? "Its answer is removed from this Mac. You can’t undo this." :
                "All \(count) answers are removed from this Mac. You can’t undo this."
        }
        return "It is removed from this Mac. You can’t undo this."
    }
}

// MARK: - Formatting

enum HistoryFormat {
    static func time(_ date:Date)->String {date.formatted(date:.omitted,time:.shortened)}
    static func count(_ n:Int)->String {n == 1 ? "1 answer" : "\(n) answers"}
    static func rowDate(_ session:HistorySession,group:String)->String {
        switch group {
        case "Today","Yesterday": return time(session.ended)
        case "Previous 7 Days": return session.ended.formatted(.dateTime.weekday(.wide))
        default: return session.ended.formatted(.dateTime.month(.abbreviated).day().year())
        }
    }
    static func span(_ session:HistorySession)->String {
        let day = session.started.formatted(.dateTime.weekday(.wide).month(.wide).day())
        let start = time(session.started), end = time(session.ended)
        return start == end ? "\(day) · \(start)" : "\(day) · \(start) to \(end)"
    }
}

extension Ink {
    var highlight:Color {dark ? Color(red:0.52,green:0.42,blue:0.08) : Color(red:1,green:0.87,blue:0.42)}
    var selection:Color {accent.opacity(dark ? 0.26 : 0.13)}
    var sidebar:Color {dark ? Color(red:0.105,green:0.13,blue:0.137) : Color(red:0.925,green:0.945,blue:0.945)}
}

func highlighted(_ text:String,_ terms:[String],_ ink:Ink)->AttributedString {
    var result = AttributedString(text)
    for term in terms where !term.isEmpty {
        var start = text.startIndex
        while start < text.endIndex,
              let range = text.range(of:term,options:[.caseInsensitive,.diacriticInsensitive,.widthInsensitive],range:start..<text.endIndex) {
            // A lone combining mark (a dead key) matches nothing visible: an empty match never
            // moves on, so it ends the search for that term (Neon 4 #2).
            guard !range.isEmpty else {break}
            if let span = Range(range,in:result) {
                result[span].backgroundColor = ink.highlight
                result[span].foregroundColor = ink.ink
            }
            start = range.upperBound
        }
    }
    return result
}

// MARK: - Views

struct HistoryView:View {
    @ObservedObject var model:HistoryModel
    @ObservedObject var settings:GeneralSettings
    @ObservedObject var display:Display
    var playing:()->UUID? = {nil}
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.voiceHighContrast) private var highContrast
    @FocusState private var focus:Pane?
    @FocusState private var searchFocus:Bool
    enum Pane:Hashable {case sessions, answers}
    private var ink:Ink {Ink(scheme,highContrast ? .increased : contrast)}

    var body:some View {
        NavigationSplitView {
            sidebar.navigationSplitViewColumnWidth(min:220,ideal:262,max:360)
        } detail: {
            detail
        }
        .searchable(text:$model.query,placement:.toolbar,prompt:"Search answers, questions, titles")
        .searchFocused($searchFocus)
        .onChange(of:model.searchFocused) { if model.searchFocused {searchFocus = true;model.searchFocused = false} }
        .tint(ink.accent)
        .foregroundStyle(ink.ink)
        // `presenting:` hands each button the value the alert opened for, so Rename and
        // Delete work even if dismissing the alert clears the model's copy first.
        .alert("Rename session",isPresented:Binding(get:{model.renaming != nil},set:{if !$0 {model.renaming = nil}}),
               presenting:model.renaming) { id in
            TextField("Title",text:$model.renameText)
            Button("Rename") {model.commitRename(id)}.keyboardShortcut(.defaultAction)
            Button("Cancel",role:.cancel) {model.renaming = nil}
        } message: { _ in
            Text("Leave it as is or clear it to use the automatic title.")
        }
        .alert(model.confirmTitle,isPresented:Binding(get:{model.confirm != nil},set:{if !$0 {model.confirm = nil}}),
               presenting:model.confirm) { target in
            Button("Delete",role:.destructive) {model.confirmDelete(target)}
            Button("Cancel",role:.cancel) {model.confirm = nil}
        } message: { _ in
            Text(model.confirmMessage)
        }
    }

    // MARK: Sidebar

    private var sidebar:some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment:.leading,spacing:2) {
                    ForEach(model.groups) { group in
                        Text(group.title)
                            .font(.system(size:12,weight:.semibold)).foregroundStyle(ink.detail)
                            .padding(.horizontal,10).padding(.top,group.id == model.groups.first?.id ? 4 : 16).padding(.bottom,4)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(group.sessions) { session in
                            sessionRow(session,group:group.title).id(session.id)
                        }
                    }
                }.padding(.horizontal,10).padding(.vertical,10)
            }
            .onChange(of:model.selection) { if let id = model.selection {withAnimation(.easeOut(duration:0.15)) {proxy.scrollTo(id)}} }
        }
        .scrollBounceBehavior(.basedOnSize)
        .safeAreaInset(edge:.bottom,spacing:0) {
            if !settings.saveHistory && model.hasHistory {pausedNotice}
        }
        .background(ink.sidebar)
        .focusable()
        .focused($focus,equals:.sessions)
        .focusEffectDisabled()
        // Keys act only while the list itself has focus and no question is being edited.
        .onKeyPress(.upArrow) {guard sessionKeys else {return .ignored};model.moveSession(-1);return .handled}
        .onKeyPress(.downArrow) {guard sessionKeys else {return .ignored};model.moveSession(1);return .handled}
        .onKeyPress(.rightArrow) {guard sessionKeys else {return .ignored};focus = .answers;model.moveEntry(1);return .handled}
        .onKeyPress(keys:[.delete,.deleteForward]) { _ in
            guard sessionKeys else {return .ignored}
            if let id = model.selected?.id {model.askDelete(.session(id))}
            return .handled
        }
        .accessibilityLabel("Sessions")
    }

    private func sessionRow(_ session:HistorySession,group:String)->some View {
        let selected = model.selected?.id == session.id
        return VStack(alignment:.leading,spacing:3) {
            Text(highlighted(session.title,model.terms,ink))
                .font(.system(size:14,weight:.semibold)).lineLimit(1).truncationMode(.tail)
            Text("\(HistoryFormat.rowDate(session,group:group))  ·  \(HistoryFormat.count(session.answers.count))")
                .font(.system(size:12)).monospacedDigit().foregroundStyle(ink.detail).lineLimit(1)
        }
        .padding(.horizontal,10).padding(.vertical,8)
        .frame(maxWidth:.infinity,alignment:.leading)
        .background {
            RoundedRectangle(cornerRadius:10,style:.continuous).fill(selected ? ink.selection : .clear)
        }
        .overlay {
            if selected && focus == .sessions {
                RoundedRectangle(cornerRadius:10,style:.continuous).strokeBorder(ink.accent,lineWidth:1.5)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {model.select(session.id);focus = .sessions}
        .contextMenu {
            Button("Rename…") {model.beginRename(session)}
            Button("Copy All Answers") {model.copyAll(session)}
            Divider()
            Button("Delete Session…",role:.destructive) {model.askDelete(.session(session.id))}
        }
        .accessibilityElement(children:.combine)
        .accessibilityAddTraits(selected ? [.isButton,.isSelected] : .isButton)
        .accessibilityHint("Shows this session’s answers")
        .accessibilityAction {model.select(session.id)}
        .accessibilityAction(named:"Rename") {model.beginRename(session)}
        .accessibilityAction(named:"Delete") {model.askDelete(.session(session.id))}
    }

    private var pausedNotice:some View {
        HStack(alignment:.top,spacing:8) {
            Image(systemName:"pause.circle").foregroundStyle(ink.detail).accessibilityHidden(true)
            VStack(alignment:.leading,spacing:6) {
                Text("Saving is off. New answers are not kept.")
                    .font(.system(size:12)).foregroundStyle(ink.detail).fixedSize(horizontal:false,vertical:true)
                Button("Turn on saving") {settings.saveHistory = true}
                    .buttonStyle(.plain).font(.system(size:12,weight:.semibold)).foregroundStyle(ink.accent)
            }
        }
        .padding(12).frame(maxWidth:.infinity,alignment:.leading)
        .background(ink.sidebar)
        .overlay(alignment:.top) {Rectangle().fill(ink.line).frame(height:1)}
    }

    // MARK: Detail

    @ViewBuilder private var detail:some View {
        VStack(spacing:0) {
            if let banner = model.banner {notice(banner)}
            detailState.frame(maxWidth:.infinity,maxHeight:.infinity)
        }
        .frame(maxWidth:.infinity,maxHeight:.infinity)
        .background(ink.canvas)
    }
    @ViewBuilder private var detailState:some View {
        Group {
            if model.unavailable && !model.hasHistory {
                ContentUnavailableView {
                    Label("History can’t be opened",systemImage:"exclamationmark.triangle")
                } description: {
                    Text(model.problem ?? "Skydive Voice couldn’t open its history file. Speech still works.")
                }
            } else if !model.hasHistory {
                if !settings.setupComplete {
                    // INS-06: nothing is saved before setup is finished, where the history
                    // choice is shown.
                    ContentUnavailableView {
                        Label("History starts after setup",systemImage:"clock.arrow.circlepath")
                    } description: {
                        Text("Finish setup from the Skydive Voice menu. Its last step lets you choose whether answers are saved on this Mac.")
                    }
                } else if settings.saveHistory {
                    ContentUnavailableView {
                        Label("No history yet",systemImage:"clock.arrow.circlepath")
                    } description: {
                        Text("Answers from Skydive show up here, grouped by session. Everything stays on this Mac.")
                    }
                } else {
                    ContentUnavailableView {
                        Label("History is off",systemImage:"clock.badge.xmark")
                    } description: {
                        Text("Turn on saving to keep answers on this Mac. Nothing is uploaded.")
                    } actions: {
                        Button("Turn On History") {settings.saveHistory = true}
                            .buttonStyle(CapsuleAction(ink:ink,primary:true))
                    }
                }
            } else if let session = model.selected {
                VStack(spacing:0) {
                    if !model.voiceReady {voiceNotice}
                    answers(session)
                }
            } else {
                ContentUnavailableView.search(text:model.query)
            }
        }
    }

    private func notice(_ text:String)->some View {
        HStack(spacing:9) {
            Image(systemName:"exclamationmark.triangle.fill").foregroundStyle(ink.warning).accessibilityHidden(true)
            Text(text).font(.system(size:13)).lineLimit(3)
            Spacer(minLength:0)
        }
        .padding(.horizontal,28).padding(.vertical,10)
        .background(ink.surface)
        .overlay(alignment:.bottom) {Rectangle().fill(ink.line).frame(height:1)}
    }

    private var voiceNotice:some View {
        HStack(spacing:9) {
            Image(systemName:"exclamationmark.triangle.fill").foregroundStyle(ink.warning).accessibilityHidden(true)
            // No fixedSize here: measured at zero width it would set a minimum height
            // taller than the window and push the whole split view off screen.
            Text("Voice files not installed. Replay works once you install them from the Setup Guide.")
                .font(.system(size:13)).lineLimit(3)
            Spacer(minLength:0)
        }
        .padding(.horizontal,28).padding(.vertical,10)
        .background(ink.surface)
        .overlay(alignment:.bottom) {Rectangle().fill(ink.line).frame(height:1)}
    }

    private func answers(_ session:HistorySession)->some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment:.leading,spacing:12) {
                    header(session).padding(.bottom,6)
                    ForEach(session.answers) { item in
                        AnswerCard(item:item,model:model,ink:ink,sessionTitle:session.title,
                                   selected:model.entry == item.id,focused:focus == .answers,
                                   playing:!display.text.isEmpty && playing() == item.id) {
                            focus = .answers
                        }.id(item.id)
                    }
                }
                .frame(maxWidth:720,alignment:.leading)
                .padding(.horizontal,28).padding(.top,22).padding(.bottom,28)
                .frame(maxWidth:.infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .onChange(of:model.entry) { if let id = model.entry {withAnimation(.easeOut(duration:0.15)) {proxy.scrollTo(id)}} }
        }
        .focusable()
        .focused($focus,equals:.answers)
        .focusEffectDisabled()
        // Never while the question field is being edited: Backspace or arrows there must
        // not delete an answer or move focus. Space and Return stop an answer that plays.
        .onKeyPress(.upArrow) {guard answerKeys else {return .ignored};model.moveEntry(-1);return .handled}
        .onKeyPress(.downArrow) {guard answerKeys else {return .ignored};model.moveEntry(1);return .handled}
        .onKeyPress(.leftArrow) {guard answerKeys else {return .ignored};focus = .sessions;return .handled}
        .onKeyPress(.return) {guard answerKeys else {return .ignored};toggleCurrent();return .handled}
        .onKeyPress(.space) {guard answerKeys else {return .ignored};toggleCurrent();return .handled}
        .onKeyPress(keys:[.delete,.deleteForward]) { _ in
            guard answerKeys else {return .ignored}
            if let id = model.entry {model.askDelete(.entry(id))}
            return .handled
        }
        .onCopyCommand {model.current.map {[NSItemProvider(object:$0.text as NSString)]} ?? []}
    }

    private var sessionKeys:Bool {focus == .sessions && model.editing == nil}
    private var answerKeys:Bool {focus == .answers && model.editing == nil}
    private func toggleCurrent() {
        guard let item = model.current else {return}
        if !display.text.isEmpty && playing() == item.id {model.stop()} else {model.play(item)}
    }

    private func header(_ session:HistorySession)->some View {
        let total = model.full(session.id)?.answers.count ?? session.answers.count
        let filtered = !model.query.isEmpty && session.answers.count != total
        return HStack(alignment:.top,spacing:12) {
            VStack(alignment:.leading,spacing:5) {
                Text(highlighted(session.title,model.terms,ink))
                    .font(.system(size:24,weight:.bold)).fixedSize(horizontal:false,vertical:true)
                    .accessibilityAddTraits(.isHeader)
                Text(HistoryFormat.span(model.full(session.id) ?? session) + "  ·  " +
                     (filtered ? "\(session.answers.count) of \(total) match" : HistoryFormat.count(total)))
                    .font(.system(size:13)).foregroundStyle(ink.detail)
            }
            Spacer(minLength:8)
            Menu {
                Button("Rename…") {model.beginRename(session)}
                Button("Copy All Answers") {model.copyAll(session)}
                Divider()
                Button("Delete Session…",role:.destructive) {model.askDelete(.session(session.id))}
            } label: {
                Image(systemName:"ellipsis").font(.system(size:14,weight:.semibold))
                    .frame(width:34,height:30)
                    .background(ink.surface,in:Capsule())
                    .overlay(Capsule().strokeBorder(ink.line))
            }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("Session actions").help("Rename, copy or delete this session")
        }
    }
}

private struct AnswerCard:View {
    let item:HistoryEntry
    @ObservedObject var model:HistoryModel
    let ink:Ink
    var sessionTitle = ""
    let selected:Bool
    let focused:Bool
    let playing:Bool
    let tapped:()->Void
    @FocusState private var noteFocus:Bool

    var body:some View {
        VStack(alignment:.leading,spacing:12) {
            content
                .accessibilityElement(children:.ignore)
                .accessibilityLabel(spokenLabel)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityAction(named:playing ? "Stop" : "Replay") {playing ? model.stop() : model.play(item)}
                .accessibilityAction(named:"Copy") {model.copy(item)}
                .accessibilityAction(named:item.note == nil ? "Add question" : "Edit question") {model.beginNote(item)}
                .accessibilityAction(named:"Delete") {model.askDelete(.entry(item.id))}
            if model.editing == item.id {editor}
            actions
        }
        .padding(.horizontal,18).padding(.vertical,15)
        .frame(maxWidth:.infinity,alignment:.leading)
        .background(ink.surface,in:RoundedRectangle(cornerRadius:16,style:.continuous))
        .overlay {
            RoundedRectangle(cornerRadius:16,style:.continuous)
                .strokeBorder(selected ? ink.accent : ink.line,lineWidth:selected && focused ? 2 : 1)
        }
        .contentShape(RoundedRectangle(cornerRadius:16))
        .onTapGesture {model.entry = item.id;tapped()}
        .contextMenu {
            Button(playing ? "Stop" : "Replay") {playing ? model.stop() : model.play(item)}
            Button("Copy") {model.copy(item)}
            Button(item.note == nil ? "Add Question…" : "Edit Question…") {model.beginNote(item)}
            Divider()
            Button("Delete…",role:.destructive) {model.askDelete(.entry(item.id))}
        }
    }

    private var spokenLabel:String {
        var parts = [HistoryFormat.time(item.created), NoteLog.shared.historyLabel(spoken:item.spoken,record:item.uuid)]
        if let topic = item.topic {parts.append("Topic: \(topic)")}
        if let note = item.note {parts.append("Question: \(note)")}
        parts.append(item.text)
        return parts.joined(separator:". ")
    }

    private var content:some View {
        VStack(alignment:.leading,spacing:9) {
            HStack(spacing:8) {
                Text(HistoryFormat.time(item.created))
                    .font(.system(size:13,weight:.semibold)).monospacedDigit().foregroundStyle(ink.detail)
                if let topic = item.topic, topic != sessionTitle {
                    Text(highlighted(topic,model.terms,ink))
                        .font(.system(size:12,weight:.semibold)).lineLimit(1)
                        .padding(.horizontal,9).padding(.vertical,3)
                        .background(ink.well,in:Capsule())
                }
                Spacer(minLength:6)
                Label(NoteLog.shared.historyLabel(spoken:item.spoken,record:item.uuid),systemImage:item.spoken ? "speaker.wave.2.fill" : "speaker.slash")
                    .font(.system(size:12)).foregroundStyle(ink.detail).labelStyle(.titleAndIcon)
            }
            if let note = item.note, model.editing != item.id {
                HStack(alignment:.firstTextBaseline,spacing:7) {
                    Image(systemName:"questionmark.bubble").font(.system(size:12,weight:.semibold))
                    Text(highlighted(note,model.terms,ink)).fixedSize(horizontal:false,vertical:true)
                }
                .font(.system(size:14)).foregroundStyle(ink.detail)
            }
            Text(highlighted(item.text,model.terms,ink))
                .font(.system(size:16,weight:.medium)).lineSpacing(3)
                .fixedSize(horizontal:false,vertical:true)
        }
    }

    private var editor:some View {
        HStack(spacing:8) {
            TextField("What did you ask?",text:$model.draft,axis:.vertical)
                .textFieldStyle(.plain).font(.system(size:14)).lineLimit(1...4)
                .padding(.horizontal,12).padding(.vertical,8)
                .background(ink.canvas,in:RoundedRectangle(cornerRadius:10,style:.continuous))
                .overlay(RoundedRectangle(cornerRadius:10,style:.continuous).strokeBorder(ink.border.opacity(0.6)))
                .focused($noteFocus)
                .onSubmit {model.saveNote()}
                .onExitCommand {model.cancelNote()}
                .accessibilityLabel("Question or note")
            Button("Save") {model.saveNote()}.buttonStyle(CapsuleAction(ink:ink,primary:true))
            Button("Cancel") {model.cancelNote()}.buttonStyle(CapsuleAction(ink:ink))
        }
        .onAppear {noteFocus = true}
    }

    private var actions:some View {
        HStack(spacing:4) {
            CardAction(title:playing ? "Stop" : "Replay",symbol:playing ? "stop.fill" : "play.fill",ink:ink,style:.primary) {
                playing ? model.stop() : model.play(item)
            }.disabled(!model.voiceReady && !playing)
            CardAction(title:"Copy",symbol:"doc.on.doc",ink:ink) {model.copy(item)}
            CardAction(title:item.note == nil ? "Add question" : "Edit question",symbol:"text.bubble",ink:ink) {model.beginNote(item)}
            Spacer(minLength:4)
            CardAction(title:"Delete",symbol:"trash",ink:ink,style:.destructive) {model.askDelete(.entry(item.id))}
        }
        .accessibilityHidden(true)
        .padding(.leading,-8)
    }
}

private struct CardAction:View {
    enum Style {case primary, plain, destructive}
    let title:String
    let symbol:String
    let ink:Ink
    var style = Style.plain
    let run:()->Void
    @State private var hover = false
    @Environment(\.isEnabled) private var enabled
    private var color:Color {
        switch style {
        case .primary: return ink.accent
        case .plain: return hover ? ink.ink : ink.detail
        case .destructive: return hover ? ink.warning : ink.detail
        }
    }
    var body:some View {
        Button(action:run) {
            Label(title,systemImage:symbol)
                .font(.system(size:13,weight:style == .primary ? .semibold : .medium))
                .labelStyle(.titleAndIcon)
                .padding(.horizontal,9).frame(height:28)
                .foregroundStyle(color)
                .opacity(enabled ? 1 : 0.45)
                .background(Capsule().fill(hover ? ink.well : .clear))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain).help(title).onHover {hover = $0}
    }
}

// MARK: - Window

final class HistoryWindow:NSWindow {
    let model:HistoryModel
    private let makeView:()->AnyView
    init(model:HistoryModel,settings:GeneralSettings,display:Display,playing:@escaping ()->UUID?) {
        self.model = model
        makeView = {AnyView(HistoryView(model:model,settings:settings,display:display,playing:playing))}
        super.init(contentRect:NSRect(x:0,y:0,width:900,height:600),
                   styleMask:[.titled,.closable,.miniaturizable,.resizable,.fullSizeContentView],
                   backing:.buffered,defer:false)
        title = "History"
        isReleasedWhenClosed = false
        toolbarStyle = .unified
        minSize = NSSize(width:680,height:440)
        attach()
        setContentSize(NSSize(width:900,height:600))
        if !setFrameUsingName("Skydive Voice History") {center()}
        setFrameAutosaveName("Skydive Voice History")
    }
    private func attach() {
        let controller = NSHostingController(rootView:makeView())
        controller.sceneBridgingOptions = [.toolbars]
        let frame = self.frame
        contentViewController = controller
        setFrame(frame,display:false)
    }
    var isOpen:Bool {isVisible || isMiniaturized}
    func show() {
        if contentViewController == nil {attach()}
        model.reload()
        AppWindows.present(self)
    }
    override func close() {
        super.close()
        // Free the view tree and loaded text. They are rebuilt on next open.
        contentViewController = nil
        model.release()
    }
    // Edit > Find (Command-F) from the app menu.
    @objc func focusSearchField(_ sender:Any?) {model.searchFocused = true}
}
