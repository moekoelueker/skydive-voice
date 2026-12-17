import Foundation
import SQLite3

// History store and archive: grouping, titles, search, retention, identity,
// opt-out at write time, file safety and leftover text after deletion.

private func bytes(_ url:URL)->Data {(try? Data(contentsOf:url)) ?? Data()}
private func contains(_ folder:URL,_ needle:String)->Bool {
    let files = (try? FileManager.default.contentsOfDirectory(at:folder,includingPropertiesForKeys:nil)) ?? []
    return files.contains {bytes($0).range(of:Data(needle.utf8)) != nil}
}
// Same check through /usr/bin/strings, as a person would run it.
private func strings(_ folder:URL,_ needle:String)->Bool {
    let files = (try? FileManager.default.contentsOfDirectory(at:folder,includingPropertiesForKeys:nil)) ?? []
    for file in files {
        let process = Process()
        process.executableURL = URL(fileURLWithPath:"/usr/bin/strings")
        process.arguments = [file.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try? process.run()
        let out = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        if String(decoding:out,as:UTF8.self).contains(needle) {return true}
    }
    return false
}
private func mode(_ url:URL)->Int {
    var info = stat()
    return lstat(url.path,&info) == 0 ? Int(info.st_mode & 0o777) : -1
}

func storeTests() throws {
    let folder = scratchFolder()
    defer {try? FileManager.default.removeItem(at:folder)}
    _ = chmod(folder.path,0o755)
    let store = try HistoryStore(directory:folder)
    // Permissive existing folder is repaired; files are private.
    precondition(mode(folder) == 0o700 && mode(store.url) == 0o600)
    precondition(store.sideFiles.allSatisfy {mode($0) == 0o600},"wal and shm 0600")

    let day = Date(timeIntervalSince1970:1_800_000_000)
    let sky = SkydiveProcess(pid:900,started:5)
    let first = UUID(), second = UUID(), third = UUID(), later = UUID()
    store.record(first,"The sky is blue today because of scattering.",at:day,skydive:sky)
    store.record(second,"Two plus two is four.",topic:"Quick math",at:day.addingTimeInterval(60),skydive:sky)
    store.record(third,"Paris is the capital of France.",at:day.addingTimeInterval(29*60),skydive:sky)
    // More than 30 minutes after the previous answer: a new session.
    store.record(later,"It will rain tonight.",topic:"Weekend weather",at:day.addingTimeInterval(65*60),skydive:sky)
    let sessions = store.sessions()
    precondition(sessions.count == 2 && sessions[0].answers.map(\.uuid) == [later])
    precondition(sessions[1].answers.map(\.uuid) == [first,second,third])
    // Auto titles: first words of the first answer, or its topic.
    precondition(sessions[1].title == "The sky is blue today because…" && sessions[0].title == "Weekend weather")
    // A Skydive launch or quit starts a new session even within 30 minutes.
    store.closeSession()
    let next = UUID()
    store.record(next,"Next session answer.",at:day.addingTimeInterval(66*60),skydive:sky)
    precondition(store.sessions().count == 3)
    // App restart during the same Skydive process continues its open session.
    let reopened = try HistoryStore(directory:folder)
    let resumed = UUID()
    reopened.record(resumed,"Still the same session.",at:day.addingTimeInterval(67*60),skydive:sky)
    precondition(reopened.sessions().first?.answers.map(\.uuid) == [next,resumed])

    // Search: words in any order, case and accents ignored, questions and titles too.
    precondition(store.search("SCATTERING blue").map(\.answers.count) == [1])
    // Words in the session title match the whole session.
    precondition(store.search("sky BLUE").map(\.answers.count) == [3])
    reopened.setNote(third,"What is the capital of France?")
    precondition(reopened.search("capital").first?.answers.map(\.uuid) == [third])
    precondition(reopened.search("weekend").first?.answers.count == 1)
    precondition(reopened.search("rain weekend").count == 1 && reopened.search("zebra").isEmpty)
    reopened.record(UUID(),"Café au lait is coffee with milk.",at:day.addingTimeInterval(68*60),skydive:sky)
    precondition(reopened.search("cafe").count == 1)
    // Neon shell 1: a long answer is kept whole (it was cut at 500 characters); a question keeps 500.
    let long = UUID()
    let longText = String(repeating:"A long answer keeps every word it had. ",count:40)
    precondition(longText.count > 1_500)
    reopened.record(long,longText,at:day.addingTimeInterval(68*60+5),skydive:sky)
    reopened.setNote(long,String(repeating:"q",count:900))
    let kept = reopened.sessions().flatMap(\.answers).first {$0.uuid == long}
    precondition(kept?.text == longText.trimmingCharacters(in:.whitespaces) && kept?.note?.count == 500,"answers whole, questions 500")
    _ = reopened.delete(long)

    // Rename keeps the user title separate; clearing it returns to automatic.
    let sessionID = reopened.sessions().first {$0.answers.contains {$0.uuid == first}}!.id
    reopened.rename(sessionID,to:"Science questions")
    precondition(reopened.search("science").first?.title == "Science questions")
    reopened.rename(sessionID,to:nil)
    precondition(reopened.sessions().first {$0.id == sessionID}?.title == "The sky is blue today because…")

    // Spoken only by identity; a reused row id never inherits it.
    reopened.markSpoken(second)
    reopened.delete(later)
    let reused = UUID()
    reopened.record(reused,"A brand new answer.",at:day.addingTimeInterval(70*60),skydive:sky)
    reopened.markSpoken(later)
    let all = reopened.sessions().flatMap(\.answers)
    precondition(all.first {$0.uuid == second}?.spoken == true && all.first {$0.uuid == reused}?.spoken == false)
    // Identical text in two sessions: marking one leaves the other.
    let twinA = UUID(), twinB = UUID()
    reopened.record(twinA,"Same words.",at:day.addingTimeInterval(80*60),skydive:sky)
    reopened.closeSession()
    reopened.record(twinB,"Same words.",at:day.addingTimeInterval(81*60),skydive:sky)
    reopened.markSpoken(twinB)
    let twins = reopened.sessions().flatMap(\.answers).filter {$0.text == "Same words."}
    precondition(twins.count == 2 && twins.filter(\.spoken).map(\.uuid) == [twinB])

    // Delete a session.
    let doomed = reopened.sessions().first {$0.answers.contains {$0.uuid == twinA}}!.id
    reopened.delete(session:doomed)
    precondition(!reopened.sessions().flatMap(\.answers).contains {$0.uuid == twinA})

    // Retention: reads apply the cutoff before pruning; prune removes rows.
    let cutoff = day.addingTimeInterval(30*60)
    precondition(!reopened.sessions(since:cutoff).flatMap(\.answers).contains {$0.uuid == first})
    precondition(reopened.prune(before:cutoff) == 3 && reopened.lastCheckpointOK)
    precondition(!reopened.sessions().flatMap(\.answers).contains {$0.uuid == second})
    print("PASS history store: sessions, 30 minute gap, restart, titles, search, rename, identity, delete, retention")
}

// The first answer's text must leave no trace: not in the title, search,
// database, WAL or shared memory file.
func leftoverTests() throws {
    let day = Date(timeIntervalSince1970:1_800_000_000)
    for removal in ["delete","expire"] {
        let folder = scratchFolder()
        defer {try? FileManager.default.removeItem(at:folder)}
        let store = try HistoryStore(directory:folder)
        let secret = UUID(), keep = UUID()
        let needle = "QUOKKA\(removal.uppercased())SENTINEL7731"
        store.record(secret,"\(needle) opens the vault today.",at:day)
        store.record(keep,"The second answer stays.",at:day.addingTimeInterval(60))
        precondition(store.sessions().first?.title.contains(needle) == true)
        precondition(contains(folder,needle))
        if removal == "delete" {store.delete(secret)} else {store.prune(before:day.addingTimeInterval(30))}
        precondition(store.lastCheckpointOK)
        let session = store.sessions().first!
        precondition(session.title == "The second answer stays" && session.answers.map(\.uuid) == [keep])
        precondition(store.search(needle).isEmpty)
        precondition(!contains(folder,needle) && !strings(folder,needle),"\(removal) left text behind")
    }
    // Clear all: database and side files deleted and recreated, nothing left.
    let folder = scratchFolder()
    defer {try? FileManager.default.removeItem(at:folder)}
    let (defaults,cleanup) = scratchDefaults()
    defer {cleanup()}
    let archive = HistoryArchive(location:folder,prepare:{try AppSupport.ensurePrivateDirectory($0)},defaults:defaults)
    let needle = "WOMBATCLEARSENTINEL4402"
    for i in 0..<20 {archive.record("\(needle) answer \(i).",topic:"\(needle) topic",at:day,skydive:nil)}
    archive.flush()
    precondition(contains(folder,needle))
    archive.clearAll()
    archive.flush()
    precondition(archive.fileExists && archive.sessions(since:nil).isEmpty)
    precondition(!contains(folder,needle) && !strings(folder,needle),"clear all left text behind")
    precondition(mode(folder.appendingPathComponent(HistoryStore.fileName)) == 0o600)
    print("PASS no leftover text after delete, expiry and Clear all (bytes and strings)")
}

func fileSafetyTests() throws {
    // A symlinked database path is refused.
    let folder = scratchFolder()
    defer {try? FileManager.default.removeItem(at:folder)}
    let target = folder.appendingPathComponent("elsewhere.sqlite")
    FileManager.default.createFile(atPath:target.path,contents:nil)
    try FileManager.default.createSymbolicLink(at:folder.appendingPathComponent(HistoryStore.fileName),withDestinationURL:target)
    var refused = false
    do {_ = try HistoryStore(directory:folder)} catch {refused = true}
    precondition(refused,"symlinked db")
    // A symlinked folder is refused.
    let real = scratchFolder()
    defer {try? FileManager.default.removeItem(at:real)}
    let link = FileManager.default.temporaryDirectory.appendingPathComponent("svlink-"+UUID().uuidString)
    try FileManager.default.createSymbolicLink(at:link,withDestinationURL:real)
    defer {try? FileManager.default.removeItem(at:link)}
    refused = false
    do {_ = try HistoryStore(directory:link)} catch {refused = true}
    precondition(refused,"symlinked folder")
    // A failed chmod fails the open. The archive reports it and never blocks.
    let other = scratchFolder()
    defer {try? FileManager.default.removeItem(at:other)}
    refused = false
    do {_ = try HistoryStore(directory:other,privacy:{_ in throw CocoaError(.fileWriteNoPermission)})} catch {refused = true}
    precondition(refused,"failed chmod")
    let (defaults,cleanup) = scratchDefaults()
    defer {cleanup()}
    let broken = HistoryArchive(location:other,prepare:{try AppSupport.ensurePrivateDirectory($0)},
                                privacy:{_ in throw CocoaError(.fileWriteNoPermission)},defaults:defaults)
    let start = now()
    let id = broken.record("Still speaks.",topic:nil,skydive:nil)
    precondition(now()-start < 0.01)
    broken.markSpoken(id)
    broken.flush()
    precondition(broken.failed && broken.sessions(since:nil).isEmpty)
    print("PASS history file safety: permissive folder repaired, symlinks refused, failed chmod fails closed without blocking")
}

func archiveTests() throws {
    let folder = scratchFolder()
    defer {try? FileManager.default.removeItem(at:folder)}
    let (defaults,cleanup) = scratchDefaults()
    defer {cleanup()}
    func archive()->HistoryArchive {
        HistoryArchive(location:folder,prepare:{try AppSupport.ensurePrivateDirectory($0)},defaults:defaults)
    }
    do {
        // One connection at a time, as in the app.
        let a = archive()
        // No file until something is saved.
        precondition(!a.fileExists && a.sessions(since:nil).isEmpty && !a.fileExists)
        a.record("Kept answer.",topic:nil,skydive:nil)
        a.flush()
        precondition(a.sessions(since:nil).count == 1)
        // Opt out while a record is queued: the queued write is dropped.
        a.suspendQueue()
        a.record("Queued before opt out.",topic:nil,skydive:nil)
        defaults.set(false,forKey:SetupState.historyEnabledKey)
        a.resumeQueue()
        a.flush()
        precondition(a.sessions(since:nil).flatMap(\.answers).map(\.text) == ["Kept answer."])
    }
    // Relaunch: the opt-out persists and still drops writes.
    let relaunched = archive()
    let settings = GeneralSettings(defaults:defaults,login:FakeLogin())
    precondition(!settings.saveHistory)
    relaunched.record("After relaunch.",topic:nil,skydive:nil)
    relaunched.flush()
    precondition(relaunched.sessions(since:nil).flatMap(\.answers).count == 1)
    // Opt back in.
    settings.saveHistory = true
    precondition(defaults.bool(forKey:SetupState.historyEnabledKey))
    relaunched.record("Back on.",topic:nil,skydive:nil)
    relaunched.flush()
    precondition(relaunched.sessions(since:nil).flatMap(\.answers).count == 2)
    // Clear all while writes are queued: earlier writes are gone, later ones stay.
    relaunched.suspendQueue()
    let early = relaunched.record("Before clear.",topic:nil,skydive:nil)
    relaunched.clearAll()
    let late = relaunched.record("After clear.",topic:nil,skydive:nil)
    relaunched.markSpoken(early)
    relaunched.resumeQueue()
    relaunched.flush()
    let left = relaunched.sessions(since:nil).flatMap(\.answers)
    precondition(left.map(\.uuid) == [late] && !left[0].spoken)
    print("PASS history archive: lazy file, opt-out at write time, relaunch, opt back in, Clear all ordering")
}

// Search over 10,000 saved answers stays interactive.
func searchSpeedTests() throws {
    let folder = scratchFolder()
    defer {try? FileManager.default.removeItem(at:folder)}
    let store = try HistoryStore(directory:folder)
    let words = ["blue","sky","rain","coffee","Paris","river","garden","music","window","planet","orange","budget"]
    let base = Date(timeIntervalSince1970:1_800_000_000)
    for i in 0..<10_000 {
        if i % 20 == 0 {store.closeSession()}
        let text = "Answer \(i) mentions \(words[i % words.count]) and \(words[(i*7) % words.count]) in a normal length sentence."
        store.record(UUID(),text,topic:i % 5 == 0 ? "Topic \(words[i % 12])" : nil,at:base.addingTimeInterval(Double(i)*30))
    }
    var t = now()
    let sessions = store.sessions()
    let load = now()-t
    precondition(sessions.flatMap(\.answers).count == 10_000)
    var worst = 0.0
    // Best of three per query, so a busy machine measures the code, not the load.
    for query in ["blue sky","coffee","PARIS garden","zzz","answer 9999","topic river"] {
        var best = Double.infinity
        for _ in 0..<3 {
            t = now()
            _ = HistorySearch.filter(sessions,query:query)
            best = min(best,now()-t)
        }
        worst = max(worst,best)
    }
    var end = Double.infinity
    var full:[HistorySession] = []
    for _ in 0..<3 {
        t = now()
        full = store.search("music window")
        end = min(end,now()-t)
    }
    print("Search 10k: load ms",Int(load*1000),"filter worst ms",String(format:"%.1f",worst*1000),"load+filter ms",Int(end*1000),"hits",full.count)
    precondition(worst < 0.05,"search under 50 ms")
    precondition(end < 0.25,"load and search")
}

func groupingTests() {
    var calendar = Calendar(identifier:.gregorian)
    calendar.timeZone = TimeZone(identifier:"America/Los_Angeles")!
    let now = calendar.date(from:DateComponents(year:2026,month:12,day:15,hour:21))!
    let ids = (0...5).map {_ in UUID()}
    func session(_ n:Int,_ hoursAgo:Double)->HistorySession {
        HistorySession(id:ids[n],row:Int64(n),answers:[HistoryEntry(uuid:UUID(),session:Int64(n),created:now.addingTimeInterval(-hoursAgo*3600),text:"A",spoken:false)])
    }
    let groups = HistoryGroup.make([session(1,1),session(2,22),session(3,30),session(4,100),session(5,400)],now:now,calendar:calendar)
    precondition(groups.map(\.title) == ["Today","Yesterday","Previous 7 Days","Older"])
    precondition(groups.map {$0.sessions.map(\.row)} == [[1],[2,3],[4],[5]])
    precondition(HistoryText.autoTitle("Yes.") == "Yes" && HistoryText.autoTitle("One two three four five six seven") == "One two three four five six…")
    precondition(HistoryKeep.week.shortens(.forever) && HistoryKeep.week.shortens(.month) && !HistoryKeep.month.shortens(.week))
    print("PASS history groups and titles")
}

@MainActor
func historyModelTests() throws {
    let folder = scratchFolder()
    defer {try? FileManager.default.removeItem(at:folder)}
    let (defaults,cleanup) = scratchDefaults()
    defer {cleanup()}
    let settings = GeneralSettings(defaults:defaults,login:FakeLogin())
    let archive = HistoryArchive(location:folder,prepare:{try AppSupport.ensurePrivateDirectory($0)},defaults:defaults)
    let model = HistoryModel(settings:settings,archive:archive)
    var copied = "", played:[UUID] = [], forgotten:[UUID] = []
    model.copyText = {copied = $0}
    model.replay = {played.append($0.uuid)}
    model.forget = {forgotten.append($0)}
    archive.changed = {model.reload()}
    model.reload()
    precondition(!model.hasHistory)
    let first = archive.record("First answer here.",topic:nil,skydive:nil)
    let second = archive.record("Second answer about coffee.",topic:nil,skydive:nil)
    archive.flush()
    spin(0.05)
    precondition(model.hasHistory && model.selected?.answers.count == 2)
    model.moveEntry(1)
    precondition(model.entry == first)
    model.moveEntry(1)
    precondition(model.entry == second)
    model.play(model.current!)
    model.copy(model.current!)
    precondition(played == [second] && copied == "Second answer about coffee.")
    model.query = "coffee"
    precondition(model.selected?.answers.map(\.uuid) == [second])
    model.query = ""
    model.beginNote(model.current!)
    model.draft = "How do I make coffee?"
    model.saveNote()
    archive.flush()
    spin(0.05)
    precondition(model.selected?.answers.last?.note == "How do I make coffee?")
    model.askDelete(.entry(first))
    model.confirmDelete()
    archive.flush()
    spin(0.05)
    precondition(forgotten == [first] && model.selected?.answers.map(\.uuid) == [second])
    model.release()
    precondition(model.sessions.isEmpty && model.query.isEmpty)
    print("PASS history model: selection, keyboard moves, replay by identity, copy, search, question, delete, release")
}

// INS-09: a session's identity is a UUID, never its row id. SQLite gives a new session the
// row id of a deleted one (retention, Clear all), so a delete or rename confirmation that
// stays open across that never lands on the newer session. Databases from version 1 get
// identities for their existing sessions when they open.
@MainActor
func sessionIdentityTests() throws {
    // Store: retention removes the only session, the next answer reuses its row id.
    let folder = scratchFolder()
    defer {try? FileManager.default.removeItem(at:folder)}
    let store = try HistoryStore(directory:folder)
    let day = Date(timeIntervalSince1970:1_800_000_000)
    store.record(UUID(),"Old answer.",at:day,skydive:nil)
    let old = store.sessions()[0]
    precondition(store.prune(before:day.addingTimeInterval(1)) == 1 && store.sessions().isEmpty)
    let fresh = UUID()
    store.record(fresh,"New answer.",at:day.addingTimeInterval(60),skydive:nil)
    let replacement = store.sessions()[0]
    precondition(replacement.row == old.row && replacement.id != old.id,"the row id was reused, the identity was not")
    store.rename(old.id,to:"Stale title")
    store.delete(session:old.id)
    let after = store.sessions()
    precondition(after.count == 1 && after[0].answers.map(\.uuid) == [fresh] && after[0].customTitle == nil,
                 "a stale rename or delete changes nothing")

    // The window: confirmations opened for a session, then Clear all and a new answer.
    let defaultsPair = scratchDefaults()
    defer {defaultsPair.1()}
    let settings = GeneralSettings(defaults:defaultsPair.0,login:FakeLogin())
    let location = scratchFolder()
    defer {try? FileManager.default.removeItem(at:location)}
    let archive = HistoryArchive(location:location,prepare:{try AppSupport.ensurePrivateDirectory($0)},defaults:defaultsPair.0)
    let model = HistoryModel(settings:settings,archive:archive)
    archive.record("Before Clear all.",topic:nil,skydive:nil)
    archive.flush()
    model.reload()
    guard let shown = model.selected else {preconditionFailure("one session")}
    model.askDelete(.session(shown.id))
    model.beginRename(shown)
    archive.clearAll()
    let kept = archive.record("After Clear all.",topic:nil,skydive:nil)
    archive.flush()
    model.reload()
    precondition(model.selected?.row == shown.row && model.selected?.id != shown.id,"Clear all: the row id came back")
    model.renameText = "Stale title"
    model.commitRename(shown.id)
    model.confirmDelete(.session(shown.id))
    archive.flush()
    let rows = archive.sessions(since:nil)
    precondition(rows.count == 1 && rows[0].answers.map(\.uuid) == [kept] && rows[0].customTitle == nil,
                 "the confirmations opened for the old session never touch the new one")

    // A version 1 database (no session identities) opens as version 2 with one for every session.
    let legacy = scratchFolder()
    defer {try? FileManager.default.removeItem(at:legacy)}
    try AppSupport.ensurePrivateDirectory(legacy)
    let path = legacy.appendingPathComponent(HistoryStore.fileName).path
    var db:OpaquePointer?
    precondition(sqlite3_open(path,&db) == SQLITE_OK)
    let v1 = """
    CREATE TABLE sessions(id INTEGER PRIMARY KEY, started REAL NOT NULL, updated REAL NOT NULL, title TEXT,
      skydive_pid INTEGER, skydive_start REAL, open INTEGER NOT NULL DEFAULT 1);
    CREATE TABLE answers(id INTEGER PRIMARY KEY, uuid TEXT NOT NULL UNIQUE,
      session INTEGER NOT NULL REFERENCES sessions(id) ON DELETE CASCADE, created REAL NOT NULL, text TEXT NOT NULL,
      topic TEXT, note TEXT, spoken INTEGER NOT NULL DEFAULT 0);
    CREATE INDEX answers_by_session ON answers(session,created);
    CREATE INDEX answers_by_time ON answers(created);
    INSERT INTO sessions(id,started,updated,title,open) VALUES(1,1800000000,1800000000,'Kept title',0),(2,1800009000,1800009000,NULL,1);
    INSERT INTO answers(uuid,session,created,text) VALUES('\(UUID().uuidString)',1,1800000000,'First old answer.'),
      ('\(UUID().uuidString)',2,1800009000,'Second old answer.');
    PRAGMA user_version=1;
    """
    precondition(sqlite3_exec(db,v1,nil,nil,nil) == SQLITE_OK)
    sqlite3_close(db)
    _ = chmod(path,0o600)
    let migrated = try HistoryStore(directory:legacy)
    let loaded = migrated.sessions()
    precondition(loaded.count == 2 && Set(loaded.map(\.id)).count == 2 && loaded.contains {$0.title == "Kept title"},"identities added, titles kept")
    migrated.delete(session:loaded.first {$0.title == "Kept title"}!.id)
    precondition(migrated.sessions().map(\.answers.first?.text) == ["Second old answer."])
    migrated.close()
    var check:OpaquePointer?
    precondition(sqlite3_open(path,&check) == SQLITE_OK)
    var version:Int32 = 0
    var statement:OpaquePointer?
    sqlite3_prepare_v2(check,"PRAGMA user_version",-1,&statement,nil)
    if sqlite3_step(statement) == SQLITE_ROW {version = sqlite3_column_int(statement,0)}
    sqlite3_finalize(statement)
    sqlite3_close(check)
    precondition(version == 2)
    print("PASS history sessions: stable identities, stale delete and rename across retention and Clear all, version 1 databases migrate (INS-09)")
}

// INS-10: a background load that arrives after the window closed, or after the synchronous
// reload that follows Remove data, is dropped: old text never fills a closed or emptied
// window. Closing also drops a question or title being typed.
@MainActor
func staleReloadTests() {
    let (defaults,cleanup) = scratchDefaults()
    defer {cleanup()}
    let settings = GeneralSettings(defaults:defaults,login:FakeLogin())
    let secret = HistorySession(id:UUID(),answers:[HistoryEntry(uuid:UUID(),session:1,created:Date(),text:"Private answer.",spoken:false)])
    var stored = [secret]
    let model = HistoryModel(settings:settings,archive:nil,load:{stored})
    var pending:[([HistorySession])->Void] = []
    model.loadAsync = {pending.append($0)}
    model.reload()
    precondition(model.hasHistory)
    // A load is on its way when the window closes.
    model.scheduleReload()
    model.draft = "A private question"
    model.renameText = "A private title"
    model.release()
    precondition(model.draft.isEmpty && model.renameText.isEmpty,"typed text goes with the window")
    pending.removeFirst()(stored)
    spin(0.05)
    precondition(!model.hasHistory && model.results.isEmpty && model.groups.isEmpty,"a late load never fills a closed window")
    // A load is on its way when Remove data deletes everything and reloads at once.
    model.reload()
    model.scheduleReload()
    stored = []
    model.reload()
    precondition(!model.hasHistory)
    pending.removeFirst()([secret])
    spin(0.05)
    precondition(!model.hasHistory,"an older load never brings removed answers back")
    // A load scheduled after that reload still applies.
    stored = [secret]
    model.scheduleReload()
    pending.removeFirst()(stored)
    spin(0.05)
    precondition(model.hasHistory && pending.isEmpty)
    print("PASS History window: late background loads dropped after closing and after a removal reload, typed text cleared on close (INS-10)")
}

// SV-08: removals report failure instead of failing quietly, and recover.
func removalFailureTests() throws {
    let day = Date(timeIntervalSince1970:1_800_000_000)
    let (defaults,cleanup) = scratchDefaults()
    defer {cleanup()}
    // A Clear all whose files cannot be deleted says so and never reopens the old file.
    let root = scratchFolder()
    defer {_ = chmod(root.appendingPathComponent("History").path,0o700);try? FileManager.default.removeItem(at:root)}
    let location = root.appendingPathComponent("History",isDirectory:true)
    let archive = HistoryArchive(location:location,prepare:{try AppSupport.ensurePrivateDirectory($0)},owned:1,defaults:defaults)
    let needle = "PANGOLINCLEARSENTINEL5521"
    archive.record("\(needle) is in this answer.",topic:nil,at:day,skydive:nil)
    archive.flush()
    precondition(contains(location,needle))
    _ = chmod(location.path,0o500)
    archive.clearAll()
    archive.flush()
    precondition(archive.problem == HistoryArchive.clearProblem && archive.failed,"a failed Clear all is reported")
    precondition(archive.sessions(since:nil).isEmpty,"the old database is not reopened")
    _ = chmod(location.path,0o700)
    archive.clearAll()
    archive.flush()
    precondition(archive.problem == nil && !archive.failed && archive.fileExists)
    precondition(!contains(location,needle) && !strings(location,needle),"recovered: no text left")

    // A checkpoint blocked by a reader: the delete is reported, and the next write
    // finishes the checkpoint so the text leaves -wal and the database.
    let folder = scratchFolder()
    defer {try? FileManager.default.removeItem(at:folder)}
    let blocked = HistoryArchive(location:folder,prepare:{try AppSupport.ensurePrivateDirectory($0)},owned:1,defaults:defaults)
    let secret = "AARDVARKWALSENTINEL3307"
    let id = blocked.record("\(secret) should go.",topic:nil,at:day,skydive:nil)
    blocked.record("This one stays.",topic:nil,at:day.addingTimeInterval(60),skydive:nil)
    blocked.flush()
    var reader:OpaquePointer?
    precondition(sqlite3_open_v2(folder.appendingPathComponent(HistoryStore.fileName).path,&reader,SQLITE_OPEN_READONLY,nil) == SQLITE_OK)
    precondition(sqlite3_exec(reader,"BEGIN; SELECT count(*) FROM answers;",nil,nil,nil) == SQLITE_OK)
    blocked.delete(id)
    blocked.flush()
    precondition(blocked.problem == HistoryArchive.deleteProblem,"a blocked checkpoint is reported")
    precondition(blocked.withStore {$0?.checkpointOwed == true})
    sqlite3_exec(reader,"COMMIT;",nil,nil,nil)
    sqlite3_close_v2(reader)
    blocked.prune(before:day.addingTimeInterval(-3600)) // any later write settles what is owed
    blocked.flush()
    precondition(blocked.problem == nil && blocked.withStore {$0?.checkpointOwed == false})
    precondition(!contains(folder,secret) && !strings(folder,secret),"recovered: deleted text gone from the database and -wal")

    // History never opens when its folder cannot be kept out of Time Machine.
    let noBackup = scratchFolder()
    defer {try? FileManager.default.removeItem(at:noBackup)}
    let tm = HistoryArchive(location:noBackup,prepare:{try AppSupport.ensurePrivateDirectory($0)},
                            exclude:{_ in throw CocoaError(.fileWriteUnknown)},owned:1,defaults:defaults)
    tm.record("Not saved.",topic:nil,skydive:nil)
    tm.flush()
    precondition(tm.failed && tm.problem == HistoryArchive.backupProblem && !tm.fileExists)
    // The real exclusion is verified by reading it back.
    let excluded = scratchFolder()
    defer {try? FileManager.default.removeItem(at:excluded)}
    try AppSupport.excludeFromBackup(excluded)
    let flag = try excluded.resourceValues(forKeys:[.isExcludedFromBackupKey]).isExcludedFromBackup
    precondition(flag == true)
    print("PASS removal failures: Clear all that cannot delete, blocked checkpoint reported and settled, Time Machine exclusion required")
}

// SV-09: Clear all and voice file removal never follow a symlinked app folder.
@MainActor
func symlinkRemovalTests() throws {
    let (defaults,cleanup) = scratchDefaults()
    defer {cleanup()}
    for linked in ["Skydive Voice","History"] {
        let root = scratchFolder()
        defer {try? FileManager.default.removeItem(at:root)}
        let elsewhere = root.appendingPathComponent("elsewhere",isDirectory:true)
        try FileManager.default.createDirectory(at:elsewhere.appendingPathComponent("History"),withIntermediateDirectories:true)
        let sentinel = (linked == "History" ? elsewhere : elsewhere.appendingPathComponent("History")).appendingPathComponent(HistoryStore.fileName)
        try FileManager.default.createDirectory(at:sentinel.deletingLastPathComponent(),withIntermediateDirectories:true)
        try Data("unrelated file, keep".utf8).write(to:sentinel)
        let support = root.appendingPathComponent("Skydive Voice",isDirectory:true)
        if linked == "Skydive Voice" {
            try FileManager.default.createSymbolicLink(at:support,withDestinationURL:elsewhere)
        } else {
            try FileManager.default.createDirectory(at:support,withIntermediateDirectories:true)
            try FileManager.default.createSymbolicLink(at:support.appendingPathComponent("History"),withDestinationURL:elsewhere)
        }
        let archive = HistoryArchive(location:support.appendingPathComponent("History",isDirectory:true),
                                     prepare:{_ in throw CocoaError(.fileWriteInvalidFileName)},defaults:defaults)
        archive.clearAll()
        archive.flush()
        precondition(FileManager.default.fileExists(atPath:sentinel.path) && archive.problem == HistoryArchive.clearProblem,
                     "Clear all refused a symlinked \(linked) folder")
        // The voice files' Models folder behind a symlinked app folder is never deleted.
        if linked == "Skydive Voice" {
            let models = elsewhere.appendingPathComponent("Models",isDirectory:true)
            try FileManager.default.createDirectory(at:models,withIntermediateDirectories:true)
            try Data("keep".utf8).write(to:models.appendingPathComponent("weights.bin"))
            let installer = VoiceInstaller(root:support.appendingPathComponent("Models",isDirectory:true))
            installer.remove()
            precondition(installer.failure != nil && FileManager.default.fileExists(atPath:models.appendingPathComponent("weights.bin").path),
                         "voice removal refused a symlinked app folder")
        }
    }
    print("PASS symlinked app folders: Clear all and voice removal refuse and leave unrelated files alone")
}

// Neon B5, B11, SV-20: search keeps titles and dates, a relaunched Skydive gets its
// own session, and reloads while History is open are coalesced off the main thread.
@MainActor
func historyIntegrityTests() throws {
    let folder = scratchFolder()
    defer {try? FileManager.default.removeItem(at:folder)}
    let store = try HistoryStore(directory:folder)
    let yesterday = Date().addingTimeInterval(-26*3600), today = Date().addingTimeInterval(-60)
    let a = SkydiveProcess(pid:100,started:1), b = SkydiveProcess(pid:100,started:2)
    store.record(UUID(),"Alpha answer about rain.",at:yesterday,skydive:a)
    store.record(UUID(),"Beta answer about sun.",at:yesterday.addingTimeInterval(60),skydive:a)
    store.record(UUID(),"Gamma answer.",at:yesterday.addingTimeInterval(120),skydive:b)
    let sessions = store.sessions()
    precondition(sessions.count == 2,"a relaunched Skydive starts its own session")
    let first = sessions.first {$0.answers.count == 2}!
    let filtered = HistorySearch.filter([first],query:"Beta")[0]
    precondition(filtered.answers.count == 1 && filtered.title == first.title && filtered.started == first.started && filtered.ended == first.ended,
                 "search keeps the session's title and span")
    store.close()
    // A rename started from a search result offers the whole session's title.
    let (defaults,cleanup) = scratchDefaults()
    defer {cleanup()}
    let settings = GeneralSettings(defaults:defaults,login:FakeLogin())
    let model = HistoryModel(settings:settings,archive:nil,load:{sessions})
    model.reload()
    model.query = "Beta"
    let shown = model.ordered.first {$0.id == first.id}!
    model.beginRename(shown)
    precondition(model.renameText == first.title)
    _ = today

    // 10,000 answers; 40 archive changes in a row while History is open.
    let big = scratchFolder()
    defer {try? FileManager.default.removeItem(at:big)}
    let archive = HistoryArchive(location:big,prepare:{try AppSupport.ensurePrivateDirectory($0)},owned:1,defaults:defaults)
    let base = Date().addingTimeInterval(-3*86_400)
    for i in 0..<10_000 {archive.record("Answer \(i) about the weather and the garden.",topic:nil,at:base.addingTimeInterval(Double(i)*20),skydive:nil)}
    archive.flush()
    let live = HistoryModel(settings:settings,archive:archive)
    var loads = 0, applied = 0
    let load = live.loadAsync!
    live.loadAsync = { done in loads += 1;load(done)}
    live.reloaded = {applied += 1}
    var worst = 0.0
    for _ in 0..<40 {
        let t = now()
        live.scheduleReload()
        worst = max(worst,now()-t)
    }
    let deadline = Date().addingTimeInterval(10)
    while (applied == 0 || live.sessions.isEmpty) && Date() < deadline {spin(0.02)}
    spin(0.3)
    precondition(live.sessions.flatMap(\.answers).count == 10_000 && loads <= 2 && applied == loads,"coalesced: \(loads) loads")
    print("History reload 10k: main-thread cost per change ms",String(format:"%.2f",worst*1000),"loads for 40 changes",loads)
    precondition(worst < 0.005,"a change costs the main thread almost nothing")
    print("PASS history integrity: search keeps titles and dates, relaunch splits sessions, coalesced off-main reloads")
}

// FINAL-05: an upgrade to version 2 whose session list, or whose version read, SQLite stops
// part way commits nothing: the file keeps its version with every session and answer, and the
// next open upgrades it completely. Faults come from SQLite itself (a progress handler that
// interrupts the next step once), at the point HistoryStore.migrationFault names.
nonisolated(unsafe) private var interruptNextStep = false
private func writeVersion1(_ path:String,sessions:Int) {
    var db:OpaquePointer?
    precondition(sqlite3_open(path,&db) == SQLITE_OK)
    var sql = """
    CREATE TABLE sessions(id INTEGER PRIMARY KEY, started REAL NOT NULL, updated REAL NOT NULL, title TEXT,
      skydive_pid INTEGER, skydive_start REAL, open INTEGER NOT NULL DEFAULT 1);
    CREATE TABLE answers(id INTEGER PRIMARY KEY, uuid TEXT NOT NULL UNIQUE,
      session INTEGER NOT NULL REFERENCES sessions(id) ON DELETE CASCADE, created REAL NOT NULL, text TEXT NOT NULL,
      topic TEXT, note TEXT, spoken INTEGER NOT NULL DEFAULT 0);
    CREATE INDEX answers_by_session ON answers(session,created);
    CREATE INDEX answers_by_time ON answers(created);
    """
    for n in 1...sessions {
        let at = 1_800_000_000 + n * 7_200
        sql += "INSERT INTO sessions(id,started,updated,title,open) VALUES(\(n),\(at),\(at),'Session \(n)',0);"
        sql += "INSERT INTO answers(uuid,session,created,text) VALUES('\(UUID().uuidString)',\(n),\(at),'Answer \(n).');"
    }
    sql += "PRAGMA user_version=1;"
    precondition(sqlite3_exec(db,sql,nil,nil,nil) == SQLITE_OK)
    sqlite3_close(db)
    _ = chmod(path,0o600)
}
/// user_version, whether sessions has a uuid column, and the session and answer counts, read
/// with plain SQLite (read-write: a read-only connection cannot open a WAL file whose shared
/// memory file is gone; nothing is written).
private func inspect(_ path:String)->(version:Int32,uuid:Bool,sessions:Int32,answers:Int32) {
    var db:OpaquePointer?
    precondition(sqlite3_open(path,&db) == SQLITE_OK)
    defer {sqlite3_close(db)}
    func value(_ sql:String)->Int32 {
        var statement:OpaquePointer?
        defer {sqlite3_finalize(statement)}
        precondition(sqlite3_prepare_v2(db,sql,-1,&statement,nil) == SQLITE_OK)
        return sqlite3_step(statement) == SQLITE_ROW ? sqlite3_column_int(statement,0) : -1
    }
    return (value("PRAGMA user_version"),value("SELECT count(*) FROM pragma_table_info('sessions') WHERE name='uuid'") == 1,
            value("SELECT count(*) FROM sessions"),value("SELECT count(*) FROM answers"))
}
func migrationFailureTests() throws {
    defer {HistoryStore.migrationFault = nil}
    for (start,point) in [(1,"session"),(1,"version"),(2,"version")] {
        let folder = scratchFolder()
        defer {try? FileManager.default.removeItem(at:folder)}
        try AppSupport.ensurePrivateDirectory(folder)
        let path = folder.appendingPathComponent(HistoryStore.fileName).path
        writeVersion1(path,sessions:3)
        if start == 2 {try HistoryStore(directory:folder).close()}
        precondition(inspect(path) == (Int32(start),start == 2,3,3))
        var fired = false
        HistoryStore.migrationFault = { name,db in
            guard name == point, !fired else {return}
            fired = true
            interruptNextStep = true
            sqlite3_progress_handler(db,1,{ _ in
                guard interruptNextStep else {return 0}
                interruptNextStep = false
                return 1
            },nil)
        }
        var opened = true
        do {try HistoryStore(directory:folder).close()} catch {opened = false}
        HistoryStore.migrationFault = nil
        precondition(fired && !opened,"\(point) at version \(start): an interrupted open fails")
        precondition(inspect(path) == (Int32(start),start == 2,3,3),"\(point) at version \(start): nothing changed: \(inspect(path))")
        // The next open upgrades (or opens) it with every session and answer.
        let store = try HistoryStore(directory:folder)
        let loaded = store.sessions()
        store.close()
        precondition(loaded.count == 3 && Set(loaded.map(\.id)).count == 3 && loaded.flatMap(\.answers).count == 3,
                     "\(point) at version \(start): everything comes back")
        precondition(inspect(path) == (2,true,3,3))
    }
    print("PASS history upgrade: an interrupted session list or version read commits nothing and the next open upgrades everything (FINAL-05)")
}

@MainActor
func historyTests() throws {
    try storeTests()
    try leftoverTests()
    try fileSafetyTests()
    try archiveTests()
    try searchSpeedTests()
    groupingTests()
    try historyModelTests()
    try sessionIdentityTests()
    try migrationFailureTests()
    staleReloadTests()
    try removalFailureTests()
    try symlinkRemovalTests()
    try historyIntegrityTests()
    try shutdownTests()
}

/// REV-09: quitting right after Clear all (behind a slow read) or right after the last
/// answer loses neither. shutdown() waits for queued work, closes the database, and
/// drops anything asked for afterwards. Neon P1b-2: an unfinished removal stays visible
/// when nothing is left to show.
func shutdownTests() throws {
    let folder = scratchFolder()
    defer {try? FileManager.default.removeItem(at:folder)}
    let (defaults,cleanup) = scratchDefaults()
    defer {cleanup()}
    let archive = HistoryArchive(location:folder,prepare:{try AppSupport.ensurePrivateDirectory($0)},defaults:defaults)
    for i in 0..<5 {archive.record("Old answer \(i).",topic:nil,skydive:nil)}
    archive.flush()
    // The queue is busy (a long read stands in for it); Clear all and a new answer wait.
    archive.suspendQueue()
    archive.clearAll()
    archive.record("Last answer before quit.",topic:nil,skydive:nil)
    let finished = DispatchSemaphore(value:0)
    Thread {archive.shutdown();finished.signal()}.start()
    precondition(finished.wait(timeout:.now()+0.3) == .timedOut,"quit waits for the queued work")
    archive.resumeQueue()
    precondition(finished.wait(timeout:.now()+5) == .success)
    precondition(archive.withStore {$0 == nil},"the connection is closed")
    archive.record("After quit.",topic:nil,skydive:nil)
    archive.flush()
    // The next launch sees the Clear all done and the last answer kept, nothing after.
    let reopened = HistoryArchive(location:folder,prepare:{try AppSupport.ensurePrivateDirectory($0)},defaults:defaults)
    let texts = reopened.sessions(since:nil).flatMap(\.answers).map(\.text)
    precondition(texts == ["Last answer before quit."],"Clear all and the last answer both landed: \(texts)")
    reopened.flush()

    let settings = GeneralSettings(defaults:defaults,login:FakeLogin())
    let model = HistoryModel(settings:settings,archive:nil,load:{[]})
    model.problemCheck = {HistoryArchive.deleteProblem}
    model.reload()
    precondition(!model.hasHistory && model.banner == HistoryArchive.deleteProblem,"empty history still shows the warning")
    model.failedCheck = {true}
    model.reload()
    precondition(model.banner == nil,"the can't-open page shows the problem itself")
    print("PASS quit drains queued history work (Clear all behind a busy queue, the last answer) and closes; unfinished removals stay visible when empty")
}
