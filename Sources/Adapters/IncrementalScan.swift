import Foundation
import Darwin

/// Durable byte position; the boundary digest detects replacement/truncation
/// without rereading an unchanged transcript prefix.
struct ClaudeCursor: Codable, Equatable {
    var offset: UInt64
    var stamp: ClaudeFileCheck
    var boundary: String
}

struct ScanWork {
    var codexFiles = 0
    var codexBytes = 0
    var codexValidationBytes = 0
    var claudeBytes = 0
    var grokFiles = 0
    var openCodeRows = 0
}

enum CheckpointPhase: Equatable { case ledger, commit, acknowledge }

/// Legacy cursor/provider metadata bound to one JSON baseline. Version 2
/// also carries the entries appended after that baseline.
struct LedgerMetadataCheckpoint: Codable {
    var version = 1
    let baseline: UUID
    let metadata: Ledger
    var baseCount: Int?
    var appended: [Entry]?
}

extension UsageScanner {
    static func metadataURL(for stateURL: URL) -> URL {
        stateURL.deletingPathExtension().appendingPathExtension("checkpoint.json")
    }
    static func loadLedger(from url: URL) throws -> Ledger {
        if url.pathExtension == "sqlite" { return try LedgerStore.read(url) }
        let databaseURL = LedgerStore.url(for: url)
        let files = FileManager.default
        guard files.fileExists(atPath: databaseURL.path) else { return try loadLegacyLedger(from: url) }
        guard files.fileExists(atPath: url.path), try LedgerStore.isMigrationMarker(url) else {
            throw RequestArchive.failure("Saved SQLite usage has no migration marker; the profile is not ready to read")
        }
        return try LedgerStore.read(databaseURL)
    }

    static func loadLegacyLedger(from url: URL) throws -> Ledger {
        if try LedgerStore.isMigrationMarker(url) {
            throw RequestArchive.failure("The migrated usage database is missing; restore it from backup")
        }
        var ledger = try JSONDecoder().decode(Ledger.self, from: Data(contentsOf: url))
        let metadataURL = metadataURL(for: url)
        if FileManager.default.fileExists(atPath: metadataURL.path) {
            let checkpoint = try JSONDecoder().decode(LedgerMetadataCheckpoint.self, from: Data(contentsOf: metadataURL))
            let validShape = (checkpoint.version == 1 && checkpoint.baseCount == nil && checkpoint.appended == nil) ||
                (checkpoint.version == 2 && checkpoint.baseCount != nil && checkpoint.appended != nil)
            guard validShape, checkpoint.metadata.entries.isEmpty,
                  checkpoint.metadata.checkpointID == checkpoint.baseline else {
                throw RequestArchive.failure("Saved usage checkpoint is invalid; it has been preserved")
            }
            if checkpoint.baseline == ledger.checkpointID {
                guard checkpoint.baseCount == nil || checkpoint.baseCount == ledger.entries.count else {
                    throw RequestArchive.failure("The saved usage checkpoint does not match the ledger's entry count")
                }
                var restored = checkpoint.metadata
                restored.entries = ledger.entries + (checkpoint.appended ?? [])
                // The full ledger's recovery batch may still need indexing.
                restored.eventIDs = (restored.eventIDs ?? []).union(ledger.eventIDs ?? [])
                ledger = restored
            }
        }
        return ledger
    }
    func retainErrors(_ errors: [String], for provider: String, paths: Set<URL>? = nil) {
        let scope = paths.map { Set($0.map { $0.resolvingSymlinksInPath().path }) }
        let previous = ledger.sourceErrors?[provider]
        let failed = ledger.sourceErrorPaths?[provider]
        // A successful partial scan proves recovery only for its own failed
        // paths. Legacy/provider-wide errors require a full provider scan.
        if errors.isEmpty, previous != nil, let scope,
           failed == nil || failed!.isEmpty || !failed!.isSubset(of: scope) { return }
        var messages = Set(errors)
        if !errors.isEmpty, scope != nil, let previous { messages.formUnion(previous.components(separatedBy: "\n")) }
        let message = messages.isEmpty ? nil : messages.sorted().joined(separator: "\n")
        let unresolved: Set<String>?
        if message == nil || scope == nil { unresolved = nil }
        else if previous != nil && failed == nil { unresolved = nil }
        else { unresolved = (failed ?? []).union(scope!) }
        guard previous != message || failed != unresolved else { return }
        if ledger.sourceErrors == nil { ledger.sourceErrors = [:] }
        if ledger.sourceErrorPaths == nil { ledger.sourceErrorPaths = [:] }
        ledger.sourceErrors?[provider] = message
        ledger.sourceErrorPaths?[provider] = unresolved
        markMetadataDirty()
    }

    static func contains(_ paths: Set<URL>?, root: URL?) -> Bool {
        guard let paths else { return root != nil }
        guard let root else { return false }
        return paths.contains { $0.path == root.path || $0.path.hasPrefix(root.path + "/") }
    }

    /// Serial scanner queue only. Cursor/metadata mutations count as durable work;
    /// a polling timestamp alone does not.
    func markDirty() { dirtyGeneration &+= 1; ledger.reportRevision = UUID() }
    func markMetadataDirty() { dirtyGeneration &+= 1 }
    var needsSave: Bool { archiveAckPending || dirtyGeneration != savedGeneration }

    func saveIfNeeded(now: Date = Date(), force: Bool = false) throws {
        if let loadError { throw RequestArchive.failure(loadError) }
        try finishArchiveAcknowledgement()
        guard dirtyGeneration != savedGeneration,
              force || now.timeIntervalSince(lastSave) >= Self.saveInterval else { return }
        guard let ledgerStore else { throw RequestArchive.failure("The usage database is unavailable") }
        try checkpointWillRun?(.ledger)
        try ledgerStore.commit(ledger) { try checkpointWillRun?(.commit) }

        ledger.eventIDs = []
        savedGeneration = dirtyGeneration
        lastSave = now
        persistenceCount += 1
        archiveAckPending = requestArchive != nil
        try finishArchiveAcknowledgement()
    }

    func finishArchiveAcknowledgement() throws {
        guard archiveAckPending else { return }
        try checkpointWillRun?(.acknowledge)
        guard let ledgerStore else { throw RequestArchive.failure("The usage database is unavailable") }
        try requestArchive?.acknowledge(using: ledgerStore, budget: scanBudget)
        archiveAckPending = false
    }

    static func boundary(_ handle: FileHandle, offset: UInt64) throws -> String {
        let length = min(offset, 128)
        try handle.seek(toOffset: offset - length)
        let bytes = try handle.read(upToCount: Int(length)) ?? Data()
        return EventIdentity.hash(bytes)
    }

    func claudeTail(_ url: URL, key: String, stamp: ClaudeFileCheck,
                    consume: (Data) -> Void) throws -> ClaudeCursor {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var offset: UInt64 = 0
        if !rebuilding, let saved = ledger.claudeCursors?[key],
           saved.stamp.inode == stamp.inode, stamp.size >= saved.offset,
           !(stamp.size == saved.stamp.size && stamp.modified != saved.stamp.modified),
           try Self.boundary(handle, offset: saved.offset) == saved.boundary {
            offset = saved.offset
        }
        guard let file = fopen(url.path, "r") else { throw POSIXError(.EACCES) }
        defer { fclose(file) }
        guard fseeko(file, off_t(offset), SEEK_SET) == 0 else { throw POSIXError(.EIO) }
        var line: UnsafeMutablePointer<CChar>?
        var capacity = 0
        defer { free(line) }
        var checkedAt = offset
        while UInt64(ftello(file)) < stamp.size {
            let length = getline(&line, &capacity, file)
            guard length >= 0, let line else { break }
            lastWork.claudeBytes += length
            guard line[length - 1] == 10 else { break }
            autoreleasepool { consume(Data(bytes: line, count: length - 1)) }
            if let loadError { throw RequestArchive.failure(loadError) }
            offset = UInt64(ftello(file))
            if offset - checkedAt >= 4 * 1024 * 1024 {
                try checkScanBudget()
                checkedAt = offset
            }
        }
        if ferror(file) != 0 { throw POSIXError(.EIO) }
        return ClaudeCursor(offset: offset, stamp: stamp, boundary: try Self.boundary(handle, offset: offset))
    }
}

/// Stat and both digests describe the same opened descriptor used for parsing.
struct CodexContinuity: Codable, Equatable {
    var device: UInt64
    var inode: UInt64
    var size: UInt64
    var modified: Int64
    var modifiedNanos: Int64
    var changed: Int64
    var changedNanos: Int64
    var prefix: String = ""
    var boundary: String = ""

    init(_ descriptor: Int32) throws {
        var value = stat()
        guard fstat(descriptor, &value) == 0, value.st_size >= 0,
              (value.st_mode & S_IFMT) == S_IFREG else { throw POSIXError(.EIO) }
        device = UInt64(UInt32(bitPattern: value.st_dev)); inode = value.st_ino
        size = UInt64(value.st_size)
        modified = Int64(value.st_mtimespec.tv_sec); modifiedNanos = Int64(value.st_mtimespec.tv_nsec)
        changed = Int64(value.st_ctimespec.tv_sec); changedNanos = Int64(value.st_ctimespec.tv_nsec)
    }
    func sameFile(_ other: CodexContinuity) -> Bool { device == other.device && inode == other.inode }
}

/// A counter boundary is observation evidence, not proof of admission in either
/// date scope. While it is missing, only independently stated requests are safe.
struct CodexReconciliation: Codable, Equatable {
    var session: String?
    var previous: Tokens?
    var fingerprint: String?
    var covered: CodexCounterBoundary?
    var legacy: Bool?
    var resume: CodexCounterBoundary?
}
struct CodexCounterBoundary: Codable, Equatable {
    var session: String?
    var total: Tokens
    var date: Date
    var fingerprint: String
    var verifiedAt: Date?
}
enum CodexReadPhase { case opened, line, validated }

extension UsageScanner {
    private func codexAliases(_ url: URL) -> [String] {
        let path = url.resolvingSymlinksInPath().path
        let root = home.resolvingSymlinksInPath().path
        let relative = path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : path
        return [relative, path, "/private" + path, String(path.dropFirst(path.hasPrefix("/private/") ? 8 : 0))]
            .reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }
    func codexCursorKey(_ url: URL, historical: Bool) -> String {
        let cursors = historical ? (ledger.historyCursors ?? [:]) : ledger.cursors
        let aliases = codexAliases(url)
        // Never select a live cursor through the historical namespace (or vice
        // versa). Keep a reconciled primary stable while retaining legacy aliases.
        return aliases.first { cursors[$0]?.aliasWitness != nil } ??
            aliases.first { cursors[$0] != nil } ?? aliases[0]
    }
    func reconcileCodexAliases(_ url: URL, key: String, historical: Bool, cursor: inout Cursor) throws {
        let cursors = historical ? (ledger.historyCursors ?? [:]) : ledger.cursors
        let others = codexAliases(url).filter { $0 != key }.compactMap { alias in cursors[alias].map { (alias, $0) } }
        guard !others.isEmpty else { return }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let evidence = try encoder.encode(Dictionary(uniqueKeysWithValues: others))
        let witness = EventIdentity.hash(evidence)
        guard witness != cursor.aliasWitness else { return }
        let candidates = [cursor] + others.map { $0.1 }
        // This upper bound constrains reconciliation; it is never admitted as
        // usage. Incomparable legacy aliases must not pick a weaker baseline.
        var floor = Tokens()
        for candidate in candidates {
            for value in [candidate.previous, candidate.admittedBoundary?.total].compactMap({ $0 }) {
                floor.input = max(floor.input, value.input); floor.output = max(floor.output, value.output)
            }
        }
        let sessions = Set(candidates.compactMap(\.sourceSession))
        let session = sessions.count == 1 && candidates.allSatisfy({ $0.sourceSession != nil }) ? sessions.first : nil
        let date = candidates.compactMap { $0.admittedBoundary?.date }.max() ?? .distantPast
        cursor.reconciliation = CodexReconciliation(session: session, previous: floor, fingerprint: nil,
            covered: CodexCounterBoundary(session: session, total: floor, date: date, fingerprint: ""), legacy: true)
        cursor.continuity = nil
        cursor.aliasWitness = witness
        cursor.continuityGap = "Multiple legacy cursor aliases required reconciliation; prior totals retained and coverage remains incomplete."
    }
    private func codexDigest(_ descriptor: Int32, start: UInt64, length: Int) throws -> String {
        var bytes = Data(count: length)
        let count = bytes.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, length, off_t(start)) }
        guard count == length else { throw POSIXError(.EIO) }
        lastWork.codexValidationBytes += length
        return EventIdentity.hash(bytes)
    }
    func readLog(_ url: URL, session: String, key: String, cursor: Cursor,
                 account: Account?, poll: Date, historical: Bool, startDay: Date) throws {
        guard let file = fopen(url.path, "r") else { throw POSIXError(.EACCES) }
        defer { fclose(file) }
        let descriptor = fileno(file)
        let initial = try CodexContinuity(descriptor)
        func install(_ value: Cursor) {
            let saved = historical ? ledger.historyCursors?[key] : ledger.cursors[key]
            guard value != (saved ?? Cursor()) else { return }
            markMetadataDirty()
            if historical {
                if ledger.historyCursors == nil { ledger.historyCursors = [:] }
                ledger.historyCursors?[key] = value
                if rebuilding { ledger.cursors[key] = value }
            } else { ledger.cursors[key] = value }
        }
        guard historical || Date(timeIntervalSince1970: Double(initial.modified)) >= startDay else { install(cursor); return }
        try codexReadWillRun?(.opened, url)
        var next = cursor
        var continuous = false
        if let saved = cursor.continuity, saved.sameFile(initial), initial.size >= cursor.offset,
           !(initial.size == saved.size && (initial.modified != saved.modified || initial.modifiedNanos != saved.modifiedNanos || initial.changed != saved.changed || initial.changedNanos != saved.changedNanos)) {
            let prefix = try codexDigest(descriptor, start: 0, length: Int(min(cursor.offset, 256)))
            let boundary = try codexDigest(descriptor, start: cursor.offset - min(cursor.offset, 128), length: Int(min(cursor.offset, 128)))
            continuous = prefix == saved.prefix && boundary == saved.boundary
        }
        if !continuous {
            next = Cursor()
            next.continuityGap = cursor.continuityGap
            next.aliasWitness = cursor.aliasWitness
            next.admittedBoundary = cursor.admittedBoundary
            next.usageEpoch = cursor.usageEpoch
            if cursor.offset > 0 || cursor.previous != nil {
                let covered = cursor.admittedBoundary ?? (cursor.continuity == nil ? nil :
                    CodexCounterBoundary(session: cursor.sourceSession, total: Tokens(), date: .distantPast, fingerprint: ""))
                next.reconciliation = cursor.reconciliation ?? CodexReconciliation(session: cursor.sourceSession,
                    previous: cursor.previous, fingerprint: cursor.lastFingerprint, covered: covered, legacy: cursor.continuity == nil)
                next.reconciliation?.resume = nil
            }
        }
        guard next.offset <= initial.size, fseeko(file, off_t(next.offset), SEEK_SET) == 0 else { throw POSIXError(.EIO) }
        var line: UnsafeMutablePointer<CChar>?
        var capacity = 0
        defer { free(line) }
        // Only a rewind with an old recovery anchor needs to know the final
        // session before admitting copied parent records. Look ahead without
        // retaining the tail, then validate the same source for every window.
        var accountContinuous = continuous && cursor.discontinuousTail != true ||
            (cursor.offset == 0 && cursor.previous == nil)
        var uncheckedBytes = 0
        func accountForRead(_ length: Int) throws {
            uncheckedBytes += length
            if uncheckedBytes >= 4 * 1024 * 1024 {
                try checkScanBudget()
                uncheckedBytes = 0
            }
        }
        var replaySession: String?
        if (!continuous || cursor.discontinuousTail == true), next.reconciliation != nil {
            while UInt64(ftello(file)) < initial.size {
                let length = getline(&line, &capacity, file)
                guard length >= 0, let line, line[length - 1] == 10,
                      UInt64(ftello(file)) <= initial.size else { break }
                try accountForRead(length)
                lastWork.codexValidationBytes += length
                autoreleasepool {
                    let prefix = Data(bytes: line, count: min(length, 1024))
                    guard prefix.range(of: Data("session_meta".utf8)) != nil,
                          let root = try? JSONSerialization.jsonObject(with: Data(bytes: line, count: length - 1)) as? [String: Any],
                          root["type"] as? String == "session_meta",
                          let payload = root["payload"] as? [String: Any], let id = payload["id"] as? String else { return }
                    replaySession = id
                }
            }
            guard ferror(file) == 0, fseeko(file, off_t(next.offset), SEEK_SET) == 0 else { throw POSIXError(.EIO) }
        }
        func validate() throws -> CodexContinuity {
            var final = initial
            final.prefix = try codexDigest(descriptor, start: 0, length: Int(min(next.offset, 256)))
            final.boundary = try codexDigest(descriptor, start: next.offset - min(next.offset, 128), length: Int(min(next.offset, 128)))
            try codexReadWillRun?(.validated, url)
            guard try CodexContinuity(descriptor) == initial else {
                throw RequestArchive.failure("Session changed during reading; retrying without advancing its cursor")
            }
            // Path replacement must not combine the old opened file with a new
            // pathname's metadata or publish a cursor for the replacement bytes.
            let current = open(url.path, O_RDONLY | O_NONBLOCK)
            guard current >= 0 else { throw POSIXError(.ENOENT) }
            defer { close(current) }
            guard try CodexContinuity(current) == initial else {
                throw RequestArchive.failure("Session was replaced during reading; retrying without advancing its cursor")
            }
            return final
        }
        var observedRecords = false
        var more = true
        while more {
            var records: [Data] = []
            var bytes = 0
            // Checkpoint after a complete window. At most 4,095 extra IDs
            // can accumulate, even if a file starts just below the threshold.
            let limit = min(4096, scanBatchLimit)
            while UInt64(ftello(file)) < initial.size && records.count < limit && bytes < 4 * 1024 * 1024 {
                try codexReadWillRun?(.line, url)
                let length = getline(&line, &capacity, file)
                guard length >= 0, let line else { more = false; break }
                try accountForRead(length)
                lastWork.codexBytes += length
                guard line[length - 1] == 10, UInt64(ftello(file)) <= initial.size else { more = false; break }
                autoreleasepool {
                    let prefix = Data(bytes: line, count: min(length, 1024))
                    if ["token_count", "turn_context", "session_meta"].contains(where: { prefix.range(of: Data($0.utf8)) != nil }) {
                        records.append(Data(bytes: line, count: length - 1))
                        bytes += length
                    }
                }
                next.offset = UInt64(ftello(file))
            }
            guard ferror(file) == 0 else { throw POSIXError(.EIO) }
            more = more && next.offset < initial.size
            let final = try validate()
            observedRecords = observedRecords || !records.isEmpty
            for record in records {
                let previousSession = next.sourceSession
                // The scan queue drains its pool only when the whole scan returns.
                // Release each record's Foundation objects before reading the next.
                autoreleasepool {
                    consume(record, session: session, cursor: &next, account: account, poll: poll,
                            historical: historical, continuous: accountContinuous, replaySession: replaySession)
                }
                if previousSession != nil && previousSession != next.sourceSession { accountContinuous = false }
                if let loadError { throw RequestArchive.failure(loadError) }
            }
            // An intermediate checkpoint cannot establish a new resume fence.
            if !more, next.reconciliation != nil {
                if (observedRecords || !continuous), var observation = next.lastObservation, observation.date <= poll {
                    observation.verifiedAt = next.reconciliation?.resume?.verifiedAt ?? Date()
                    next.reconciliation?.resume = observation
                }
                next.continuityGap = "Source continuity is incomplete; retained prior totals and admitted only independently supported requests."
            }
            if next.offset == 0 && cursor.offset == 0 && records.isEmpty { install(cursor); return }
            next.continuity = final
            next.discontinuousTail = more && !accountContinuous ? true : nil
            install(next)
            try checkpointScanIfNeeded()
        }
    }
}
