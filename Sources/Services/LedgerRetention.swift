import Foundation
import Darwin

/// Cooperative limits for the installed scanner. Leave room for other apps,
/// WAL checkpoints and rollback journals. Never delete saved data to make room.
struct ScanBudget {
    static let reserve: UInt64 = 5_000_000_000
    var available: () throws -> UInt64
    var footprint: () throws -> UInt64
    var memoryLimit: UInt64

    static func local(_ directory: URL) -> Self {
        Self(available: {
            let attributes = try FileManager.default.attributesOfFileSystem(forPath: directory.path)
            guard let bytes = attributes[.systemFreeSize] as? NSNumber else {
                throw RequestArchive.failure("Could not determine free space for usage history")
            }
            return bytes.uint64Value
        }, footprint: {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
            let status = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                }
            }
            guard status == KERN_SUCCESS else { throw RequestArchive.failure("Could not check usage scan memory") }
            return info.phys_footprint
        }, memoryLimit: min(4_294_967_296, ProcessInfo.processInfo.physicalMemory / 4))
    }

    func check(extraBytes: UInt64 = 0) throws {
        let free = try available()
        guard free > Self.reserve, free - Self.reserve > extraBytes else {
            throw RequestArchive.failure("Usage paused to keep 5 GB free. Free up disk space and reopen Token Bar to resume from the last checkpoint.")
        }
        guard try footprint() < memoryLimit else {
            throw RequestArchive.failure("Usage paused at the memory limit. Reopen Token Bar to resume from the last checkpoint.")
        }
    }

    func checkCopy(of url: URL, copies: UInt64 = 1) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let size = attributes[.size] as? NSNumber else { throw RequestArchive.failure("Could not measure saved usage") }
        try check(extraBytes: size.uint64Value * copies)
    }
}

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
        try scanBudget?.check()
        lastRetention = now
        LedgerRetention.removeSurplusRollbacks(beside: stateURL)
        let cutoff = LedgerRetention.cutoff(now: now)
        let pages = ledgerStore.packablePages(before: cutoff)
        let rows = try requestArchive?.packable(before: cutoff) ?? (older: 0, loose: 0)
        let packsLedger = LedgerRetention.isDue(older: pages.count * PackedRows.size, loose: 0, minimum: minimumRows)
        let packsArchive = LedgerRetention.isDue(older: rows.older, loose: rows.loose, minimum: minimumRows)
        guard packsLedger || packsArchive else { return }
        if packsLedger { try scanBudget?.checkCopy(of: LedgerStore.url(for: stateURL), copies: 2) }
        if packsArchive { try scanBudget?.checkCopy(of: requestArchiveURL) }
        try ledgerStore.pack(pages: packsLedger ? pages : [])
        if packsLedger { try ledgerStore.reclaimSpace() }
        guard packsArchive, let requestArchive else { return }
        do {
            try scanBudget?.checkCopy(of: requestArchiveURL)
            try requestArchive.pack(before: cutoff, budget: scanBudget)
        }
        catch {
            // The original file is still in place; only a failed reopen stops admission.
            if (try? requestArchive.count) == nil { loadError = "Request details could not be reopened; they have been preserved" }
            throw error
        }
    }
}
