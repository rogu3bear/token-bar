import Foundation
import CryptoKit
import Darwin
import SQLite3

/// An append-only detail store. Pending rows become visible only after their usage ledger is durable.
/// A crash before the ledger save leaves invisible rows that can be retried at the same event ID.
final class RequestArchive {
    private var db: OpaquePointer?
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()
    private var inTransaction = false
    private var insertion: OpaquePointer?
    private var cachedCount: Int?
    private var countDataVersion: Int64?
    private(set) var countQueryCount = 0
    private(set) var decodedRowCount = 0
    private(set) var readVMSteps = 0
    private let url: URL
    /// Older admitted rows can live in lossless packs; see `pack(before:)`.
    private(set) var hasPacks = false
    private var decodedPacks: [(id: Int64, rows: [StoredRequest], positions: [String: Int])] = []
    init(url: URL, readOnly: Bool = false, refuseAliases: Bool = false) throws {
        self.url = url
        try open(readOnly: readOnly, refuseAliases: refuseAliases)
    }
    private func open(readOnly: Bool, refuseAliases: Bool) throws {
        let flags = (readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE) | (refuseAliases ? SQLITE_OPEN_NOFOLLOW : 0)
        guard sqlite3_open_v2(url.path, &db, flags, nil) == SQLITE_OK else { sqlite3_close(db); db = nil; throw Self.failure("Request details could not be opened") }
        do {
            sqlite3_busy_timeout(db, 3000)
            if !readOnly {
                try execute("CREATE TABLE IF NOT EXISTS requests (id TEXT PRIMARY KEY, group_key TEXT NOT NULL, date REAL NOT NULL, payload BLOB NOT NULL, admitted INTEGER NOT NULL DEFAULT 0) WITHOUT ROWID")
                // Pending details need only the acknowledgement index. Keep the existing
                // names so opening an older archive never rebuilds its full indexes.
                try execute("CREATE INDEX IF NOT EXISTS request_dates ON requests(date,id) WHERE admitted=1")
                try execute("CREATE INDEX IF NOT EXISTS request_pending ON requests(id) WHERE admitted=0")
                try execute("CREATE INDEX IF NOT EXISTS request_groups ON requests(group_key)")
                try PrivateFile.protect(url)
            }
            let packs = try prepare("SELECT 1 FROM sqlite_master WHERE type='table' AND name='request_packs'")
            defer { sqlite3_finalize(packs) }
            hasPacks = sqlite3_step(packs) == SQLITE_ROW
        } catch { sqlite3_close(db); db = nil; throw error }
    }
    deinit { sqlite3_finalize(insertion); if inTransaction { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }; sqlite3_close(db) }
    static func failure(_ message: String) -> NSError { NSError(domain: "TokenBar.RequestArchive", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw Self.failure("Request detail storage failed; existing data is retained") }
    }
    fileprivate func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw Self.failure("Request detail query failed") }
        return statement
    }
    fileprivate func bind(_ value: String, to statement: OpaquePointer, at index: Int32) {
        _ = value.withCString { sqlite3_bind_text(statement, index, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
    }
    /// Exact retained usage baseline, including pending rows whose ID the caller verifies.
    /// Only explicitly reconciled metadata recovery can enrich admitted details.
    func entry(id: String) throws -> Entry? {
        let statement = try prepare("SELECT payload FROM requests WHERE id=?")
        defer { sqlite3_finalize(statement) }
        bind(id, to: statement, at: 1)
        let status = sqlite3_step(statement)
        if status == SQLITE_DONE { return try packedRow(id: id).map { try decoder.decode(Entry.self, from: $0.row.payload) } }
        guard status == SQLITE_ROW, let bytes = sqlite3_column_blob(statement, 0) else { throw Self.failure("Request baseline unavailable") }
        return try decoder.decode(Entry.self, from: Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0))))
    }
    func begin() throws { try execute("BEGIN IMMEDIATE"); inTransaction = true }
    func commit() throws { try execute("COMMIT"); inTransaction = false }
    func rollback() {
        if inTransaction {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil); inTransaction = false
            cachedCount = nil
        }
    }
    /// Called only for an exclusively owned, derived cost reconstruction store.
    func resetReconstruction() throws {
        try execute("DELETE FROM requests")
        cachedCount = nil; countDataVersion = nil
    }
    func record(_ entry: Entry, admitted: Bool = false) throws {
        guard let id = entry.recordID else { throw Self.failure("Request detail identity is missing") }
        // Packed rows are admitted, and admitted rows are immutable here.
        if try packedRow(id: id) != nil { return }
        if insertion == nil {
            insertion = try prepare("INSERT INTO requests(id,group_key,date,payload,admitted) VALUES(?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET group_key=excluded.group_key, date=excluded.date, payload=excluded.payload, admitted=excluded.admitted WHERE requests.admitted=0")
        }
        let statement = insertion!
        sqlite3_reset(statement); sqlite3_clear_bindings(statement)
        defer { sqlite3_reset(statement) }
        bind(id, to: statement, at: 1); bind(CostRecovery.groupKey(entry), to: statement, at: 2)
        sqlite3_bind_double(statement, 3, entry.date.timeIntervalSince1970)
        let payload = try encoder.encode(entry)
        _ = payload.withUnsafeBytes { sqlite3_bind_blob(statement, 4, $0.baseAddress, Int32($0.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
        sqlite3_bind_int(statement, 5, admitted ? 1 : 0)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw Self.failure("Request details could not be retained; usage scan stopped") }
        if admitted, let count = cachedCount { cachedCount = count + Int(sqlite3_changes(db)) }
    }
    func acknowledge(isAdmitted: (String) throws -> Bool) throws {
        try acknowledgePages { ids, admit in
            for id in ids where try isAdmitted(id) { try admit(id) }
        }
    }
    func acknowledge(using store: LedgerStore, budget: ScanBudget? = nil) throws {
        try acknowledgePages(budget: budget) { ids, admit in
            // End the ledger read before mutating the archive.
            for id in try store.committedIDs(ids) { try admit(id) }
        }
    }
    private func acknowledgePages(budget: ScanBudget? = nil,
                                  _ visit: ([String], (String) throws -> Void) throws -> Void) throws {
        // Startup may have just recovered an older rollback journal. Recheck
        // before taking the writer and keep all pages in one transaction.
        try budget?.check()
        // Bounded pages avoid retaining an entire multi-million-record archive in memory.
        let read = try prepare("SELECT id FROM requests WHERE admitted=0 AND id>? ORDER BY id LIMIT 1000")
        let update = try prepare("UPDATE requests SET admitted=1 WHERE id=?")
        defer { sqlite3_finalize(read); sqlite3_finalize(update) }
        try begin(); var completed = false
        defer { if !completed { rollback() } }
        var last = ""
        while true {
            sqlite3_reset(read); bind(last, to: read, at: 1)
            var ids: [String] = []; var status = sqlite3_step(read)
            while status == SQLITE_ROW {
                ids.append(String(cString: sqlite3_column_text(read, 0))); status = sqlite3_step(read)
            }
            guard status == SQLITE_DONE else { throw Self.failure("Pending request details could not be read") }
            guard let next = ids.last else { break }; last = next
            try budget?.check()
            try visit(ids) { id in
                sqlite3_reset(update); bind(id, to: update, at: 1)
                guard sqlite3_step(update) == SQLITE_DONE else { throw Self.failure("Request details could not be acknowledged") }
                if let count = cachedCount { cachedCount = count + Int(sqlite3_changes(db)) }
            }
        }
        try budget?.check()
        try commit(); completed = true
    }
    func forEach(start: Date = .distantPast, end: Date = .distantFuture, group: String? = nil, _ visit: (Entry) throws -> Void) throws {
        // Loose and packed rows must come from one committed state.
        let snapshot = hasPacks && sqlite3_get_autocommit(db) != 0
        if snapshot { try execute("BEGIN") }
        defer { if snapshot { sqlite3_exec(db, "COMMIT", nil, nil, nil) } }
        // SQLite otherwise prefers request_dates for this ORDER BY and can scan
        // all admitted dates before applying group_key. Bind group reads to their index.
        let statement = try prepare("SELECT payload" + (hasPacks ? ",date,id" : "") + " FROM requests"
            + (group == nil ? "" : " INDEXED BY request_groups")
            + " WHERE admitted=1 AND date>=? AND date<=?"
            + (group == nil ? "" : " AND group_key=?") + " ORDER BY date,id")
        defer {
            readVMSteps += Int(sqlite3_stmt_status(statement, SQLITE_STMTSTATUS_VM_STEP, 0))
            sqlite3_finalize(statement)
        }
        sqlite3_bind_double(statement, 1, start.timeIntervalSince1970); sqlite3_bind_double(statement, 2, end.timeIntervalSince1970)
        if let group { bind(group, to: statement, at: 3) }
        func deliver(_ data: Data) throws {
            decodedRowCount += 1
            try visit(decoder.decode(Entry.self, from: data))
        }
        let packed = hasPacks ? try PackedRequests(self, start: start.timeIntervalSince1970, end: end.timeIntervalSince1970, group: group) : nil
        var older = try packed?.next()
        var status = sqlite3_step(statement)
        while status == SQLITE_ROW {
            try autoreleasepool {
                while let row = older, row.precedes(date: sqlite3_column_double(statement, 1), id: String(cString: sqlite3_column_text(statement, 2))) {
                    try deliver(row.payload); older = try packed?.next()
                }
                guard let bytes = sqlite3_column_blob(statement, 0) else { throw Self.failure("A retained request record is unreadable") }
                try deliver(Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0))))
            }
            status = sqlite3_step(statement)
        }
        guard status == SQLITE_DONE else { throw Self.failure("Request detail reading was interrupted") }
        while let row = older {
            try autoreleasepool { try deliver(row.payload); older = try packed?.next() }
        }
    }
    var count: Int {
        get throws {
            // Local admissions maintain the exact baseline. Other connections and
            // rolled-back transactions require a fresh baseline, never a guessed zero.
            let versionQuery = try prepare("PRAGMA data_version")
            defer { sqlite3_finalize(versionQuery) }
            guard sqlite3_step(versionQuery) == SQLITE_ROW else { throw Self.failure("Request detail version is unavailable") }
            let version = sqlite3_column_int64(versionQuery, 0)
            if countDataVersion != version { cachedCount = nil }
            if let cachedCount { return cachedCount }
            let statement = try prepare("SELECT (SELECT COUNT(*) FROM requests WHERE admitted=1)"
                + (hasPacks ? "+(SELECT COALESCE(SUM(count),0) FROM request_packs)" : "")); defer { sqlite3_finalize(statement) }
            guard sqlite3_step(statement) == SQLITE_ROW else { throw Self.failure("Request detail count is unavailable") }
            let count = Int(sqlite3_column_int64(statement, 0))
            countQueryCount += 1; cachedCount = count; countDataVersion = version
            return count
        }
    }
    @discardableResult
    func importAccepted(from source: RequestArchive, groups: Set<String>, accounts: [String: Account],
                        budget: ScanBudget? = nil, beforeChange: (() throws -> Void)? = nil) throws -> Int {
        try budget?.check()
        // Keep one atomic import, including enrichment of packed rows, but
        // recheck the process and disk during each potentially long pass.
        var visited = 0
        func visitRow() throws {
            visited += 1
            if visited % 1000 == 0 { try budget?.check() }
        }
        var allowed = groups
        let existing = try prepare("SELECT id,group_key,payload FROM requests WHERE admitted=1")
        let lookup = try source.prepare("SELECT payload FROM requests WHERE id=? AND group_key=? AND admitted=1")
        let destinationLookup = try prepare("SELECT group_key,payload FROM requests WHERE id=? AND admitted=1")
        defer { sqlite3_finalize(existing); sqlite3_finalize(lookup); sqlite3_finalize(destinationLookup) }
        /// One admitted destination row, loose or packed.
        func retained(_ id: String) throws -> (group: String, entry: Entry)? {
            sqlite3_reset(destinationLookup); bind(id, to: destinationLookup, at: 1)
            defer { sqlite3_reset(destinationLookup) }
            switch sqlite3_step(destinationLookup) {
            case SQLITE_ROW: return try (String(cString: sqlite3_column_text(destinationLookup, 0)), entry(destinationLookup, column: 1))
            case SQLITE_DONE: return try packedRow(id: id).map { try ($0.row.group, decoder.decode(Entry.self, from: $0.row.payload)) }
            default: throw Self.failure("Retained request details could not be compared")
            }
        }
        func entry(_ statement: OpaquePointer, column: Int32) throws -> Entry {
            guard let bytes = sqlite3_column_blob(statement, column) else { throw Self.failure("Retained request details are unreadable") }
            return try decoder.decode(Entry.self, from: Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column))))
        }
        func compatible(_ old: Entry, _ fresh: Entry, group: String) throws -> Bool {
            // The reconstructed source has no independent account authority. Preserve the
            // uniformly reconciled account, and require every other retained detail to agree.
            guard old.account == accounts[group] else { return false }
            guard old.tokens.cacheWrite5m == nil || old.tokens.cacheWrite5m == fresh.tokens.cacheWrite5m,
                  old.tokens.cacheWrite1h == nil || old.tokens.cacheWrite1h == fresh.tokens.cacheWrite1h,
                  old.tokens.thinking == nil || old.tokens.thinking == fresh.tokens.thinking,
                  old.observedSpeed == nil || old.observedSpeed == fresh.observedSpeed,
                  old.modelCalls == nil || old.modelCalls == fresh.modelCalls,
                  old.costIsPartial == nil || old.costIsPartial == fresh.costIsPartial else { return false }
            var normalized = fresh; normalized.account = old.account
            normalized.tokens.cacheWrite5m = old.tokens.cacheWrite5m; normalized.tokens.cacheWrite1h = old.tokens.cacheWrite1h
            normalized.tokens.thinking = old.tokens.thinking; normalized.observedSpeed = old.observedSpeed
            normalized.modelCalls = old.modelCalls; normalized.costIsPartial = old.costIsPartial
            // Older Grok turns incorrectly carried their aggregate as a request size.
            // Removing that false metadata does not alter their retained counters.
            if old.provider == "xai", fresh.modelCalls != 1, fresh.requestInputTokens == nil { normalized.requestInputTokens = old.requestInputTokens }
            let canonical = JSONEncoder(); canonical.outputFormatting = [.sortedKeys]
            return try canonical.encode(old) == canonical.encode(normalized)
        }
        func compareExisting(_ id: String, _ group: String, _ old: () throws -> Entry) throws {
            try visitRow()
            guard allowed.contains(group) else { return }
            sqlite3_reset(lookup); source.bind(id, to: lookup, at: 1); source.bind(group, to: lookup, at: 2)
            let found = sqlite3_step(lookup)
            if found == SQLITE_DONE { allowed.remove(group) }
            else if found == SQLITE_ROW {
                if try !compatible(old(), entry(lookup, column: 0), group: group) { allowed.remove(group) }
            } else { throw Self.failure("Recovered request identities could not be compared") }
        }
        var status = sqlite3_step(existing)
        while status == SQLITE_ROW {
            try autoreleasepool {
                try compareExisting(String(cString: sqlite3_column_text(existing, 0)), String(cString: sqlite3_column_text(existing, 1))) {
                    try entry(existing, column: 2)
                }
            }
            status = sqlite3_step(existing)
        }
        guard status == SQLITE_DONE else { throw Self.failure("Existing request identities could not be compared") }
        sqlite3_reset(existing)
        try forEachPack { _, rows in
            for row in rows { try compareExisting(row.id, row.group) { try decoder.decode(Entry.self, from: row.payload) } }
        }
        sqlite3_reset(lookup)
        // Also reject incoming IDs retained under another, possibly unaccepted group.
        try source.forEach { fresh in
            try visitRow()
            let group = CostRecovery.groupKey(fresh)
            guard allowed.contains(group), let id = fresh.recordID, let old = try retained(id) else { return }
            if old.group != group { allowed.remove(group) }
            else if try !compatible(old.entry, fresh, group: group) { allowed.remove(group) }
        }
        try budget?.check()
        try begin(); var completed = false
        defer { if !completed { rollback() } }
        let enrich = try prepare("UPDATE requests SET payload=? WHERE id=? AND admitted=1")
        defer { sqlite3_finalize(enrich) }
        var changed = false
        try source.forEach { value in
            try visitRow()
            let key = CostRecovery.groupKey(value)
            guard allowed.contains(key) else { return }
            var recovered = value; recovered.account = accounts[key]
            if try retained(recovered.recordID!)?.entry == recovered { return }
            // Let the caller preserve its rollback before the first actual
            // mutation. Successful return from this method commits those changes.
            if !changed { try beforeChange?(); changed = true }
            // Enrichment edits loose rows. A later retention pass packs them again.
            if let pack = try packedRow(id: recovered.recordID!)?.pack { try unpack(pack) }
            try record(recovered, admitted: true)
            // record() keeps admitted rows immutable during ingestion. This
            // explicit recovery has compared identities, counters and known
            // metadata above, and may add only the validated missing details.
            let payload = try encoder.encode(recovered)
            sqlite3_reset(enrich); sqlite3_clear_bindings(enrich)
            _ = payload.withUnsafeBytes { sqlite3_bind_blob(enrich, 1, $0.baseAddress, Int32($0.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
            bind(recovered.recordID!, to: enrich, at: 2)
            guard sqlite3_step(enrich) == SQLITE_DONE else { throw Self.failure("Recovered request metadata could not be saved") }
        }
        try budget?.check()
        try commit(); completed = true
        return groups.count - allowed.count
    }
}

/// One saved request row exactly as stored, before its payload is decoded.
struct StoredRequest: Equatable {
    var id: String
    var group: String
    var date: Double
    var payload: Data
    var fields: [Data] { [Data(id.utf8), Data(group.utf8), withUnsafeBytes(of: date.bitPattern.littleEndian) { Data($0) }, payload] }
    init(id: String, group: String, date: Double, payload: Data) {
        self.id = id; self.group = group; self.date = date; self.payload = payload
    }
    init(_ fields: [Data]) throws {
        guard fields.count == 4, fields[2].count == 8 else { throw RequestArchive.failure("A packed request row is unreadable") }
        id = String(decoding: fields[0], as: UTF8.self); group = String(decoding: fields[1], as: UTF8.self)
        date = Double(bitPattern: fields[2].withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) })
        payload = fields[3]
    }
    /// The archive's `ORDER BY date,id`, including SQLite's byte order for text.
    func precedes(date other: Double, id otherID: String) -> Bool {
        date == other ? id.utf8.lexicographicallyPrecedes(otherID.utf8) : date < other
    }
    /// Locates a pack without storing the 64-character identity again. A match
    /// is only a candidate: the pack's own identity decides.
    static func locator(_ id: String) -> Int64 {
        Int64(bitPattern: id.utf8.reduce(0xcbf29ce484222325 as UInt64) { ($0 ^ UInt64($1)) &* 0x100000001b3 })
    }
}

/// Packed rows in archive order. Packs written on different days can overlap
/// when a delayed record arrives, so buffered rows are merged by date and ID.
private final class PackedRequests {
    private let archive: RequestArchive
    private let packs: OpaquePointer
    private let start: Double, end: Double, group: String?
    private var upcoming: (id: Int64, first: Double)?
    private var buffer: [StoredRequest] = []
    private var position = 0
    init(_ archive: RequestArchive, start: Double, end: Double, group: String?) throws {
        self.archive = archive; self.start = start; self.end = end; self.group = group
        packs = try archive.prepare("SELECT id,first FROM request_packs WHERE last>=? AND first<=?"
            + (group == nil ? "" : " AND id IN (SELECT pack FROM request_pack_groups WHERE group_key=?)") + " ORDER BY first,id")
        sqlite3_bind_double(packs, 1, start); sqlite3_bind_double(packs, 2, end)
        if let group { archive.bind(group, to: packs, at: 3) }
        try advance()
    }
    deinit { sqlite3_finalize(packs) }
    private func advance() throws {
        switch sqlite3_step(packs) {
        case SQLITE_ROW: upcoming = (sqlite3_column_int64(packs, 0), sqlite3_column_double(packs, 1))
        case SQLITE_DONE: upcoming = nil
        default: throw RequestArchive.failure("Request detail reading was interrupted")
        }
    }
    func next() throws -> StoredRequest? {
        while let pack = upcoming, position == buffer.count || pack.first <= buffer[position].date {
            let rows = try archive.rows(inPack: pack.id).filter { $0.date >= start && $0.date <= end && (group == nil || $0.group == group) }
            buffer = Array(buffer[position...]) + rows
            position = 0
            buffer.sort { $0.precedes(date: $1.date, id: $1.id) }
            try advance()
        }
        guard position < buffer.count else { return nil }
        defer { position += 1 }
        return buffer[position]
    }
}

extension RequestArchive {
    fileprivate func rows(inPack id: Int64) throws -> [StoredRequest] { try decodedPack(id).rows }
    private func decodedPack(_ id: Int64) throws -> (id: Int64, rows: [StoredRequest], positions: [String: Int]) {
        if let index = decodedPacks.firstIndex(where: { $0.id == id }) {
            decodedPacks.append(decodedPacks.remove(at: index))
            return decodedPacks.last!
        }
        let statement = try prepare("SELECT count,payload FROM request_packs WHERE id=?")
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, id)
        guard sqlite3_step(statement) == SQLITE_ROW, let bytes = sqlite3_column_blob(statement, 1) else { throw Self.failure("Older request details are unreadable; they have been preserved") }
        let rows = try PackedRows.decode(Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 1))), fields: 4,
                                         count: Int(sqlite3_column_int64(statement, 0))).map(StoredRequest.init)
        let value = (id: id, rows: rows, positions: Dictionary(rows.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a }))
        if decodedPacks.count == 4 { decodedPacks.removeFirst() }
        decodedPacks.append(value)
        return value
    }
    private func packedRow(id: String) throws -> (pack: Int64, row: StoredRequest)? {
        guard hasPacks else { return nil }
        let statement = try prepare("SELECT pack FROM request_pack_ids WHERE locator=?")
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, StoredRequest.locator(id))
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                let pack = try decodedPack(sqlite3_column_int64(statement, 0))
                if let position = pack.positions[id] { return (pack.id, pack.rows[position]) }
            case SQLITE_DONE: return nil
            default: throw Self.failure("Older request details could not be located")
            }
        }
    }
    private func forEachPack(_ visit: (Int64, [StoredRequest]) throws -> Void) throws {
        guard hasPacks else { return }
        let statement = try prepare("SELECT id FROM request_packs ORDER BY id")
        defer { sqlite3_finalize(statement) }
        var status = sqlite3_step(statement)
        while status == SQLITE_ROW {
            let id = sqlite3_column_int64(statement, 0)
            try autoreleasepool { try visit(id, rows(inPack: id)) }
            status = sqlite3_step(statement)
        }
        guard status == SQLITE_DONE else { throw Self.failure("Older request details could not be read") }
    }
    private func run(_ sql: String, _ bindings: (OpaquePointer) -> Void = { _ in }) throws {
        let statement = try prepare(sql); defer { sqlite3_finalize(statement) }
        bindings(statement)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw Self.failure("Request detail storage failed; existing data is retained") }
    }
    /// Return one pack to ordinary rows inside the caller's transaction.
    private func unpack(_ pack: Int64) throws {
        let insert = try prepare("INSERT INTO requests(id,group_key,date,payload,admitted) VALUES(?,?,?,?,1)")
        defer { sqlite3_finalize(insert) }
        for row in try rows(inPack: pack) {
            sqlite3_reset(insert)
            bind(row.id, to: insert, at: 1); bind(row.group, to: insert, at: 2); sqlite3_bind_double(insert, 3, row.date)
            Self.bind(row.payload, to: insert, at: 4)
            guard sqlite3_step(insert) == SQLITE_DONE else { throw Self.failure("Older request details could not be restored for recovery") }
        }
        for table in ["request_pack_ids", "request_pack_groups"] { try run("DELETE FROM \(table) WHERE pack=?") { sqlite3_bind_int64($0, 1, pack) } }
        try run("DELETE FROM request_packs WHERE id=?") { sqlite3_bind_int64($0, 1, pack) }
        decodedPacks = []
    }
    private static func bind(_ data: Data, to statement: OpaquePointer, at index: Int32) {
        _ = data.withUnsafeBytes { sqlite3_bind_blob(statement, index, $0.baseAddress, Int32($0.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
    }

    /// Admitted rows a retention pass would pack, and all loose rows.
    func packable(before cutoff: Date) throws -> (older: Int, loose: Int) {
        let statement = try prepare("SELECT (SELECT COUNT(*) FROM requests WHERE admitted=1 AND date<?),(SELECT COUNT(*) FROM requests)")
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, cutoff.timeIntervalSince1970)
        guard sqlite3_step(statement) == SQLITE_ROW else { throw Self.failure("Request detail count is unavailable") }
        return (Int(sqlite3_column_int64(statement, 0)), Int(sqlite3_column_int64(statement, 1)))
    }
    /// Order-independent digest of every stored row and its admission state.
    /// Equal digests prove a rewrite neither lost, added nor changed a row.
    func contentDigest() throws -> [UInt64] {
        var result: [UInt64] = [0, 0, 0, 0, 0]
        func add(_ row: StoredRequest, admitted: Bool) {
            var hash = SHA256()
            for field in row.fields {
                withUnsafeBytes(of: UInt64(field.count)) { hash.update(bufferPointer: $0) }
                hash.update(data: field)
            }
            hash.update(data: Data([admitted ? 1 : 0]))
            hash.finalize().withUnsafeBytes { bytes in
                for word in 0..<4 { result[word] &+= bytes.loadUnaligned(fromByteOffset: word * 8, as: UInt64.self) }
            }
            result[4] += 1
        }
        let loose = try prepare("SELECT id,group_key,date,payload,admitted FROM requests ORDER BY id")
        defer { sqlite3_finalize(loose) }
        var status = sqlite3_step(loose)
        while status == SQLITE_ROW {
            try autoreleasepool { add(try Self.row(loose), admitted: sqlite3_column_int(loose, 4) == 1) }
            status = sqlite3_step(loose)
        }
        guard status == SQLITE_DONE else { throw Self.failure("Request details could not be verified") }
        try forEachPack { _, rows in for row in rows { add(row, admitted: true) } }
        return result
    }
    private static func row(_ statement: OpaquePointer) throws -> StoredRequest {
        guard let bytes = sqlite3_column_blob(statement, 3) else { throw failure("A retained request record is unreadable") }
        return StoredRequest(id: String(cString: sqlite3_column_text(statement, 0)), group: String(cString: sqlite3_column_text(statement, 1)),
                             date: sqlite3_column_double(statement, 2), payload: Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 3))))
    }

    /// Rewrite the archive beside itself with admitted rows older than `cutoff`
    /// packed, prove both files hold the same rows, then replace it atomically.
    /// Any failure leaves the original archive in place. Readers holding the
    /// original file finish on it. Called only by the scanner's serial owner.
    func pack(before cutoff: Date, budget: ScanBudget? = nil) throws {
        guard !inTransaction else { throw Self.failure("Request details are busy; packing waits for the next pass") }
        let files = FileManager.default
        let directory = url.deletingLastPathComponent()
        let temporary = Self.packingURL(for: url)
        // Discard an interrupted working file, never a directory or its contents.
        guard Darwin.unlink(temporary.path) == 0 || errno == ENOENT else {
            throw Self.failure("Could not clear the request archive working file")
        }
        let size = (try files.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? .max
        let free = (try files.attributesOfFileSystem(forPath: directory.path)[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
        // The rewrite holds the same rows in no more space than the original.
        guard free > size else { throw Self.failure("Not enough free disk space to pack older request details") }
        guard files.createFile(atPath: temporary.path, contents: nil, attributes: [.posixPermissions: PrivateFile.mode]) else {
            throw Self.failure("Could not create a private request archive")
        }
        var published = false
        defer { if !published { _ = Darwin.unlink(temporary.path) } }
        try run("ATTACH DATABASE ? AS packing") { bind(temporary.path, to: $0, at: 1) }
        do {
            defer { sqlite3_exec(db, "DETACH DATABASE packing", nil, nil, nil) }
            // Nothing reads the new file until it is verified and synchronized.
            try execute("PRAGMA packing.journal_mode=OFF; PRAGMA packing.synchronous=OFF")
            try writePacked(before: cutoff.timeIntervalSince1970, budget: budget)
        }
        do {
            let copy = try RequestArchive(url: temporary, readOnly: true)
            guard try copy.contentDigest() == contentDigest() else {
                throw Self.failure("Packed request details do not match the originals; the originals are retained")
            }
        }
        let descriptor = Darwin.open(temporary.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw Self.failure("Could not synchronize packed request details") }
        let synchronized = fcntl(descriptor, F_FULLFSYNC) == 0
        Darwin.close(descriptor)
        guard synchronized else { throw Self.failure("Could not synchronize packed request details") }
        sqlite3_finalize(insertion); insertion = nil
        guard sqlite3_close(db) == SQLITE_OK else { throw Self.failure("Request details are busy; packing waits for the next pass") }
        db = nil; decodedPacks = []; cachedCount = nil; countDataVersion = nil
        let replaced = !files.fileExists(atPath: url.path + "-journal") && rename(temporary.path, url.path) == 0
        published = replaced
        try open(readOnly: false, refuseAliases: false)
        guard replaced else { throw Self.failure("Packed request details could not replace the originals; the originals are retained") }
        let folder = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if folder >= 0 { fsync(folder); Darwin.close(folder) }
    }
    static func packingURL(for url: URL) -> URL { url.appendingPathExtension("packing") }

    private func writePacked(before cutoff: Double, budget: ScanBudget?) throws {
        try execute("""
            BEGIN;
            CREATE TABLE packing.requests (id TEXT PRIMARY KEY, group_key TEXT NOT NULL, date REAL NOT NULL, payload BLOB NOT NULL, admitted INTEGER NOT NULL DEFAULT 0) WITHOUT ROWID;
            CREATE TABLE packing.request_packs (id INTEGER PRIMARY KEY, first REAL NOT NULL, last REAL NOT NULL, count INTEGER NOT NULL, payload BLOB NOT NULL);
            CREATE TABLE packing.request_pack_ids (locator INTEGER NOT NULL, pack INTEGER NOT NULL, PRIMARY KEY(locator, pack)) WITHOUT ROWID;
            CREATE TABLE packing.request_pack_groups (group_key TEXT NOT NULL, pack INTEGER NOT NULL, PRIMARY KEY(group_key, pack)) WITHOUT ROWID;
            """)
        do {
            if hasPacks {
                for table in ["request_packs", "request_pack_ids", "request_pack_groups"] {
                    try run("INSERT INTO packing.\(table) SELECT * FROM main.\(table)")
                }
            }
            try run("INSERT INTO packing.requests SELECT id,group_key,date,payload,admitted FROM main.requests WHERE admitted<>1 OR date>=? ORDER BY id") {
                sqlite3_bind_double($0, 1, cutoff)
            }
            let source = try prepare("SELECT id,group_key,date,payload FROM main.requests WHERE admitted=1 AND date<? ORDER BY date,id")
            defer { sqlite3_finalize(source) }
            sqlite3_bind_double(source, 1, cutoff)
            var rows: [StoredRequest] = []
            func flush() throws {
                guard let first = rows.first, let last = rows.last else { return }
                try budget?.check()
                let payload = try PackedRows.encode(rows.map(\.fields))
                try run("INSERT INTO packing.request_packs(first,last,count,payload) VALUES(?,?,?,?)") {
                    sqlite3_bind_double($0, 1, first.date); sqlite3_bind_double($0, 2, last.date)
                    sqlite3_bind_int64($0, 3, Int64(rows.count)); Self.bind(payload, to: $0, at: 4)
                }
                let pack = sqlite3_last_insert_rowid(db)
                for locator in Set(rows.map { StoredRequest.locator($0.id) }) {
                    try run("INSERT INTO packing.request_pack_ids VALUES(?,?)") { sqlite3_bind_int64($0, 1, locator); sqlite3_bind_int64($0, 2, pack) }
                }
                for group in Set(rows.map(\.group)) {
                    try run("INSERT INTO packing.request_pack_groups VALUES(?,?)") { bind(group, to: $0, at: 1); sqlite3_bind_int64($0, 2, pack) }
                }
                rows = []
            }
            var status = sqlite3_step(source)
            while status == SQLITE_ROW {
                try autoreleasepool {
                    rows.append(try Self.row(source))
                    if rows.count == PackedRows.size { try flush() }
                }
                status = sqlite3_step(source)
            }
            guard status == SQLITE_DONE else { throw Self.failure("Older request details could not be read for packing") }
            try flush()
            try execute("""
                CREATE INDEX packing.request_dates ON requests(date,id) WHERE admitted=1;
                CREATE INDEX packing.request_pending ON requests(id) WHERE admitted=0;
                CREATE INDEX packing.request_groups ON requests(group_key);
                COMMIT;
                """)
        } catch {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }
}
