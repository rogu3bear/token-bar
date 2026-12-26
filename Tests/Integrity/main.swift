import SQLite3
import Foundation
import SwiftUI
import CryptoKit

func check(_ condition: @autoclosure () -> Bool, _ message: String) { precondition(condition(), message) }

check(EventIdentity.hash("a") == "ca978112ca1bbdcafac231b39a23dc4da786eff8147c4e72b9807785afee48bb",
      "Event identity is lowercase SHA-256 hex")
check(EventIdentity.hash("a").count == EventIdentity.hexLength,
      "Malformed-identity checks use the same hex length")
check(EventIdentity.hash("a") == EventIdentity.hash(Data("a".utf8)),
      "Text and data hash the same bytes")
check(EventIdentity.hash("a") != EventIdentity.hash("b"),
      "Distinct events stay distinct")
check(EventIdentity.hash(Data()) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
      "Empty input retains the known SHA-256 digest")
for data in [Data("codex|session-π|initial".utf8), Data(0...255), Data(repeating: 0, count: 4096)] {
    let savedID = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    check(EventIdentity.hash(data) == savedID, "Existing checkpoints and usage identities remain byte-for-byte compatible")
}
print("PASS: event identity is one lowercase SHA-256 hex face")

let good = String(repeating: "a", count: 64)
func entry(input: Int = 100, cached: Int = 10, output: Int = 20, reasoning: Int = 5,
           cacheWrite: Int? = nil, date: Date = Date(), project: String? = "/Users/x/dev/alpha",
           harness: String? = "Codex Desktop", provider: String? = "openai",
           fingerprint: String = good) -> Entry {
    var tokens = Tokens()
    tokens.input = input; tokens.cached = cached; tokens.output = output
    tokens.reasoning = reasoning; tokens.cacheWrite = cacheWrite
    var row = Entry(date: date, session: "s", model: "gpt-5", tokens: tokens, account: nil)
    row.projectPath = project; row.harness = harness; row.provider = provider
    row.recordID = fingerprint
    return row
}

// A well-formed record is admissible ---------------------------------------
check(Integrity.violations(entry(), fingerprint: good).isEmpty, "a well-formed record must be admissible")
print("PASS: a well-formed record passes every invariant")

do {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("TokenBar-private-cache-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("cache.json")
    try PrivateCache.write(Data("secret".utf8), to: url)
    let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as! NSNumber
    check(permissions.intValue == 0o600, "Published private cache must be 0600, not chmod after a world-readable write")
    let body = try String(contentsOf: url, encoding: .utf8)
    check(body == "secret", "Published bytes must match")
    let leftovers = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix(".pending-") }
    check(leftovers.isEmpty, "A successful publish must not leave the pending file")
}
print("PASS: private cache publish is 0600 without a leftover pending file")

// Each invariant refuses its own violation ---------------------------------
func refuses(_ row: Entry, _ expected: IntegrityViolation, _ fingerprint: String = good) -> Bool {
    Integrity.violations(row, fingerprint: fingerprint).contains(expected)
}
check(refuses(entry(fingerprint: good), .unboundIdentity, String(repeating: "c", count: 64)),
      "a record whose stored identity differs from its admitted identity must be refused")
print("PASS: a record cannot be admitted under an identity it does not carry")
check(refuses(entry(input: -1), .negativeCounter), "a negative input must be refused")
check(refuses(entry(output: -5), .negativeCounter), "a negative output must be refused")
check(refuses(entry(cacheWrite: -2), .negativeCounter), "a negative cache write must be refused")
check(refuses(entry(input: 10, cached: 99), .cachedExceedsInput), "cached above input must be refused")
check(refuses(entry(output: 5, reasoning: 99), .reasoningExceedsOutput), "reasoning above output must be refused")
check(refuses(entry(input: 0, cached: 0, output: 0, reasoning: 0), .emptyUsage), "a record claiming nothing must be refused")
check(refuses(entry(fingerprint: "short"), .malformedIdentity, "short"), "a malformed identity must be refused")
check(refuses(entry(fingerprint: String(repeating: "z", count: 64)), .malformedIdentity, String(repeating: "z", count: 64)), "a non-hex identity must be refused")
check(refuses(entry(date: Date(timeIntervalSince1970: 0)), .implausibleDate), "a pre-2020 date must be refused")
check(refuses(entry(date: Date().addingTimeInterval(864_000)), .implausibleDate), "a far-future date must be refused")
check(refuses(entry(project: "relative/path"), .malformedProject), "a relative project path must be refused")
check(refuses(entry(harness: ""), .malformedLabel), "an empty tool name must be refused")
check(refuses(entry(provider: String(repeating: "p", count: 500)), .malformedLabel), "an absurd provider name must be refused")
print("PASS: every integrity invariant refuses its own violation")

// Ordinary clock skew is tolerated, because it is not falsification.
check(Integrity.violations(entry(date: Date().addingTimeInterval(600)), fingerprint: good).isEmpty,
      "ten minutes of clock skew must not be treated as falsification")
print("PASS: ordinary clock skew is tolerated rather than refused")

// Repair preserves real usage instead of discarding it ---------------------
// A tool can report more cached input than input. The record's own total is
// unaffected, so discarding it would make the total wrong to keep a detail
// tidy. The subordinate field is reduced instead, and never increased.
var inconsistent = entry(input: 100, cached: 900, output: 20, reasoning: 5)
let beforeTotal = inconsistent.tokens.total
var violations = Integrity.violations(inconsistent, fingerprint: good)
check(violations.contains(.cachedExceedsInput), "the defect must be detected")
check(violations.allSatisfy(\.isRepairable), "this defect must be repairable, not fatal")
Integrity.repair(&inconsistent, violations: violations)
check(inconsistent.tokens.cached == 100, "cached must be reduced to input, got \(inconsistent.tokens.cached)")
check(inconsistent.tokens.total == beforeTotal, "repair must not change the record's total")
check(Integrity.violations(inconsistent, fingerprint: good).isEmpty, "a repaired record must be consistent")
print("PASS: an inconsistent breakdown is repaired downward without changing the total")

var overReasoned = entry(output: 20, reasoning: 900)
let reasonViolations = Integrity.violations(overReasoned, fingerprint: good)
Integrity.repair(&overReasoned, violations: reasonViolations)
check(overReasoned.tokens.reasoning == 20, "reasoning must be reduced to output")
print("PASS: reasoning above output is reduced to output rather than discarded")

check(!IntegrityViolation.negativeCounter.isRepairable, "a negative counter is not repairable")
check(!IntegrityViolation.duplicateIdentity.isRepairable, "a duplicate is never repairable")
check(!IntegrityViolation.implausibleDate.isRepairable, "a false timestamp is not repairable")
print("PASS: defects that make a whole record untrustworthy are never repaired")

// The gate holds for every reader ------------------------------------------
// persistAdmitted is the one path all four readers use, so a hostile record
// cannot reach a total through any of them.
let temp = FileManager.default.temporaryDirectory.appendingPathComponent("TokenBar-integrity-" + UUID().uuidString)
try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: temp) }
let scanner = UsageScanner(home: temp, stateURL: temp.appendingPathComponent("ledger.json"))

scanner.persistAdmitted(entry(), fingerprint: good, date: Date())
check(scanner.ledger.entries.count == 1, "a valid record must be admitted")
let before = scanner.ledger.entries.count

// The same identity twice is counted once, whatever the counters claim.
scanner.persistAdmitted(entry(input: 9999), fingerprint: good, date: Date())
check(scanner.ledger.entries.count == before, "a repeated identity must never be admitted twice")
check(scanner.ledger.integrity?.quarantined["duplicateIdentity"] == 1, "the duplicate must be counted, not ignored")
print("PASS: the same identity cannot be admitted twice through the shared gate")

// A hostile record cannot reach the totals.
let hostileFingerprint = String(repeating: "b", count: 64)
scanner.persistAdmitted(entry(input: -50, cached: 900, output: -1, fingerprint: hostileFingerprint),
                        fingerprint: hostileFingerprint, date: Date())
check(scanner.ledger.entries.count == before, "a record failing invariants must not reach the totals")
check(scanner.ledger.eventIDs?.contains(hostileFingerprint) != true, "a refused record must not claim an identity")
print("PASS: a record failing an invariant never reaches a total")

// Refusal is counted and named, never a silent deletion.
let report = scanner.ledger.integrity
check(report != nil && report!.total >= 2, "held records must be counted")
check(!report!.isClean, "a ledger with held records must not report itself clean")
check(report!.explanations.allSatisfy { $0.contains("not counted") || $0.contains("corrected detail") },
      "each reason must be stated in a sentence a person can read")
check(report!.explanations.allSatisfy { $0.count > 40 }, "a reason must explain, not just label")
print("PASS: held records are counted and explained rather than silently dropped")

// Totals exclude held records, and the interface can say so.
let admittedTotal = scanner.ledger.entries.reduce(0) { $0 + $1.tokens.total }
check(admittedTotal == 120, "totals must contain only admitted records, got \(admittedTotal)")
print("PASS: displayed totals contain only records that passed every invariant")

// A repairable record is counted, and the repair is disclosed.
let repairFingerprint = String(repeating: "d", count: 64)
scanner.persistAdmitted(entry(input: 100, cached: 900, output: 20, fingerprint: repairFingerprint),
                        fingerprint: repairFingerprint, date: Date())
check(scanner.ledger.entries.count == before + 1, "a repairable record must still be counted")
check(scanner.ledger.entries.last?.tokens.cached == 100, "the stored record must carry the repaired value")
check(scanner.ledger.integrity?.repaired["cachedExceedsInput"] == 1, "the repair must be disclosed, not hidden")
check(scanner.ledger.integrity?.isClean == false, "a ledger with repairs must not report itself clean")
print("PASS: a repaired record is counted and the repair is disclosed rather than hidden")

// Provenance ---------------------------------------------------------------
check(Provenance.estimated.isApproximate && Provenance.aggregated.isApproximate,
      "derived figures must be marked approximate")
check(!Provenance.measured.isApproximate && !Provenance.providerReported.isApproximate,
      "a reported figure must not be labelled approximate")
check(Provenance.estimated.badge == "approx." && Provenance.measured.badge == nil,
      "only approximate figures carry the badge")
for provenance in Provenance.allCases {
    check(!provenance.explanation.isEmpty && provenance.explanation.count > 40,
          "\(provenance.rawValue) must carry a real explanation")
    check(!provenance.title.isEmpty, "\(provenance.rawValue) must carry a title")
}
print("PASS: approximate figures are badged and every derivation has a plain explanation")

check(Provenance.deduplicated.deservesNotice && Provenance.converted.deservesNotice,
      "surprising derivations must raise a notice")
check(!Provenance.measured.deservesNotice, "an ordinary sum must not interrupt anyone")
print("PASS: only surprising derivations raise a notice")

// Dismissal ----------------------------------------------------------------
let suite = "local.codex-token-bar.integrity." + UUID().uuidString
let defaults = UserDefaults(suiteName: suite)!
defer { defaults.removePersistentDomain(forName: suite) }
let notices = ProvenanceNotices(defaults: defaults)
check(notices.shouldShow(.deduplicated), "a fresh install must explain a surprising number")
notices.silence(.deduplicated)
check(!notices.shouldShow(.deduplicated), "don't show again must take effect immediately")
check(notices.shouldShow(.converted), "silencing one explanation must not silence another")
print("PASS: don't show again silences one explanation without silencing the rest")

let reopened = ProvenanceNotices(defaults: defaults)
check(!reopened.shouldShow(.deduplicated), "don't show again must survive a restart")
check(reopened.shouldShow(.estimated), "an unrelated explanation must survive a restart too")
reopened.restoreAll()
check(reopened.shouldShow(.deduplicated), "a person must be able to get the explanations back")
print("PASS: dismissal persists across restart and can be undone")

print("PASS: integrity and provenance suite complete")

// Compact disclosure changes no admission or report state.
let states: [(String, IntegrityReport, String?)] = [
    ("clean", IntegrityReport(), nil),
    ("repaired", IntegrityReport(repaired: [IntegrityViolation.cachedExceedsInput.rawValue: 2]), "Data integrity · 2 records repaired"),
    ("excluded", IntegrityReport(quarantined: [IntegrityViolation.negativeCounter.rawValue: 1]), "Data integrity · 1 record excluded"),
    ("mixed", IntegrityReport(quarantined: [IntegrityViolation.negativeCounter.rawValue: 3], repaired: [IntegrityViolation.reasoningExceedsOutput.rawValue: 4]), "Data integrity · 3 records excluded · 4 records repaired")
]
for (name, report, expected) in states {
    let original = report
    check(IntegrityPresentation(report: report).status == expected, "Compact state must disclose exact counts: " + name)
    check(report.explanations.count == (report.total > 0 ? 1 : 0) + (report.repairedTotal > 0 ? 1 : 0), "All violation explanations remain available")
    check(report == original, "Presentation cannot change ledger integrity")
}
check(IntegrityPresentation.semantics.contains("excluded from displayed totals"), "Exclusion semantics must remain explicit")
check(IntegrityPresentation.semantics.contains("total is unchanged"), "Repair must disclose preservation of totals")
check(IntegrityPresentation.retention.contains("Nothing was deleted"), "Retention must be explicit")
print("PASS: clean, repaired-only, excluded-only and mixed compact integrity states preserve exact evidence")

MainActor.assumeIsolated {
    _ = NSApplication.shared
    let renderSuite = "local.tokenbar.integrity-render." + UUID().uuidString
    let renderDefaults = UserDefaults(suiteName: renderSuite)!
    defer { renderDefaults.removePersistentDomain(forName: renderSuite) }
    let appearance = AppearancePreferences(defaults: renderDefaults)
    appearance.websitePreset()
    for (name, report, _) in states {
        let host = NSHostingView(rootView: AppearanceHost(preferences: appearance) {
            IntegrityBanner(report: report).frame(width: 850, alignment: .leading)
        })
        let size = host.fittingSize
        check(size.height < 60, "Integrity status cannot dominate a page: " + name)
        if report.isClean { check(size.height == 0, "Clean ledger has no warning") }
        else { check(size.height > 0, "Affected totals must retain visible status") }
    }
    let host = NSHostingView(rootView: AppearanceHost(preferences: appearance) {
        VStack(alignment: .leading, spacing: 24) {
            ForEach(states.indices, id: \.self) { index in
                IntegrityBanner(report: states[index].1)
            }
            Divider()
            IntegrityDetails(report: states[3].1)
        }.padding(24).frame(width: 850).background(Color(nsColor: .windowBackgroundColor))
    })
    host.frame = NSRect(origin: .zero, size: host.fittingSize)
    let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false; window.contentView = host
    host.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
    AppearanceRendering.capture(host, to: bitmap)
    try! bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "build/tests/integrity-disclosure.png"))
    window.close()
}
print("PASS: all integrity states render compactly; mixed details retain every explanation and count")

check(UsageTimeline.dailyOnlyCaption("1.1K", additionalTokens: true)
      == "1.1K additional tokens have daily totals only; minute timing is unavailable.",
      "History names extra tokens whose minute timing is unavailable")
check(UsageTimeline.dailyOnlyCaption("$1.23", additionalTokens: false)
      == "$1.23 has daily totals only; minute timing is unavailable.",
      "Cost names extra dollars whose minute timing is unavailable")
print("PASS: History and Cost share one daily-only unavailable-timing caption")

// A pre-existing archive keeps its full indexes until an ordinary packing pass.
do {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".sqlite")
    defer { try? FileManager.default.removeItem(at: url) }
    func partialIndexes() -> Int {
        var db: OpaquePointer?, query: OpaquePointer?
        check(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, "Inspect synthetic archive")
        defer { sqlite3_finalize(query); sqlite3_close(db) }
        let sql = "SELECT COUNT(*) FROM pragma_index_list('requests') WHERE partial=1 AND name IN ('request_pending','request_dates')"
        check(sqlite3_prepare_v2(db, sql, -1, &query, nil) == SQLITE_OK && sqlite3_step(query) == SQLITE_ROW, "Read archive indexes")
        return Int(sqlite3_column_int(query, 0))
    }
    let stamp = Date(timeIntervalSince1970: 1_700_000_000)
    let ids = (0..<1003).map { EventIdentity.hash("pending-\($0)") }.sorted()
    do {
        let archive = try RequestArchive(url: url)
        check(partialIndexes() == 2, "Fresh archive indexes separate pending and admitted rows")
        try archive.begin()
        for id in ids.reversed() { try archive.record(entry(date: stamp, fingerprint: id)) }
        try archive.commit()
    }
    var db: OpaquePointer?
    let legacy = """
        DROP INDEX request_pending;
        DROP INDEX request_dates;
        CREATE INDEX request_pending ON requests(admitted,id);
        CREATE INDEX request_dates ON requests(admitted,date);
        """
    check(sqlite3_open(url.path, &db) == SQLITE_OK && sqlite3_exec(db, legacy, nil, nil, nil) == SQLITE_OK, "Set up legacy indexes")
    sqlite3_close(db)
    do {
        let archive = try RequestArchive(url: url)
        check(partialIndexes() == 0, "Opening an existing archive leaves its full indexes in place")
        try archive.acknowledge { $0 == ids[1] }
        try archive.pack(before: stamp.addingTimeInterval(1))
        check(partialIndexes() == 2 && archive.hasPacks, "Packing builds separate indexes for loose rows")
        var visited = 0
        do {
            try archive.acknowledge { _ in
                visited += 1
                if visited == 1001 { throw RequestArchive.failure("Synthetic second-page failure") }
                return true
            }
            preconditionFailure("Expected a second-page failure")
        } catch {}
        check(visited == 1001 && (try! archive.count) == 1, "No partial visibility after a later page fails")
    }
    let reopened = try RequestArchive(url: url)
    try reopened.acknowledge { $0 != ids[0] }
    var visible: [String] = []
    try reopened.forEach { visible.append($0.recordID!) }
    check(visible == Array(ids.dropFirst()) && (try! reopened.count) == visible.count,
          "Retry merges equal-date packed and loose rows in ID order while unverified details remain hidden")
}
print("PASS: archive indexes retain legacy compatibility, pending retry and ordered visibility across packing")

// Retention: older rows are packed without loss, and nothing the app shows moves.
do {
    let files = FileManager.default
    let home = files.temporaryDirectory.appendingPathComponent("token-bar-retention-" + UUID().uuidString)
    try files.createDirectory(at: home, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: home) }
    let state = home.appendingPathComponent("ledger.json")
    // Whole seconds and shared timestamps exercise the (date, id) tie order.
    let now = Calendar.current.startOfDay(for: Date()).addingTimeInterval(15 * 3600)
    let accounts = [nil, Account(id: "synthetic-a", label: "Synthetic A"), Account(id: "synthetic-b", label: "Synthetic B")]
    func sample(_ index: Int, daysAgo: Double) -> Entry {
        let input = 1_000 + index * 37 % 90_000
        var value = Entry(date: now.addingTimeInterval(-daysAgo * 86400 + Double(index % 7 / 3)), session: "task-\(index % 11)",
            model: ["gpt-6-astra", "gpt-5.6-sol", "claude-sonnet-5-5"][index % 3],
            tokens: Tokens(["input_tokens": input, "cached_input_tokens": input / 2, "output_tokens": 100 + index % 900, "reasoning_output_tokens": index % 90, "cache_write_input_tokens": index % 50]),
            account: accounts[index % 3])
        value.recordID = EventIdentity.hash("retention-\(index)"); value.turnID = "turn-\(index / 3)"
        value.provider = index % 3 == 2 ? "anthropic" : "openai"; value.harness = ["Codex CLI", "Claude Code", "Grok"][index % 3]
        value.projectPath = "/synthetic/project-\(index % 5)"; value.effort = ["low", "high"][index % 2]
        value.requestInputTokens = input; value.contextBand = "short"; value.contextWindow = 272_000
        value.tokenFields = UsageMetadata.fields; value.pricingDay = UsageMetadata.day(value.date); value.firstObserved = value.date
        value.costMetadataVersion = 2
        return value
    }
    func admit(_ scanner: UsageScanner, _ entry: Entry) {
        check(scanner.identityKnown(entry.recordID!) == false, "Retention fixture identity is new")
        scanner.persistAdmitted(entry, fingerprint: entry.recordID!, date: entry.date)
    }
    /// Everything the reports, charts, comparisons and exports read, as text.
    func shown(_ scanner: UsageScanner) throws -> [String] {
        let archive = try RequestArchive(url: scanner.requestArchiveURL, readOnly: true)
        let entries = scanner.ledger.entries
        var queries = [0, 1, 2, 3, 6].map { UsageQuery(period: $0) }
        for (from, to) in [(80.0, 80.0), (61, 61), (90, 30), (36, 34)] {
            queries.append(UsageQuery(period: 4, start: now.addingTimeInterval(-from * 86400), end: now.addingTimeInterval(-to * 86400)))
        }
        queries.append(UsageQuery(period: 1, model: "gpt-5.6-sol", account: "synthetic-b"))
        var result: [String] = []
        for query in queries {
            let selected = entries.filter { query.includes($0, catalog: [:], now: now) }
            for source in [selected, try TimelineDetail.expand(selected, archive: archive)] {
                let report = UsageReport.build(entries: source, query: query, catalog: [:], now: now, prefiltered: true)
                result.append(report.csv())
                result.append(String(describing: [report.totals, report.eventCount, report.days, report.timeline, report.toolTimelines, report.models,
                                                  report.accounts, report.tasks, report.projects, report.harnesses] as [Any]))
                result.append(CostReport.build(source: source, query: query, catalog: [:], effort: "All levels", service: .standard, basis: .historical, now: now,
                                               context: CostContextIndex(entries), prefiltered: true).csv(service: .standard))
            }
            let csv = home.appendingPathComponent("export.csv")
            result.append(String(try RequestExport.write(archive: archive, destination: csv, query: query, catalog: [:], effort: "All levels", now: now)))
            result.append(try String(contentsOf: csv, encoding: .utf8))
        }
        for group in Set(entries.map(CostRecovery.groupKey)).sorted() {
            var ids: [String] = []
            try archive.forEach(group: group) { ids.append($0.recordID ?? "") }
            result.append(group + ids.joined(separator: ","))
        }
        result.append(String(try archive.count))
        return result
    }
    func bytes(_ url: URL) -> Int { (try? files.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0 }

    var scanner: UsageScanner! = UsageScanner(home: home, stateURL: state)
    scanner.readAccount = false
    scanner.ledger.started = now.addingTimeInterval(-60 * 86400) // Older rows are day totals, newer rows are requests.
    let total = 6_000
    for index in 0..<total { admit(scanner, sample(index, daysAgo: 90 - Double(index) * 90 / Double(total))) }
    try scanner.saveIfNeeded(force: true)
    let entries = scanner.ledger.entries, before = try shown(scanner)
    let digest = try scanner.requestArchive!.contentDigest()
    let original = try Data(contentsOf: scanner.requestArchiveURL)
    check(before[3].count > 0 && entries.contains { $0.bucket == "day" } && entries.contains { $0.bucket == nil }, "Fixture covers day totals and single requests")

    try scanner.maintainRetention(now: now, minimumRows: 1)
    check(try! Data(contentsOf: scanner.requestArchiveURL) == original && !scanner.requestArchive!.hasPacks, "Retention changes nothing until it is turned on")
    let report = LedgerRetention.report(stateURL: state, now: now)
    check(report.contains("request_rows_to_pack=") && (try! Data(contentsOf: scanner.requestArchiveURL)) == original, "The report counts rows without changing them")

    scanner.appliesRetention = true
    try scanner.maintainRetention(now: now)
    check(!scanner.requestArchive!.hasPacks, "A small store is not rewritten")
    scanner.lastRetention = nil
    try scanner.maintainRetention(now: now, minimumRows: 1)
    check(scanner.requestArchive!.hasPacks && scanner.ledgerStore!.packablePages(before: LedgerRetention.cutoff(now: now)).isEmpty, "Older rows are packed")
    check(try! scanner.requestArchive!.contentDigest() == digest && (try! shown(scanner)) == before, "Every total, history view, chart and export is identical after packing")
    let packable = try scanner.requestArchive!.packable(before: LedgerRetention.cutoff(now: now))
    check(packable.older == 0 && packable.loose < total / 2, "Only rows inside the window stay unpacked")
    let packedBytes = bytes(scanner.requestArchiveURL)
    check(packedBytes < original.count * 6 / 10, "Packing shrinks the archive")
    print("retention fixture: \(original.count) -> \(packedBytes) bytes for \(total) requests, \(packable.loose) unpacked")

    scanner = nil; scanner = UsageScanner(home: home, stateURL: state)
    scanner.readAccount = false; scanner.appliesRetention = true
    check(scanner.loadError == nil && scanner.ledger.entries == entries && (try! shown(scanner)) == before, "A restart reads packed history unchanged")
    check(scanner.identityKnown(sample(0, daysAgo: 90).recordID!) == true, "Packed requests keep their identities")
    let baseline = try scanner.requestArchive!.entry(id: sample(5, daysAgo: 0).recordID!)
    check(baseline?.tokens == sample(5, daysAgo: 0).tokens, "A packed request is still found by identity")
    var forged = sample(5, daysAgo: 0); forged.tokens.output += 1
    try scanner.requestArchive!.record(forged)
    check(try! scanner.requestArchive!.contentDigest() == digest, "A packed request stays immutable")

    // A failed commit must not lose or duplicate a page it had restored.
    let edited = scanner.ledger.entries.firstIndex { $0.bucket == nil }!
    scanner.ledger.entries[edited].effort = "medium"; scanner.markDirty()
    scanner.checkpointWillRun = { if $0 == .commit { throw RequestArchive.failure("Synthetic commit failure") } }
    do { try scanner.saveIfNeeded(force: true); preconditionFailure("Expected a failed commit") } catch {}
    check(try! LedgerStore.read(LedgerStore.url(for: state)).entries == entries, "A failed edit leaves packed history unchanged")
    scanner.checkpointWillRun = nil
    try scanner.saveIfNeeded(force: true)
    check(try! LedgerStore.read(LedgerStore.url(for: state)).entries == scanner.ledger.entries, "An edited packed entry is saved with its page")
    scanner.ledger.entries[edited].effort = entries[edited].effort; scanner.markDirty()
    try scanner.saveIfNeeded(force: true)

    // Delayed records land between packed dates; later passes add overlapping packs.
    for index in total..<total + 40 { admit(scanner, sample(index, daysAgo: 45 + Double(index % 9))) }
    try scanner.saveIfNeeded(force: true)
    let delayed = try shown(scanner), delayedDigest = try scanner.requestArchive!.contentDigest()
    let working = RequestArchive.packingURL(for: scanner.requestArchiveURL)
    try files.createDirectory(at: working, withIntermediateDirectories: false)
    let sentinel = working.appendingPathComponent("unrelated")
    try Data([42]).write(to: sentinel)
    do {
        try scanner.requestArchive!.pack(before: LedgerRetention.cutoff(now: now))
        preconditionFailure("Packing must refuse a directory at the working path")
    } catch {}
    check((try! Data(contentsOf: sentinel)) == Data([42]) && (try! scanner.requestArchive!.contentDigest()) == delayedDigest,
          "A working directory collision preserves its contents and the archive")
    try files.removeItem(at: working)
    try Data("incomplete".utf8).write(to: working)
    // A pass waits for a quarter of the unpacked rows, so run this one directly.
    try scanner.requestArchive!.pack(before: LedgerRetention.cutoff(now: now))
    check(try! scanner.requestArchive!.packable(before: LedgerRetention.cutoff(now: now)).older == 0, "A later pass packs delayed records")
    check(try! shown(scanner) == delayed && (try! scanner.requestArchive!.contentDigest()) == delayedDigest, "Overlapping packs keep the exact order and content")
    check(!files.fileExists(atPath: RequestArchive.packingURL(for: scanner.requestArchiveURL).path), "No working copy remains")

    // Recovery can still enrich a packed request, and only that request.
    let target = sample(7, daysAgo: 0).recordID!
    var fresh = try scanner.requestArchive!.entry(id: target)!
    let group = CostRecovery.groupKey(fresh)
    let source = try RequestArchive(url: home.appendingPathComponent("fresh.sqlite"))
    try scanner.requestArchive!.forEach(group: group) { entry in
        var entry = entry
        if entry.recordID == target { entry.observedSpeed = "fast"; fresh = entry }
        try source.record(entry, admitted: true)
    }
    let count = try scanner.requestArchive!.count
    let excluded = try scanner.requestArchive!.importAccepted(from: source, groups: [group], accounts: fresh.account.map { [group: $0] } ?? [:])
    let enriched = try scanner.requestArchive!.entry(id: target), enrichedCount = try scanner.requestArchive!.count
    check(excluded == 0 && enriched == fresh && enrichedCount == count, "Cost recovery enriches a packed request in place")

    // Months of use: unpacked rows stay within the window as time passes.
    // Dates run up to today because admission refuses records from the future.
    let monthsURL = home.appendingPathComponent("months.json")
    scanner = UsageScanner(home: home, stateURL: monthsURL)
    scanner.appliesRetention = true
    scanner.ledger.started = now.addingTimeInterval(-200 * 86400)
    var clock = now.addingTimeInterval(-150 * 86400), next = 0, loose: [Int] = []
    let monthly = 12_000
    for _ in 0..<5 {
        clock = clock.addingTimeInterval(30 * 86400)
        try scanner.requestArchive!.begin()
        for index in next..<next + monthly {
            var value = sample(index, daysAgo: 0); value.date = clock.addingTimeInterval(-Double(index - next) * 216)
            admit(scanner, value)
        }
        try scanner.requestArchive!.commit()
        next += monthly
        try scanner.saveIfNeeded(force: true)
        try scanner.maintainRetention(now: clock)
        loose.append(try scanner.requestArchive!.packable(before: LedgerRetention.cutoff(now: clock)).loose)
    }
    let retained = try scanner.requestArchive!.count
    print("retention months: unpacked \(loose), retained \(retained) of \(next)")
    // About 14,000 rows per window. Both month 3 and month 5 cross the real 20,000-row threshold.
    check(loose[2] < loose[1] && loose[4] < loose[3] && loose.max()! <= 27_000 && retained == next, "Months of use keep one window of unpacked rows and every request")
    let final = scanner.ledger.entries
    func pages(_ url: URL) -> (total: Int, free: Int) {
        var handle: OpaquePointer?, query: OpaquePointer?, result: [Int] = []
        check(sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, "Open the synthetic ledger to count its pages")
        for name in ["page_count", "freelist_count"] {
            check(sqlite3_prepare_v2(handle, "PRAGMA " + name, -1, &query, nil) == SQLITE_OK && sqlite3_step(query) == SQLITE_ROW, "Count synthetic ledger pages")
            result.append(Int(sqlite3_column_int64(query, 0))); sqlite3_finalize(query)
        }
        sqlite3_close(handle)
        return (result[0], result[1])
    }
    // One pass over mostly old history frees more than it keeps; that space returns to the disk.
    let reclaimURL = home.appendingPathComponent("reclaim.json")
    var reclaimed: UsageScanner! = UsageScanner(home: home, stateURL: reclaimURL)
    reclaimed.appliesRetention = true
    reclaimed.ledger.started = now.addingTimeInterval(-200 * 86400)
    for index in 0..<4_096 {
        var value = sample(index, daysAgo: 0); value.date = now.addingTimeInterval(-100 * 86400 - Double(index))
        admit(reclaimed, value)
    }
    try reclaimed.saveIfNeeded(force: true)
    let reclaimEntries = reclaimed.ledger.entries, reclaimFile = LedgerStore.url(for: reclaimURL)
    try reclaimed.maintainRetention(now: now, minimumRows: 1)
    let freed = pages(reclaimFile)
    try reclaimed.ledgerStore!.reclaimSpace(minimumPages: 1)
    let kept = pages(reclaimFile)
    check(freed.free * 2 > freed.total && kept.free == 0 && kept.total <= freed.total - freed.free, "Freed ledger pages return to the disk")
    reclaimed = nil; reclaimed = UsageScanner(home: home, stateURL: reclaimURL)
    check(reclaimed.loadError == nil && reclaimed.ledger.entries == reclaimEntries, "A reclaimed ledger reloads exactly")
    reclaimed = nil
    scanner = nil; scanner = UsageScanner(home: home, stateURL: monthsURL)
    check(scanner.loadError == nil && scanner.ledger.entries == final && final.count == next, "Packed months reload exactly")

    // Damage is refused, never shown as shorter history.
    scanner = nil
    var handle: OpaquePointer?
    check(sqlite3_open(LedgerStore.url(for: state).path, &handle) == SQLITE_OK &&
          sqlite3_exec(handle, "DELETE FROM ledger_pages WHERE page=1", nil, nil, nil) == SQLITE_OK, "Damage one synthetic page")
    sqlite3_close(handle)
    check(UsageScanner(home: home, stateURL: state).loadError != nil, "A missing page blocks the ledger")
}
do {
    let files = FileManager.default
    let home = files.temporaryDirectory.appendingPathComponent("token-bar-rollbacks-" + UUID().uuidString)
    try files.createDirectory(at: home, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: home) }
    func write(_ name: String, age: Double) throws {
        let url = home.appendingPathComponent(name)
        try Data("synthetic".utf8).write(to: url)
        try files.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: url.path)
    }
    let copies = (0..<5).map { "ledger-before-cost-" + UUID().uuidString + ($0 % 2 == 0 ? ".json" : ".sqlite") }
    for (index, name) in copies.enumerated() { try write(name, age: Double(index) * 100) }
    let others = ["ledger-before-cost-notes.json", "ledger-before-cost-" + UUID().uuidString + ".txt", "ledger.before-sqlite.json", "ledger.sqlite"]
    for name in others { try write(name, age: 9_000) }
    let state = home.appendingPathComponent("ledger.json")
    let text = LedgerRetention.report(stateURL: state)
    check(text.components(separatedBy: "\nremove ").count == 4 && (try! files.contentsOfDirectory(atPath: home.path)).count == 9, "The report names surplus copies and removes none")
    LedgerRetention.removeSurplusRollbacks(beside: state)
    check(Set(try! files.contentsOfDirectory(atPath: home.path)) == Set(copies.prefix(2) + others), "Only the oldest rollback copies are removed")
}
print("PASS: retention packs older rows without changing totals, history, charts or exports, and caps rollback copies")
