import Foundation

/// Bounds what the saved usage store keeps on disk. Rows older than the window
/// are packed without loss, and rollback copies are removed once unnecessary.
/// No total, history row, identity or export depends on the window.
enum LedgerRetention {
    /// The longest rolling report is 30 days. Five more days cover calendar and
    /// time-zone boundaries and delayed records, so rows that ordinary scans and
    /// rolling reports touch stay unpacked. Longer and custom ranges read packs.
    static let window: TimeInterval = 35 * 86400
    static let rollbackCap = 2
    /// Below this many older rows a rewrite costs more disk writes than it saves.
    static let minimumRows = 20_000
    static let interval: TimeInterval = 86400
    static let applyKey = "ledgerRetention.apply"

    static func applies(defaults: UserDefaults, preview: Bool) -> Bool {
        !preview && (defaults.object(forKey: applyKey) == nil || defaults.bool(forKey: applyKey))
    }

    static func cutoff(now: Date) -> Date { Calendar.current.startOfDay(for: now.addingTimeInterval(-window)) }

    /// Cost-recovery rollback copies, newest first. Only this app's exact names
    /// and regular files qualify.
    static func rollbacks(beside stateURL: URL) -> [(url: URL, bytes: Int)] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: stateURL.deletingLastPathComponent(), includingPropertiesForKeys: Array(keys))) ?? []
        return files.compactMap { url -> (url: URL, date: Date, bytes: Int)? in
            let prefix = "ledger-before-cost-", name = url.deletingPathExtension().lastPathComponent
            guard ["json", "sqlite"].contains(url.pathExtension), name.hasPrefix(prefix), UUID(uuidString: String(name.dropFirst(prefix.count))) != nil,
                  let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true, let date = values.contentModificationDate else { return nil }
            return (url, date, values.fileSize ?? 0)
        }.sorted { $0.date == $1.date ? $0.url.path > $1.url.path : $0.date > $1.date }.map { ($0.url, $0.bytes) }
    }
    static func removeSurplusRollbacks(beside stateURL: URL, preserving active: URL? = nil) {
        // The recovery in progress owns the newest snapshot even if the clock moved back.
        let others = rollbacks(beside: stateURL).filter { $0.url.lastPathComponent != active?.lastPathComponent }
        for copy in others.dropFirst(active == nil ? rollbackCap : rollbackCap - 1) {
            try? FileManager.default.removeItem(at: copy.url)
        }
    }

    /// What a pass would do, without changing anything. File names, sizes and counts only.
    static func report(stateURL: URL, now: Date = Date()) -> String {
        let cutoff = cutoff(now: now), copies = rollbacks(beside: stateURL)
        var lines = ["report only: nothing was changed", "window_days=\(Int(window / 86400))"]
        for (index, copy) in copies.enumerated() {
            lines.append("\(index < rollbackCap ? "keep" : "remove") \(copy.url.lastPathComponent) bytes=\(copy.bytes)")
        }
        lines.append("rollback_bytes=\(copies.reduce(0) { $0 + $1.bytes }) removable_bytes=\(copies.dropFirst(rollbackCap).reduce(0) { $0 + $1.bytes })")
        let archive = stateURL.deletingPathExtension().appendingPathExtension("requests.sqlite")
        do {
            let rows = try RequestArchive(url: archive, readOnly: true).packable(before: cutoff)
            lines.append("request_rows_to_pack=\(rows.older) unpacked_request_rows=\(rows.loose) due=\(isDue(older: rows.older, loose: rows.loose))")
        } catch { lines.append("request_rows=unavailable (\(error.localizedDescription))") }
        return lines.joined(separator: "\n")
    }
    /// Pack once a quarter of the loose rows are old, so each rewrite is paid for.
    static func isDue(older: Int, loose: Int, minimum: Int = minimumRows) -> Bool { older >= max(minimum, loose / 4) && older > 0 }

    /// Tokens and events per day, task and model. Recovery may only enrich these.
    static func usage(_ entries: [Entry]) -> [String: [Int]] {
        var result: [String: [Int]] = [:]
        for entry in entries {
            let tokens = entry.tokens
            let values = [tokens.input, tokens.cached, tokens.output, tokens.reasoning, entry.eventCount]
            result[CostRecovery.groupKey(entry), default: [0, 0, 0, 0, 0]] = zip(result[CostRecovery.groupKey(entry)] ?? [0, 0, 0, 0, 0], values).map(+)
        }
        return result
    }
}

extension UsageScanner {
    /// The recovered ledger is durable and still states exactly the usage it replaced.
    func recoveryIsVerified(original: [Entry]) -> Bool {
        guard loadError == nil, !needsSave, let stored = try? LedgerStore.read(LedgerStore.url(for: stateURL)) else { return false }
        return stored.entries == ledger.entries && LedgerRetention.usage(stored.entries) == LedgerRetention.usage(original)
    }

    /// Serial scanner queue only, at most daily. A failure keeps the original rows.
    func maintainRetention(now: Date = Date(), minimumRows: Int = LedgerRetention.minimumRows) throws {
        guard appliesRetention, loadError == nil, !rebuilding, let ledgerStore,
              lastRetention.map({ now.timeIntervalSince($0) >= LedgerRetention.interval || now < $0 }) != false else { return }
        lastRetention = now
        LedgerRetention.removeSurplusRollbacks(beside: stateURL)
        let cutoff = LedgerRetention.cutoff(now: now)
        let pages = ledgerStore.packablePages(before: cutoff)
        let rows = try requestArchive?.packable(before: cutoff) ?? (older: 0, loose: 0)
        let packsLedger = LedgerRetention.isDue(older: pages.count * PackedRows.size, loose: 0, minimum: minimumRows)
        let packsArchive = LedgerRetention.isDue(older: rows.older, loose: rows.loose, minimum: minimumRows)
        guard packsLedger || packsArchive else { return }
        try ledgerStore.pack(pages: packsLedger ? pages : [])
        if packsLedger { try ledgerStore.reclaimSpace() }
        guard packsArchive, let requestArchive else { return }
        do { try requestArchive.pack(before: cutoff) }
        catch {
            // The original file is still in place; only a failed reopen stops admission.
            if (try? requestArchive.count) == nil { loadError = "Request details could not be reopened; they have been preserved" }
            throw error
        }
    }
}
