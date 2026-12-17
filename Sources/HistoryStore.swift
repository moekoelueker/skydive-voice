import Foundation
import SQLite3

// Private, local answer history.
//
// Location: ~/Library/Application Support/Skydive Voice/History/History.sqlite
// (folder 0700 via AppSupport, files 0600, excluded from Time Machine).
// One serialized SQLite connection, owned by HistoryArchive's queue. No network
// code, no audio, no screen images. ReplyGate's in-memory Recent answers are
// separate: turning monitoring off or clearing Recent answers never touches this.
//
// Schema (PRAGMA user_version = 2):
//   sessions(id, started, updated, title, skydive_pid, skydive_start, open, uuid UNIQUE)
//     uuid (version 2) is the stable identity the History window selects, renames and
//     deletes by: SQLite can give a later session the row id of a deleted one (INS-09).
//     title is only the person's rename. The automatic title is derived at read
//     time from the earliest surviving answer, so deleted or expired answer text
//     never lingers in a title.
//   answers(id, uuid UNIQUE, session -> sessions.id ON DELETE CASCADE,
//           created, text, topic, note, spoken)
//     uuid is the stable identity used by Replay and playback callbacks.
// Times are wall-clock seconds since 1970.

struct HistoryEntry:Identifiable,Hashable {
    let uuid:UUID
    let session:Int64
    let created:Date
    var text:String
    var topic:String?
    var note:String?
    var spoken:Bool
    var id:UUID {uuid}
    // Case and accent folded text, note and topic for fast search.
    var folded = ""
}

struct HistorySession:Identifiable,Hashable {
    /// Stable identity (sessions.uuid). Every action in the window names this, never the row
    /// id, so a confirmation that stays open across retention or Clear all can never land on
    /// a newer session that reused the row (INS-09).
    let id:UUID
    /// The row id, for grouping answers as they load.
    var row:Int64 = 0
    var customTitle:String?
    var answers:[HistoryEntry]
    // Folded title, filled when loaded, for fast search.
    var foldedTitle = ""
    // The whole session's automatic title and time span, fixed when loaded. A search
    // result keeps only the matching answers but must not rename the session or move
    // it to another date group.
    var loadedTitle:String?
    var loadedStart:Date?
    var loadedEnd:Date?
    var autoTitle:String {
        if let loadedTitle {return loadedTitle}
        guard let first = answers.first else {return "Session"}
        return first.topic ?? HistoryText.autoTitle(first.text)
    }
    var title:String {customTitle ?? autoTitle}
    var started:Date {loadedStart ?? answers.first?.created ?? .distantPast}
    var ended:Date {loadedEnd ?? answers.last?.created ?? .distantPast}
    // Fixes the values above from the answers as loaded.
    mutating func seal() {
        loadedTitle = nil; loadedStart = nil; loadedEnd = nil
        let title = autoTitle, start = started, end = ended
        loadedTitle = title; loadedStart = start; loadedEnd = end
    }
}

enum HistoryKeep:Int,CaseIterable,Identifiable {
    case forever = 0, month = 30, week = 7
    var id:Int {rawValue}
    var title:String {
        switch self {
        case .forever: return "Forever"
        case .month: return "30 days"
        case .week: return "7 days"
        }
    }
    func cutoff(_ now:Date)->Date? {
        self == .forever ? nil : now.addingTimeInterval(-Double(rawValue)*86_400)
    }
    // A shorter period deletes saved answers, so it asks first.
    func shortens(_ old:HistoryKeep)->Bool {
        self != .forever && (old == .forever || rawValue < old.rawValue)
    }
}

enum HistoryText {
    // "The sky is blue today in Paris and Rome" -> "The sky is blue today in…"
    static func autoTitle(_ text:String)->String {
        let words = text.split(whereSeparator:\.isWhitespace)
        var title = words.prefix(6).joined(separator:" ")
        if title.count > 48 {title = String(title.prefix(48)).trimmingCharacters(in:.whitespaces)}
        let trimmed = title.trimmingCharacters(in:CharacterSet(charactersIn:".,;:!?").union(.whitespaces))
        let cut = words.count > 6 || title.count < words.joined(separator:" ").count
        let base = trimmed.isEmpty ? "Answer" : trimmed
        return cut ? base + "…" : base
    }
    /// Answers are kept whole (Neon shell 1: they were cut at 500 characters, and Replay and
    /// Copy lost the rest). The bound only stops a runaway read; questions keep 500.
    static let answerLimit = 20_000
    static func clean(_ value:String?,limit:Int = 500)->String? {
        guard let value else {return nil}
        let text = value.split(whereSeparator:\.isNewline).joined(separator:" ").trimmingCharacters(in:.whitespaces)
        return text.isEmpty ? nil : String(text.prefix(limit))
    }
    static func fold(_ text:String)->String {
        text.folding(options:[.caseInsensitive,.diacriticInsensitive,.widthInsensitive],locale:nil)
    }
}

// Every word in the query must appear in the answer, its question, its topic
// or the session title. Case, accent and width insensitive.
enum HistorySearch {
    static func terms(_ query:String)->[String] {
        query.split(whereSeparator:\.isWhitespace).map(String.init)
    }
    static func filter(_ sessions:[HistorySession],query:String)->[HistorySession] {
        let words = terms(query).map(HistoryText.fold)
        guard !words.isEmpty else {return sessions}
        return sessions.compactMap { session in
            let title = session.foldedTitle.isEmpty ? HistoryText.fold(session.title) : session.foldedTitle
            if words.allSatisfy({title.contains($0)}) {return session}
            let hits = session.answers.filter { entry in
                words.allSatisfy {entry.folded.contains($0) || title.contains($0)}
            }
            guard !hits.isEmpty else {return nil}
            var copy = session
            copy.answers = hits
            return copy
        }
    }
}

struct HistoryGroup:Identifiable,Equatable {
    let title:String
    var sessions:[HistorySession]
    var id:String {title}
    static let order = ["Today","Yesterday","Previous 7 Days","Older"]
    static func make(_ sessions:[HistorySession],now:Date,calendar:Calendar = .current)->[HistoryGroup] {
        let today = calendar.startOfDay(for:now)
        let yesterday = calendar.date(byAdding:.day,value:-1,to:today) ?? today
        let week = calendar.date(byAdding:.day,value:-7,to:today) ?? today
        var buckets:[String:[HistorySession]] = [:]
        for session in sessions.sorted(by:{$0.ended > $1.ended}) {
            let day = session.ended
            let key = day >= today ? "Today" : day >= yesterday ? "Yesterday" : day >= week ? "Previous 7 Days" : "Older"
            buckets[key,default:[]].append(session)
        }
        return order.compactMap { key in buckets[key].map {HistoryGroup(title:key,sessions:$0)} }
    }
}

enum HistoryError:Error {case open(String), schema(String)}

// Single-threaded. Only HistoryArchive's queue (or a test) touches it.
final class HistoryStore {
    static let sessionGap:TimeInterval = 30*60
    static let fileName = "History.sqlite"

    let url:URL
    private var db:OpaquePointer?
    private var current:Int64?
    private(set) var lastCheckpointOK = true
    // A checkpoint that could not finish (a reader held the WAL) is retried before
    // and after every later write, so removed text never stays in -wal for long.
    private(set) var checkpointOwed = false
    var changed:()->Void = {}
    var sideFiles:[URL] {["-wal","-shm"].map {URL(fileURLWithPath:url.path+$0)}}

    // The folder must already be private (AppSupport). It is verified again
    // here; the database and its side files are created 0600 and verified.
    init(directory:URL,privacy:(URL) throws -> Void = AppSupport.makePrivate) throws {
        try AppSupport.ensurePrivateDirectory(directory)
        // Resolve parent links (for example /var -> /private/var) so the
        // no-follow open below only ever refuses a link at the file itself.
        guard let real = realpath(directory.path,nil) else {throw HistoryError.open("Could not resolve the history folder")}
        let folder = URL(fileURLWithPath:String(cString:real),isDirectory:true)
        free(real)
        url = folder.appendingPathComponent(Self.fileName)
        for file in [url,URL(fileURLWithPath:url.path+"-wal"),URL(fileURLWithPath:url.path+"-shm")] {
            try AppSupport.checkOpenable(file)
        }
        // Create the file 0600 ourselves before SQLite or WAL ever touch it.
        let fd = open(url.path,O_WRONLY|O_CREAT|O_NOFOLLOW|O_CLOEXEC,0o600)
        guard fd >= 0 else {throw HistoryError.open("Could not create the history file")}
        Darwin.close(fd)
        try privacy(url)
        guard sqlite3_open_v2(url.path,&db,SQLITE_OPEN_READWRITE|SQLITE_OPEN_NOMUTEX|SQLITE_OPEN_NOFOLLOW,nil) == SQLITE_OK else {
            let reason = db.map {String(cString:sqlite3_errmsg($0))} ?? "unknown"
            sqlite3_close_v2(db)
            db = nil
            throw HistoryError.open(reason)
        }
        // secure_delete overwrites removed text in the file. Set on every open, and read
        // back: history refuses to open rather than run without it.
        do {
            guard exec("PRAGMA secure_delete=ON; PRAGMA foreign_keys=ON; PRAGMA cache_size=-256;"),
                  exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;"),
                  pragma("secure_delete") == "1", pragma("foreign_keys") == "1",
                  pragma("journal_mode")?.lowercased() == "wal" else {
                throw HistoryError.open("SQLite security settings did not apply")
            }
            try migrate()
            for file in sideFiles {try privacy(file)}
        } catch {
            sqlite3_close_v2(db)
            db = nil
            throw error
        }
    }
    deinit {close()}
    /// Closes the connection now. Every later call is a no-op.
    func close() {
        sqlite3_close_v2(db)
        db = nil
        current = nil
    }

    #if TESTING
    /// Tests: runs at named points of the schema upgrade ("version" before the version read,
    /// "session" after each session the version 2 upgrade enumerates) with the connection,
    /// so a fixture can make SQLite itself fail the next step there (FINAL-05).
    nonisolated(unsafe) static var migrationFault:((String,OpaquePointer?)->Void)?
    #endif
    private func fault(_ point:String) {
        #if TESTING
        Self.migrationFault?(point,db)
        #endif
    }

    // The version must be read successfully: a failed read is never taken for an empty file,
    // which would run version 1 again over a newer database (FINAL-05).
    private func migrate() throws {
        var read:Int?
        fault("version")
        guard query("PRAGMA user_version",row:{read = Int(sqlite3_column_int($0,0))}), let version = read else {
            throw HistoryError.schema("Could not read the history version: \(lastError)")
        }
        if version < 1 {try createVersion1()}
        if version < 2 {try addSessionIdentity()}
    }
    private func createVersion1() throws {
        let ok = exec("""
        BEGIN;
        CREATE TABLE IF NOT EXISTS sessions(
          id INTEGER PRIMARY KEY,
          started REAL NOT NULL,
          updated REAL NOT NULL,
          title TEXT,
          skydive_pid INTEGER,
          skydive_start REAL,
          open INTEGER NOT NULL DEFAULT 1);
        CREATE TABLE IF NOT EXISTS answers(
          id INTEGER PRIMARY KEY,
          uuid TEXT NOT NULL UNIQUE,
          session INTEGER NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
          created REAL NOT NULL,
          text TEXT NOT NULL,
          topic TEXT,
          note TEXT,
          spoken INTEGER NOT NULL DEFAULT 0);
        CREATE INDEX IF NOT EXISTS answers_by_session ON answers(session,created);
        CREATE INDEX IF NOT EXISTS answers_by_time ON answers(created);
        PRAGMA user_version=1;
        COMMIT;
        """)
        guard ok else {exec("ROLLBACK");throw HistoryError.schema(lastError)}
    }
    // Version 2: every session gets a random UUID, existing ones included, in one transaction.
    // Version 2 is committed only after the list of sessions was read to its end and every
    // session then has a valid UUID of its own; anything less rolls back and the file stays
    // at version 1 with everything in it, to try again on the next open (FINAL-05). A
    // session without one would be hidden by sessions() for good.
    private func addSessionIdentity() throws {
        func failed(_ reason:String) -> HistoryError {
            exec("ROLLBACK")
            return HistoryError.schema(reason)
        }
        guard exec("BEGIN; ALTER TABLE sessions ADD COLUMN uuid TEXT;") else {throw failed(lastError)}
        var rows:[Int64] = []
        let listed = query("SELECT id FROM sessions WHERE uuid IS NULL") { s in
            rows.append(sqlite3_column_int64(s,0))
            self.fault("session")
        }
        guard listed else {throw failed("Could not list the history sessions: \(lastError)")}
        for row in rows {
            guard query("UPDATE sessions SET uuid=? WHERE id=?",[UUID().uuidString,row]) else {throw failed(lastError)}
        }
        var identities:[String?] = []
        guard query("SELECT uuid FROM sessions",row:{identities.append(Self.text($0,0))}) else {
            throw failed("Could not check the history sessions: \(lastError)")
        }
        let valid = identities.compactMap {$0.flatMap(UUID.init(uuidString:))}
        guard valid.count == identities.count, Set(valid).count == valid.count else {
            throw failed("A history session has no identity of its own")
        }
        guard exec("CREATE UNIQUE INDEX IF NOT EXISTS sessions_by_uuid ON sessions(uuid); PRAGMA user_version=2; COMMIT;") else {
            throw failed(lastError)
        }
    }

    // MARK: SQLite helpers

    private var lastError:String {db.map {String(cString:sqlite3_errmsg($0))} ?? "closed"}
    private func pragma(_ name:String)->String? {
        var value:String?
        query("PRAGMA \(name)") {value = Self.text($0,0)}
        return value
    }
    @discardableResult
    private func exec(_ sql:String)->Bool {sqlite3_exec(db,sql,nil,nil,nil) == SQLITE_OK}
    private static let transient = unsafeBitCast(-1,to:sqlite3_destructor_type.self)
    @discardableResult
    private func query(_ sql:String,_ args:[Any?] = [],row:((OpaquePointer)->Void)? = nil)->Bool {
        var statement:OpaquePointer?
        guard sqlite3_prepare_v2(db,sql,-1,&statement,nil) == SQLITE_OK,let statement else {return false}
        defer {sqlite3_finalize(statement)}
        for (offset,value) in args.enumerated() {
            let index = Int32(offset+1)
            switch value {
            case let v as Bool: sqlite3_bind_int64(statement,index,v ? 1 : 0)
            case let v as Int64: sqlite3_bind_int64(statement,index,v)
            case let v as Int: sqlite3_bind_int64(statement,index,Int64(v))
            case let v as Int32: sqlite3_bind_int64(statement,index,Int64(v))
            case let v as Double: sqlite3_bind_double(statement,index,v)
            case let v as String: sqlite3_bind_text(statement,index,v,-1,Self.transient)
            default: sqlite3_bind_null(statement,index)
            }
        }
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_ROW {row?(statement);continue}
            return code == SQLITE_DONE
        }
    }
    private static func text(_ s:OpaquePointer,_ column:Int32)->String? {
        sqlite3_column_text(s,column).map {String(cString:$0)}
    }
    private var changes:Int {Int(sqlite3_changes(db))}
    // After anything that removes text: move the WAL into the main file and
    // truncate it, so old page images do not stay in -wal. A busy WAL is retried a
    // few times; if it still fails, the checkpoint stays owed and the caller reports it.
    @discardableResult
    func checkpoint()->Bool {
        var ok = false
        for attempt in 0..<4 {
            var log:Int32 = 0, done:Int32 = 0
            let code = sqlite3_wal_checkpoint_v2(db,nil,SQLITE_CHECKPOINT_TRUNCATE,&log,&done)
            ok = code == SQLITE_OK
            if ok || (code != SQLITE_BUSY && code != SQLITE_LOCKED) {break}
            if attempt < 3 {usleep(25_000)}
        }
        lastCheckpointOK = ok
        checkpointOwed = !ok
        return ok
    }
    // Retries an owed checkpoint. True when nothing is owed any more.
    @discardableResult
    func settle()->Bool {checkpointOwed ? checkpoint() : true}

    // MARK: Writing

    // Grouped into the current Skydive session unless 30 minutes passed since
    // the previous answer. After an app restart the same Skydive process
    // (pid and start time) continues its open session.
    @discardableResult
    func record(_ uuid:UUID,_ text:String,topic:String? = nil,spoken:Bool = false,at date:Date = Date(),
                skydive:SkydiveProcess? = nil)->Bool {
        guard let text = HistoryText.clean(text,limit:HistoryText.answerLimit) else {return false}
        let topic = HistoryText.clean(topic,limit:120)
        let time = date.timeIntervalSince1970
        var session = current
        if let id = session {
            var updated:Double?
            var open = false
            var owner:(pid:Int64,start:Double)?
            query("SELECT updated, open, skydive_pid, skydive_start FROM sessions WHERE id=?",[id]) {
                updated = sqlite3_column_double($0,0)
                open = sqlite3_column_int($0,1) == 1
                if sqlite3_column_type($0,2) != SQLITE_NULL {owner = (sqlite3_column_int64($0,2),sqlite3_column_double($0,3))}
            }
            if updated == nil || !open || abs(time - (updated ?? time)) > Self.sessionGap {session = nil}
            // Another Skydive process (a relaunch within 30 minutes) starts its own session.
            if let skydive, let owner, owner.pid != Int64(skydive.pid) || owner.start != skydive.started {session = nil}
        }
        if session == nil, let skydive {
            query("SELECT id, updated FROM sessions WHERE open=1 AND skydive_pid=? AND skydive_start=? ORDER BY updated DESC LIMIT 1",
                  [skydive.pid,skydive.started]) {
                if abs(time - sqlite3_column_double($0,1)) <= Self.sessionGap {session = sqlite3_column_int64($0,0)}
            }
        }
        exec("BEGIN")
        if session == nil {
            query("UPDATE sessions SET open=0 WHERE open=1")
            guard query("INSERT INTO sessions(uuid,started,updated,skydive_pid,skydive_start) VALUES(?,?,?,?,?)",
                        [UUID().uuidString,time,time,skydive?.pid,skydive?.started]) else {exec("ROLLBACK");return false}
            session = sqlite3_last_insert_rowid(db)
        }
        guard let session,
              query("INSERT INTO answers(uuid,session,created,text,topic,spoken) VALUES(?,?,?,?,?,?)",
                    [uuid.uuidString,session,time,text,topic,spoken]) else {
            exec("ROLLBACK")
            return false
        }
        query("UPDATE sessions SET updated=max(updated,?) WHERE id=?",[time,session])
        guard exec("COMMIT") else {exec("ROLLBACK");return false}
        current = session
        settle()
        changed()
        return true
    }

    // A Skydive launch or quit starts a new session for the next answer.
    func closeSession() {
        current = nil
        query("UPDATE sessions SET open=0 WHERE open=1")
    }
    func markSpoken(_ uuid:UUID) {
        query("UPDATE answers SET spoken=1 WHERE uuid=? AND spoken=0",[uuid.uuidString])
        if changes > 0 {changed()}
    }
    // Edits and deletions return false when the change or its checkpoint failed, so
    // the archive can say so: text the person removed must not linger unnoticed.
    @discardableResult
    func setNote(_ uuid:UUID,_ note:String?)->Bool {
        let ok = query("UPDATE answers SET note=? WHERE uuid=?",[HistoryText.clean(note),uuid.uuidString])
        let clean = checkpoint()
        changed()
        return ok && clean
    }
    @discardableResult
    func rename(_ session:UUID,to title:String?)->Bool {
        let ok = query("UPDATE sessions SET title=? WHERE uuid=?",[HistoryText.clean(title,limit:80),session.uuidString])
        let clean = checkpoint()
        changed()
        return ok && clean
    }
    @discardableResult
    func delete(_ uuid:UUID)->Bool {
        let ok = query("DELETE FROM answers WHERE uuid=?",[uuid.uuidString]) && dropEmptySessions()
        let clean = checkpoint()
        changed()
        return ok && clean
    }
    @discardableResult
    func delete(session id:UUID)->Bool {
        let ok = query("DELETE FROM sessions WHERE uuid=?",[id.uuidString])
        forgetCurrentIfGone()
        let clean = checkpoint()
        changed()
        return ok && clean
    }
    // The number of answers removed, or nil when the deletion or its checkpoint failed.
    @discardableResult
    func prune(before date:Date)->Int? {
        guard query("DELETE FROM answers WHERE created < ?",[date.timeIntervalSince1970]) else {return nil}
        let removed = changes
        guard removed > 0 else {return settle() ? 0 : nil}
        let ok = dropEmptySessions()
        let clean = checkpoint()
        changed()
        return ok && clean ? removed : nil
    }
    @discardableResult
    private func dropEmptySessions()->Bool {
        let ok = query("DELETE FROM sessions WHERE NOT EXISTS (SELECT 1 FROM answers WHERE answers.session=sessions.id)")
        forgetCurrentIfGone()
        return ok
    }
    private func forgetCurrentIfGone() {
        guard let id = current else {return}
        var exists = false
        query("SELECT 1 FROM sessions WHERE id=?",[id]) {_ in exists = true}
        if !exists {current = nil}
    }

    // MARK: Reading

    var isEmpty:Bool {
        var found = false
        query("SELECT 1 FROM answers LIMIT 1") {_ in found = true}
        return !found
    }
    var answerCount:Int {
        var count = 0
        query("SELECT count(*) FROM answers") {count = Int(sqlite3_column_int64($0,0))}
        return count
    }
    // Newest session first, answers in time order. Answers older than the
    // cutoff are never returned, even before the next prune runs.
    func sessions(since cutoff:Date? = nil)->[HistorySession] {
        var sessions:[Int64:HistorySession] = [:]
        query("SELECT id, uuid, title FROM sessions") { s in
            guard let raw = Self.text(s,1), let uuid = UUID(uuidString:raw) else {return}
            let row = sqlite3_column_int64(s,0)
            sessions[row] = HistorySession(id:uuid,row:row,customTitle:Self.text(s,2),answers:[])
        }
        query("SELECT uuid, session, created, text, topic, note, spoken FROM answers WHERE created >= ? ORDER BY created, id",
              [cutoff?.timeIntervalSince1970 ?? -Double.greatestFiniteMagnitude]) { s in
            guard let raw = Self.text(s,0), let uuid = UUID(uuidString:raw) else {return}
            let session = sqlite3_column_int64(s,1)
            let text = Self.text(s,3) ?? "", topic = Self.text(s,4), note = Self.text(s,5)
            var entry = HistoryEntry(uuid:uuid,session:session,created:Date(timeIntervalSince1970:sqlite3_column_double(s,2)),
                                     text:text,topic:topic,note:note,spoken:sqlite3_column_int(s,6) == 1)
            entry.folded = HistoryText.fold([text,note ?? "",topic ?? ""].joined(separator:"\u{1}"))
            sessions[session]?.answers.append(entry)
        }
        return sessions.values.filter {!$0.answers.isEmpty}.map { session in
            var loaded = session
            loaded.seal()
            loaded.foldedTitle = HistoryText.fold(loaded.title)
            return loaded
        }.sorted {$0.ended > $1.ended}
    }
    func search(_ text:String,since cutoff:Date? = nil)->[HistorySession] {
        HistorySearch.filter(sessions(since:cutoff),query:text)
    }
}

// MARK: - Archive

// Owns the one connection on a serial utility queue. Every write, prune,
// delete and Clear all runs there in order, so a later Clear all always wins
// over earlier queued writes. Writes check history.enabled when they run, so
// an opt-out also stops records that were already queued. A failure to open
// only disables history; recognition and speech never wait on this queue.
//
// Removal never fails quietly: a delete, rename, retention prune or Clear all
// whose SQL, checkpoint or file deletion failed sets `problem`, which the History
// window shows. Clear all opens the app's own folders without following links,
// deletes the database and its side files, checks they are gone, and only then
// creates a fresh database; if anything stayed, the old file is not reopened.
// History also refuses to open when its folder cannot be kept out of Time Machine.
//
// Remove Skydive Voice data (DataRemoval) posts .skydiveVoiceWillRemoveData on
// the main thread right before it deletes the app's folder. The archive then
// finishes queued work and closes the connection before returning, so no open
// file survives the removal, and it writes nothing (no folder is recreated) until
// setup completes again (resumeAfterRemoval).
final class HistoryArchive {
    let location:URL
    private let prepare:(URL) throws -> URL
    private let privacy:(URL) throws -> Void
    private let exclude:(URL) throws -> Void
    /// How many trailing components of `location` are the app's own folders.
    private let owned:Int
    private let defaults:UserDefaults
    private let queue = DispatchQueue(label:"skydivevoice.history",qos:.utility)
    private var store:HistoryStore?            // queue only
    private var openFailed = false             // queue only
    private var shutDown = false               // queue only: set after the quit drain
    private let state = NSLock()
    private var failedFlag = false
    private var problemText:String?
    private var removedFlag = false
    private var closedFlag = false
    private var removal:NSObjectProtocol?
    var changed:()->Void = {}                  // delivered on main

    static let deleteProblem = "Some history could not be removed. Quit Skydive Voice, open it again, and try once more."
    static let clearProblem = "Clear all didn’t finish: some history files could not be deleted. Quit Skydive Voice, open it again, and try once more."
    static let backupProblem = "History is off: its folder could not be kept out of Time Machine backups."

    static func defaultLocation()->URL {
        AppSupport.applicationSupport
            .appendingPathComponent(AppSupport.folderName,isDirectory:true)
            .appendingPathComponent("History",isDirectory:true)
    }
    init(location:URL = HistoryArchive.defaultLocation(),
         prepare:@escaping (URL) throws -> URL = {_ in try AppSupport.subdirectory("History")},
         privacy:@escaping (URL) throws -> Void = AppSupport.makePrivate,
         exclude:@escaping (URL) throws -> Void = AppSupport.excludeFromBackup,
         owned:Int = 2,
         defaults:UserDefaults = .standard) {
        self.location = location
        self.prepare = prepare
        self.privacy = privacy
        self.exclude = exclude
        self.owned = owned
        self.defaults = defaults
        // Delivered synchronously on the posting thread, before the files go.
        removal = NotificationCenter.default.addObserver(forName:.skydiveVoiceWillRemoveData,object:nil,queue:nil) { [weak self] _ in
            self?.closeForRemoval()
        }
    }
    deinit {
        if let removal {NotificationCenter.default.removeObserver(removal)}
    }

    var enabled:Bool {defaults.object(forKey:SetupState.historyEnabledKey) as? Bool ?? true}
    var fileExists:Bool {FileManager.default.fileExists(atPath:location.appendingPathComponent(HistoryStore.fileName).path)}
    var failed:Bool {state.withLock {failedFlag}}
    /// What went wrong with a removal or with opening, for the History window. Nil when fine.
    var problem:String? {state.withLock {problemText}}
    /// True after Remove Skydive Voice data, until setup completes again.
    var removed:Bool {state.withLock {removedFlag}}
    private func report(_ text:String?) {state.withLock {problemText = text}}

    private func open(create:Bool)->HistoryStore? {
        if let store {return store}
        guard !openFailed, !removed, !shutDown, create || fileExists else {return nil}
        do {
            let folder = try prepare(location)
            do {try exclude(folder)} catch {
                report(Self.backupProblem)
                throw error
            }
            let opened = try HistoryStore(directory:folder,privacy:privacy)
            opened.changed = { [weak self] in DispatchQueue.main.async {self?.changed()} }
            store = opened
        } catch {
            openFailed = true
            state.withLock {failedFlag = true}
        }
        return store
    }
    // A removal finished: clear an earlier problem when it worked, keep or set it when not.
    private func removalResult(_ ok:Bool) {
        if ok {
            if problem == Self.deleteProblem {report(nil)}
        } else {
            report(Self.deleteProblem)
            DispatchQueue.main.async {self.changed()}
        }
    }

    // Returns the record's identity at once. The write happens later on the
    // queue, and only if history is still on at that moment.
    @discardableResult
    func record(_ text:String,topic:String?,at date:Date = Date(),skydive:SkydiveProcess?)->UUID {
        let uuid = UUID()
        enqueue {
            guard self.enabled else {return}
            self.open(create:true)?.record(uuid,text,topic:topic,at:date,skydive:skydive)
        }
        return uuid
    }
    // Every write goes through here: after shutdown() started, nothing new is queued. The
    // check and the queueing happen under one lock, the same lock shutdown() sets its flag
    // under, so work is either queued before shutdown's drain (and finishes before the
    // connection closes) or refused; it can never land after it (Neon round 3).
    private func enqueue(_ work:@escaping ()->Void) {
        state.withLock {
            guard !closedFlag else {return}
            queue.async(execute:work)
        }
    }
    func markSpoken(_ uuid:UUID) {enqueue {self.open(create:false)?.markSpoken(uuid)}}
    func setNote(_ uuid:UUID,_ note:String?) {enqueue {self.open(create:false).map {self.removalResult($0.setNote(uuid,note))}}}
    func rename(_ session:UUID,to title:String?) {enqueue {self.open(create:false).map {self.removalResult($0.rename(session,to:title))}}}
    func delete(_ uuid:UUID) {enqueue {self.open(create:false).map {self.removalResult($0.delete(uuid))}}}
    func delete(session:UUID) {enqueue {self.open(create:false).map {self.removalResult($0.delete(session:session))}}}
    func closeSession() {enqueue {self.store?.closeSession()}}
    func prune(before date:Date) {enqueue {self.open(create:false).map {self.removalResult($0.prune(before:date) != nil)}}}

    // Close the connection, delete the database and its side files, check they are
    // gone, then recreate. Refuses a folder chain with a link in it (R42).
    func clearAll() {
        enqueue {
            guard !self.shutDown else {return}
            self.store?.close()
            self.store = nil
            let name = HistoryStore.fileName
            var info = stat()
            let missing = lstat(self.location.path,&info) != 0 && errno == ENOENT
            do {
                // Nothing saved yet: nothing to delete.
                if !missing {
                    let folder = try AppSupport.openOwnedDirectory(self.location,owned:self.owned)
                    defer {Darwin.close(folder)}
                    try AppSupport.removeFiles([name,name+"-wal",name+"-shm",name+"-journal"],in:folder)
                }
            } catch {
                // Something stayed (or the folder is not ours, or a link sits where it
                // was): never reopen the old file.
                self.openFailed = true
                self.state.withLock {self.failedFlag = true}
                self.report(Self.clearProblem)
                DispatchQueue.main.async {self.changed()}
                return
            }
            self.openFailed = false
            self.state.withLock {self.failedFlag = false}
            self.report(nil)
            if self.enabled {_ = self.open(create:true)}
            DispatchQueue.main.async {self.changed()}
        }
    }

    // Runs queued work, then closes the connection and clears a failed open, so the
    // files can be deleted. The History window reloads and finds nothing. Nothing is
    // written again until resumeAfterRemoval().
    func closeForRemoval() {
        state.withLock {removedFlag = true}
        queue.sync {
            store?.close()
            store = nil
            openFailed = false
            state.withLock {failedFlag = false;problemText = nil}
        }
        DispatchQueue.main.async {self.changed()}
    }
    /// Setup completed again after a removal: history may create its files again.
    func resumeAfterRemoval() {state.withLock {removedFlag = false}}

    /// Quit (REV-09). Work already queued (a Clear all, a delete, the last recognized
    /// answer, a question edit) finishes, then the connection closes, before this returns;
    /// anything asked for later is dropped. AppKit exits right after
    /// applicationWillTerminate, so nothing queued may be left behind it.
    func shutdown() {
        state.withLock {closedFlag = true}
        queue.sync {
            store?.close()
            store = nil
            shutDown = true
        }
    }

    // Synchronous read. Never creates the file.
    func sessions(since cutoff:Date?)->[HistorySession] {
        queue.sync {open(create:false)?.sessions(since:cutoff) ?? []}
    }
    // The same read off the main thread: it waits behind queued writes on the archive's
    // queue, never on main. `done` runs on that queue; the caller hops to main.
    func loadSessions(since cutoff:Date?,_ done:@escaping ([HistorySession])->Void) {
        queue.async {done(self.open(create:false)?.sessions(since:cutoff) ?? [])}
    }
    func flush() {queue.sync {}}
    #if TESTING
    func suspendQueue() {queue.suspend()}
    func resumeQueue() {queue.resume()}
    func withStore<T>(_ body:(HistoryStore?)->T)->T {queue.sync {body(store)}}
    #endif
}
