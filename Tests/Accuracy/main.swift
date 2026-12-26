import Foundation
import Darwin
import SQLite3

func check(_ condition: @autoclosure () -> Bool, _ message: String) { precondition(condition(), message) }
func date(_ day: String) -> Date { ProviderUsage.dayDate(day)! }
func entry(_ day: String, id: String = "one", effort: String? = "high", tokens: Int = 100) -> Entry {
    var value = Entry(date: date(day).addingTimeInterval(123.456), session: "fixture", model: "gpt-5.6-sol",
                      tokens: Tokens(["input_tokens": tokens, "cached_input_tokens": 0, "cache_write_input_tokens": 0, "output_tokens": 10, "reasoning_output_tokens": 5]), account: nil)
    value.recordID = id; value.turnID = "turn"; value.provider = "openai"; value.effort = effort
    value.tokenFields = UsageMetadata.fields; value.pricingDay = day; value.firstObserved = value.date
    value.requestInputTokens = tokens; value.contextBand = "short"; value.costMetadataVersion = 2
    return value
}
func checkpointAdmit(_ scanner: UsageScanner, _ name: String) -> String {
    let id = UsageScanner.foreignIdentity(harness: "checkpoint-test", messageID: name)
    var value = entry("2026-09-07", id: id)
    value.session = "checkpoint"
    scanner.persistAdmitted(value, fingerprint: id, date: value.date)
    return id
}

if CommandLine.arguments.count == 4 && CommandLine.arguments[1] == "--crash-usage-commit" {
    let state = URL(fileURLWithPath: CommandLine.arguments[2])
    let scanner = UsageScanner(home: state.deletingLastPathComponent(), stateURL: state)
    guard scanner.loadError == nil else { _exit(7) }
    _ = checkpointAdmit(scanner, "crash")
    scanner.ledger.cursors["crash"] = Cursor(offset: 23)
    let stop: CheckpointPhase = CommandLine.arguments[3] == "before" ? .commit : .acknowledge
    scanner.checkpointWillRun = {
        if $0 == stop { kill(getpid(), SIGKILL) }
    }
    try scanner.saveIfNeeded(force: true)
    _exit(8)
}

if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--crash-scan" {
    let state = URL(fileURLWithPath: CommandLine.arguments[2])
    let scanner = UsageScanner(home: state.deletingLastPathComponent(), stateURL: state)
    scanner.readAccount = false
    scanner.scanBatchLimit = 4
    scanner.ledger.started = Date(timeIntervalSince1970: 2_000_000_000)
    scanner.checkpointWillRun = { if $0 == .acknowledge { kill(getpid(), SIGKILL) } }
    _ = scanner.scan(historical: true)
    _exit(9)
}

let root = FileManager.default.temporaryDirectory.appendingPathComponent("TokenBar-accuracy-tests-" + UUID().uuidString)
try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: root) }
let archiveURL = root.appendingPathComponent("requests.sqlite")
var archive: RequestArchive? = try RequestArchive(url: archiveURL)
let first = entry("2026-09-07")
try archive!.begin(); try archive!.record(first); try archive!.commit()
var count = try archive!.count
check(count == 0, "Before ledger admission, durable details must remain invisible")
archive = nil; archive = try RequestArchive(url: archiveURL)
try archive!.acknowledge { $0 == first.recordID }
count = try archive!.count; check(count == 1, "Restart acknowledges the already durable ledger ID")
var changed = first; changed.tokens.input = 999
try archive!.record(changed, admitted: true)
var retained: [Entry] = []; try archive!.forEach { retained.append($0) }
check(retained.count == 1 && retained[0].tokens.input == 100, "An admitted ID is immutable and never doubled")
check(retained[0].date == first.date && retained[0].requestInputTokens == 100 && retained[0].turnID == "turn", "Archive preserves exact timestamp and request context")
try archive!.begin(); try archive!.record(entry("2026-09-07", id: "rollback")); archive!.rollback()
try archive!.acknowledge { _ in true }; count = try archive!.count; check(count == 1, "Rolled-back scan cannot leak detail records")
let csvURL = root.appendingPathComponent("requests.csv")
let exported = try RequestExport.write(archive: archive!, destination: csvURL, query: UsageQuery(period: 1), catalog: [:], effort: "All levels", now: date("2026-09-10"))
let csv = try String(contentsOf: csvURL, encoding: .utf8)
check(exported == 1 && csv.contains("2026-09-07T00:02:03.456Z") && csv.contains("single_request") && csv.contains(UsageMetadata.unknownAccount), "Export retains fractional timestamp, explicit granularity and unattributed account face")
let source = try RequestArchive(url: root.appendingPathComponent("source.sqlite"))
try source.record(entry("2026-09-07", id: "different-id"), admitted: true)
let excluded = try archive!.importAccepted(from: source, groups: [CostRecovery.groupKey(first)], accounts: [:])
check(excluded == 1, "Skipped identity-conflicting groups must be observable")
count = try archive!.count; check(count == 1, "Same group totals with changed event identities must not double the archive")
print("PASS: durable pending archive, restart acknowledgment, immutable dedup, rollback, exact timestamp export and conflicting backfill IDs")

do {
    check(UsageMetadata.accountAttribution(nil) == "unknown",
          "Missing account stays unknown, not a guessed person")
    check(UsageMetadata.accountAttribution(Account(id: "a", label: "Ada")) == "inferred from local sign-in observation",
          "An observed account is local sign-in evidence, matching History export")
    let url = root.appendingPathComponent("attribution.csv")
    let store = try RequestArchive(url: root.appendingPathComponent("attribution.sqlite"))
    var row = entry("2026-09-07", id: "attributed")
    row.account = Account(id: "a", label: "Ada")
    try store.record(row, admitted: true)
    _ = try RequestExport.write(archive: store, destination: url, query: UsageQuery(period: 1), catalog: [:], effort: "All levels", now: date("2026-09-10"))
    let text = try String(contentsOf: url, encoding: .utf8)
    check(text.contains(UsageMetadata.inferredAccount),
          "Request CSV uses the History sign-in attribution face")
}
print("PASS: request and History account attribution share one local sign-in face")

do {
    let url = root.appendingPathComponent("count-cache.sqlite")
    let store = try RequestArchive(url: url)
    try store.begin()
    for index in 0..<10_000 { try store.record(entry("2026-09-07", id: "count-\(index)"), admitted: true) }
    try store.commit()
    for _ in 0..<100 {
        let value = try store.count
        check(value == 10_000, "Unchanged refreshes retain the exact archive total")
    }
    check(store.countQueryCount == 1, "One baseline query serves 100 refreshes")
    try store.record(entry("2026-09-07", id: "pending-count"))
    try store.record(entry("2026-09-07", id: "count-0"), admitted: true)
    var value = try store.count
    check(value == 10_000, "Pending rows and admitted duplicate IDs never increase the total")
    try store.acknowledge { _ in true }
    try store.acknowledge { _ in true }
    try store.record(entry("2026-09-07", id: "direct-count"), admitted: true)
    value = try store.count
    check(value == 10_002 && store.countQueryCount == 1, "Acknowledgement and direct admission update the baseline without recounting")
    try store.begin()
    try store.record(entry("2026-09-07", id: "rollback-count"), admitted: true)
    value = try store.count; check(value == 10_003, "Count includes this connection's transactional admissions")
    store.rollback()
    value = try store.count; check(value == 10_002, "Rollback discards the transactional count")
    try store.record(entry("2026-09-07", id: "failure-a"))
    try store.record(entry("2026-09-07", id: "failure-b"))
    do {
        try store.acknowledge { id in
            if id == "failure-b" { throw RequestArchive.failure("Synthetic acknowledgement failure") }
            return true
        }
        preconditionFailure("Acknowledgement must fail after its first mutation")
    } catch {}
    value = try store.count; check(value == 10_002, "Partial acknowledgement failure rolls back rows and count")
    try store.acknowledge { _ in true }
    value = try store.count; check(value == 10_004, "Retry admits exactly once after failure")
    let observer = try RequestArchive(url: url, readOnly: true)
    value = try observer.count; check(value == 10_004, "A reopened archive rebuilds its own exact baseline")
    try store.record(entry("2026-09-07", id: "external-count"), admitted: true)
    value = try observer.count
    check(value == 10_005 && observer.countQueryCount == 2, "Another connection's commit invalidates a read-only cached total")
    do {
        try observer.record(entry("2026-09-07", id: "read-only-count"), admitted: true)
        preconditionFailure("Read-only admission must fail")
    } catch {}
    value = try observer.count; check(value == 10_005, "Failed mutation cannot advance the cached total")
    let recovered = try RequestArchive(url: root.appendingPathComponent("count-import.sqlite"))
    let importedEntry = entry("2026-09-07", id: "import-count")
    try recovered.record(importedEntry, admitted: true)
    try store.importAccepted(from: recovered, groups: [CostRecovery.groupKey(importedEntry)], accounts: [:])
    // Existing identities conflict with this synthetic group's replacement, so it is excluded.
    value = try store.count; check(value == 10_005, "Excluded recovery groups do not alter the cached total")
    let interrupted = try RequestArchive(url: root.appendingPathComponent("count-import-held.sqlite"))
    var started = false
    let limited = ScanBudget(available: { started ? ScanBudget.reserve : UInt64.max }, footprint: { 0 }, memoryLimit: 100)
    do {
        try interrupted.importAccepted(from: recovered, groups: [CostRecovery.groupKey(importedEntry)], accounts: [:], budget: limited) {
            started = true
        }
        preconditionFailure("Cost recovery should pause before committing")
    } catch { check(error.localizedDescription.contains("5 GB"), "Surface the cost recovery hold") }
    value = try interrupted.count
    check(started && value == 0, "Low space rolls back the active recovery transaction")
    try interrupted.importAccepted(from: recovered, groups: [CostRecovery.groupKey(importedEntry)], accounts: [:])
    value = try interrupted.count
    check(value == 1, "Recovery retries without duplicating the interrupted row")
    let destination = try RequestArchive(url: root.appendingPathComponent("count-import-destination.sqlite"))
    value = try destination.count; check(value == 0, "An empty archive has a measured zero baseline")
    try destination.importAccepted(from: recovered, groups: [CostRecovery.groupKey(importedEntry)], accounts: [:])
    value = try destination.count
    check(value == 1 && destination.countQueryCount == 1, "Accepted recovery maintains the existing count baseline")
    print("PASS: 100 refreshes share one 10000-row count; admission, dedup, rollback, failure, restart, external commits and recovery preserve exact totals")
}

let old = CostRateHistory.estimate(entry("2026-08-20"), service: .standard, sessionBand: "short")
let new = CostRateHistory.estimate(entry("2026-08-22"), service: .standard, sessionBand: "short")
check(old.amounts!.total == Decimal(string: "0.0008")! && new.amounts!.total == Decimal(string: "0.0006")!, "Dated Sol rates must select the correct interval")
check(old.rateCardID != new.rateCardID && old.effectiveUntil == "2026-08-21", "Exportable price provenance identifies effective intervals")
check(CostRateHistory.estimate(entry("2026-08-21"), service: .standard, sessionBand: "short").amounts == nil, "Ambiguous intraday cutovers are unpriced")
check(CostRateHistory.estimate(entry("2026-07-08"), service: .standard, sessionBand: "short").amounts == nil, "Never backdate the earliest verified schedule")
var long = entry("2026-08-22"); long.contextBand = "long"
check(CostRateHistory.estimate(long, service: .standard, sessionBand: "long").amounts == nil, "Current long-context tariff cannot be silently backdated")
var tier = entry("2026-09-08"); tier.requestedService = "priority"
check(CostPricing.estimate(tier, service: .observed).amounts == nil, "Requested tier is not a usage-reported tier")
tier.observedService = "priority"; tier.serviceEvidence = "token_count.info.service_tier"
check(CostPricing.estimate(tier, service: .observed).amounts!.total == CostPricing.estimate(tier, service: .standard).amounts!.total * 2, "Usage-reported tier and explicit comparison remain independent")
print("PASS: dated prices, cutover and prehistory holds, historical context gaps, recorded-tier versus requested-tier separation")

var missing = entry("2026-09-08", id: "missing", effort: nil, tokens: 890)
missing.tokenFields = ["input_tokens", "output_tokens"]; missing.requestInputTokens = nil; missing.contextBand = nil
let coverage = CostCoverage.build([first, missing])
check(coverage.totalTokens == 1010 && coverage.records == 2, "Coverage denominator is all selected processed tokens and records")
check(coverage.dimensions.first { $0.id == "effort" }!.knownTokens == 110, "Token-weighted completeness is not a record percentage")
check(coverage.dimensions.first { $0.id == "cache_write" }!.knownRecords == 1, "An explicit zero is known; missing counter is not")
check(coverage.dimensions.first { $0.id == "service" }!.knownTokens == 0, "Missing tier cannot appear complete")
check(CostPricing.estimate(missing).amounts == nil, "Absent cache fields remain unpriced")
print("PASS: separate completeness dimensions, token and record denominators, zero versus missing fields")

let payload: [String: Any] = ["summary": ["lifetimeTokens": 5000], "dailyUsageBuckets": [["startDate": "2026-09-07", "tokens": 200], ["startDate": "2026-09-09", "tokens": 999]]]
let provider = try ProviderUsage.decode(payload, accountID: "a", afterID: "a", now: date("2026-09-09").addingTimeInterval(500))
var accountEntry = first; accountEntry.account = Account(id: "a", label: "Synthetic", plan: "pro")
let compare = ProviderComparison.build(snapshot: provider, currentID: "a", source: [accountEntry, missing], query: UsageQuery(period: 1), effort: "All levels", now: date("2026-09-09").addingTimeInterval(600))
check(compare.selectedDays == 2 && compare.reportedDays == 1 && compare.providerTokens == 200 && compare.delta == -90, "Only complete matched UTC days compare; absent bucket is not zero")
check(compare.localUnattributedTokens == 0, "Unattributed records outside matched provider days are excluded")
check(ProviderComparison.build(snapshot: provider, currentID: "b", source: [first], query: UsageQuery(period: 1), effort: "All levels").delta == nil, "Account switch invalidates comparison")
check(ProviderComparison.build(snapshot: provider, currentID: "a", source: [first], query: UsageQuery(period: 1, model: "gpt-5.6-sol"), effort: "All levels").delta == nil, "All-model provider totals cannot be compared to a model filter")
check(ProviderComparison.build(snapshot: provider, currentID: "a", source: [first], query: UsageQuery(period: 1, harness: "Codex CLI"), effort: "All levels").delta == nil, "Account-wide provider totals cannot be compared to a Tool filter")
var rejected = false
 do { _ = try ProviderUsage.decode(payload, accountID: "a", afterID: "b") } catch { rejected = true }
check(rejected, "Account switch during read is rejected")
rejected = false
 do { _ = try ProviderUsage.decode(["dailyUsageBuckets": [["startDate": "2026-02-30", "tokens": 2]]], accountID: "a", afterID: "a") } catch { rejected = true }
check(rejected, "Invalid provider day must not silently disappear")
print("PASS: provider day and account validation, matched-day arithmetic, absent-day coverage, partial-day exclusion and filter boundaries")

let home = root.appendingPathComponent("scanner")
let sessions = home.appendingPathComponent("sessions")
try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
func record(_ type: String, _ payload: [String: Any], stamp: String = "2026-09-07T12:00:00.123Z") throws -> Data {
    try JSONSerialization.data(withJSONObject: ["type": type, "timestamp": stamp, "payload": payload], options: [.sortedKeys]) + Data([10])
}
let tokens1: [String: Any] = ["input_tokens": 100, "cached_input_tokens": 0, "cache_write_input_tokens": 0, "output_tokens": 10, "reasoning_output_tokens": 5]
let tokens2: [String: Any] = ["input_tokens": 200, "cached_input_tokens": 0, "cache_write_input_tokens": 0, "output_tokens": 20, "reasoning_output_tokens": 10]
let log = try record("session_meta", ["model_provider": "openai"])
    + record("turn_context", ["model": "gpt-5.6-sol", "effort": "high", "turn_id": "first", "service_tier": "priority"])
    + record("event_msg", ["type": "token_count", "info": ["total_token_usage": tokens1, "last_token_usage": tokens1, "service_tier": "default"]])
    + record("turn_context", ["model": "gpt-5.6-sol", "turn_id": "second"])
    + record("event_msg", ["type": "token_count", "info": ["total_token_usage": tokens2, "last_token_usage": tokens1]], stamp: "2026-09-07T12:00:01.456Z")
try log.write(to: sessions.appendingPathComponent("rollout-00000000-0000-0000-0000-000000000001.jsonl"))
try log.write(to: sessions.appendingPathComponent("rollout-00000000-0000-0000-0000-000000000002.jsonl"))
let ledgerURL = home.appendingPathComponent("ledger.json")
 do {
    let scanner = UsageScanner(home: home, stateURL: ledgerURL); scanner.rebuilding = true; scanner.readAccount = false
    let snapshot = scanner.scan(historical: true)
    check(snapshot.error == nil && snapshot.entries.reduce(0) { $0 + $1.tokens.total } == 220, "Scanner still deduplicates identical fork counters: " + (snapshot.error ?? "unexpected total"))
    var details: [Entry] = []; try scanner.requestArchive!.forEach { details.append($0) }
    check(details.count == 2 && details[0].date != details[1].date, "Archive retains separate timestamped records before daily aggregation")
    check(details[0].requestedService == "priority" && details[0].observedService == "default", "Requested and observed tier have independent provenance")
    check(details[1].effort == nil && details[1].requestedService == nil && details[1].observedService == nil, "Missing next-turn and next-usage metadata does not inherit")
    check(snapshot.entries.allSatisfy { $0.bucket == "day" && $0.requestInputTokens == nil && $0.pricingDay == "2026-09-07" }, "Daily summaries preserve pricing day without claiming a summed request size")
 }
 do {
    let restarted = UsageScanner(home: home, stateURL: ledgerURL); restarted.readAccount = false
    _ = restarted.scan(historical: true)
    let count = try restarted.requestArchive!.count
    check(count == 2 && restarted.ledger.entries.reduce(0) { $0 + $1.tokens.total } == 220, "Durable scan restart must not inflate archive or ledger")
 }
print("PASS: production scan to daily summary and detail archive, fork dedup, service provenance, missing-turn reset and restart")

let pricedReport = CostReport.build(source: [entry("2026-08-22")], query: UsageQuery(period: 1), catalog: [:], basis: .historical, now: date("2026-09-10"))
let historicalCSV = pricedReport.csv()
let legacyHeader = "timestamp,session,provider,model,reasoning_level,input,cached_input,cache_write_input,output,reasoning_subset,granularity,record_count,context_band,effective_context_band,context_scope,reference_rate_card,reference_service,currency,estimated_usd,input_usd,cached_usd,cache_write_usd,reasoning_usd,answer_usd,unpriced_reason"
check(historicalCSV.hasPrefix(legacyHeader + ",schema_version,"), "Existing CSV columns and order remain intact; provenance is appended")
check(historicalCSV.contains("gpt-5.6-sol-2026-08-21") && historicalCSV.contains("Historical rates"), "Historical export includes the actual dated schedule")
print("PASS: compatible CSV prefix and explicit versioned historical provenance")

// The same ID elsewhere in a reconstructed archive must not authorize adding
// a replacement to its retained day, even when that day's totals still match.
let movedDestination = try RequestArchive(url: root.appendingPathComponent("moved-destination.sqlite"))
let movedSource = try RequestArchive(url: root.appendingPathComponent("moved-source.sqlite"))
let retainedA = entry("2026-09-07", id: "moved-A")
let movedA = entry("2026-09-08", id: "moved-A")
let replacementB = entry("2026-09-07", id: "replacement-B")
try movedDestination.record(retainedA, admitted: true)
try movedSource.record(movedA, admitted: true)
try movedSource.record(replacementB, admitted: true)
let admittedGroups = CostRecovery.reconcile(original: [retainedA], reconstructed: [movedA, replacementB]).acceptedKeys
check(admittedGroups.contains(CostRecovery.groupKey(retainedA)), "Regression must reach an accepted counter-matching group")
let movedExcluded = try movedDestination.importAccepted(from: movedSource, groups: admittedGroups, accounts: [:])
var movedRows: [Entry] = []; try movedDestination.forEach { movedRows.append($0) }
check(movedExcluded == 1 && movedRows.count == 1 && movedRows[0].recordID == "moved-A" && movedRows[0].date == retainedA.date, "Moved ID cannot authorize a duplicate replacement on its original day")
let reverseDestination = try RequestArchive(url: root.appendingPathComponent("reverse-destination.sqlite"))
try reverseDestination.record(retainedA, admitted: true)
let reverseExcluded = try reverseDestination.importAccepted(from: movedSource, groups: [CostRecovery.groupKey(movedA)], accounts: [:])
check(reverseExcluded == 1, "Incoming ID retained on an unaccepted day must also reject its new group")
let changedSource = try RequestArchive(url: root.appendingPathComponent("changed-payload.sqlite"))
var changedA = retainedA; changedA.date = changedA.date.addingTimeInterval(60)
try changedSource.record(changedA, admitted: true)
let changedExcluded = try movedDestination.importAccepted(from: changedSource, groups: [CostRecovery.groupKey(retainedA)], accounts: [:])
check(changedExcluded == 1, "Same ID and day cannot hide a conflicting precise timestamp")
let sameSource = try RequestArchive(url: root.appendingPathComponent("same-payload.sqlite"))
try sameSource.record(retainedA, admitted: true)
let archiveBeforeSame = try Data(contentsOf: root.appendingPathComponent("moved-destination.sqlite"))
let sameExcluded = try movedDestination.importAccepted(from: sameSource, groups: [CostRecovery.groupKey(retainedA)], accounts: [:])
check(sameExcluded == 0, "Compatible same-group payload must still reconcile")
let archiveAfterSame = try Data(contentsOf: root.appendingPathComponent("moved-destination.sqlite"))
check(archiveBeforeSame == archiveAfterSame, "Identical recovered rows must not rewrite archive pages")
print("PASS: moved-day identity, reverse cross-group conflict, changed payload and compatible retained record")

let exportArchive = try RequestArchive(url: root.appendingPathComponent("missing-export.sqlite"))
var absent = entry("2026-09-07", id: "absent-fields", tokens: 0)
absent.tokens.output = 0; absent.tokens.reasoning = 0
absent.tokenFields = UsageMetadata.fields.filter { $0 != "input_tokens" && $0 != "output_tokens" }
var explicitZero = absent; explicitZero.recordID = "explicit-zero"; explicitZero.tokenFields = UsageMetadata.fields
try exportArchive.record(absent, admitted: true); try exportArchive.record(explicitZero, admitted: true)
let missingCSV = root.appendingPathComponent("missing-fields.csv")
_ = try RequestExport.write(archive: exportArchive, destination: missingCSV, query: UsageQuery(period: 1), catalog: [:], effort: "All levels", now: date("2026-09-10"))
// These controlled fixture cells contain no embedded commas or escaped quotes.
func fixtureCSV(_ text: String) -> [[String: String]] {
    let lines = text.split(separator: "\n").map(String.init)
    let header = lines[0].split(separator: ",").map(String.init)
    return lines.dropFirst().map { line in
        let values = line.split(separator: ",", omittingEmptySubsequences: false).map { String($0.dropFirst().dropLast()) }
        check(values.count == header.count, "Fixture CSV column count")
        return Dictionary(uniqueKeysWithValues: zip(header, values))
    }
}
let requestRows = fixtureCSV(try String(contentsOf: missingCSV, encoding: .utf8))
check(requestRows.first { $0["record_id"] == "absent-fields" }?["input"] == "" && requestRows.first { $0["record_id"] == "absent-fields" }?["output"] == "", "Request CSV keeps absent input/output blank")
check(requestRows.first { $0["record_id"] == "explicit-zero" }?["input"] == "0" && requestRows.first { $0["record_id"] == "explicit-zero" }?["output"] == "0", "Request CSV preserves explicit input/output zero")
let costRows = fixtureCSV(CostReport.build(source: [absent, explicitZero], query: UsageQuery(period: 1), catalog: [:], now: date("2026-09-10")).csv())
check(costRows[0]["input"] == "" && costRows[0]["output"] == "", "Cost CSV keeps absent input/output blank")
check(costRows[1]["input"] == "0" && costRows[1]["output"] == "0", "Cost CSV preserves explicit input/output zero")
print("PASS: both CSV exports distinguish absent input/output from explicit zero")

var undated = entry("2026-09-07")
let beforeTokens = undated.tokens
undated.pricingDay = nil
UsageMetadata.recoverPricingDay(&undated)
check(undated.pricingDay == "2026-09-07" && undated.tokens == beforeTokens, "A timestamped Codex row recovers the UTC pricing day without changing totals")
var already = entry("2026-09-08"); already.pricingDay = "2026-09-08"
UsageMetadata.recoverPricingDay(&already)
check(already.pricingDay == "2026-09-08", "An existing pricing day is left alone")
let recoveryHome = root.appendingPathComponent("pricing-day")
try FileManager.default.createDirectory(at: recoveryHome, withIntermediateDirectories: true)
var stored = entry("2026-09-07"); stored.pricingDay = nil
var storedLedger = Ledger(); storedLedger.entries = [stored]; storedLedger.started = date("2026-09-01")
try JSONEncoder().encode(storedLedger).write(to: recoveryHome.appendingPathComponent("ledger.json"))
let recoveredScanner = UsageScanner(home: recoveryHome, stateURL: recoveryHome.appendingPathComponent("ledger.json"))
recoveredScanner.readAccount = false
check(recoveredScanner.ledger.entries.count == 1, "Recovery load must keep the admitted row")
check(recoveredScanner.ledger.entries[0].pricingDay == "2026-09-07", "Missing recoverable UTC days are filled on already-admitted rows")
check(recoveredScanner.ledger.entries[0].tokens.total == stored.tokens.total, "Date recovery must not change token totals")
print("PASS: missing UTC pricing day recovery on timestamped Codex rows")

var legacyDay = Entry(date: Date(), session: "legacy", model: "unknown", tokens: Tokens())
legacyDay.bucket = "day"; legacyDay.pricingDay = nil
UsageMetadata.recoverPricingDay(&legacyDay)
assert(legacyDay.pricingDay == nil, "A local daily aggregate cannot establish one UTC pricing day")
print("PASS: legacy daily pricing remains unknown without source evidence")

// Storage-phase failures use synthetic state only. The hook throws before the
// real phase; reopening the scanner models each process-crash recovery window.
do {
    func makeScanner(_ name: String) -> UsageScanner {
        let scanner = UsageScanner(home: root, stateURL: root.appendingPathComponent(name + ".json"))
        scanner.readAccount = false
        return scanner
    }
    let batch = makeScanner("batches")
    for round in 0..<5 {
        for item in 0..<2000 { _ = checkpointAdmit(batch, "batch-\(round)-\(item)") }
        try batch.saveIfNeeded(force: true)
        let disk = try UsageScanner.loadLedger(from: batch.stateURL)
        check(batch.ledger.eventIDs?.isEmpty == true && disk.eventIDs?.isEmpty == true,
              "Committed event IDs live in the indexed table instead of accumulating in metadata")
        check(!batch.needsSave && batch.persistenceCount == round + 1, "One transaction per genuine batch")
    }
    let retainedCount = try batch.requestArchive!.count
    check(retainedCount == 10000 && batch.ledger.entries.reduce(0) { $0 + $1.eventCount } == 10000, "All 10000 requests survive retirement")
    for round in 0..<5 {
        for item in 0..<2000 {
            let id = UsageScanner.foreignIdentity(harness: "checkpoint-test", messageID: "batch-\(round)-\(item)")
            check(batch.identityKnown(id) == true, "Retired identity remains known")
        }
    }
    for _ in 0..<5 { try batch.saveIfNeeded(force: true) }
    check(batch.persistenceCount == 5, "Idle and final flush do not write a clean database")
    // Unforced saves wait out the full-save floor, so steady admissions cost one rewrite per interval.
    let floor = makeScanner("save-floor")
    floor.markMetadataDirty()
    try floor.saveIfNeeded(force: true)
    let floorWrites = floor.persistenceCount
    let saved = floor.lastSave
    for step in 1...5 {
        _ = checkpointAdmit(floor, "save-floor-\(step)")
        try floor.saveIfNeeded(now: saved.addingTimeInterval(Double(step) * 100))
    }
    check(floor.persistenceCount == floorWrites && floor.needsSave, "Admissions inside the save floor stay pending without a rewrite")
    try floor.saveIfNeeded(now: saved.addingTimeInterval(UsageScanner.saveInterval))
    check(floor.persistenceCount == floorWrites + 1 && !floor.needsSave, "One save at the floor settles every pending admission")
    let reopened = makeScanner("batches")
    check(!reopened.needsSave, "Restart ID retirement alone does not require a new commit")
    check(reopened.ledger.entries.reduce(0) { $0 + $1.eventCount } == 10000, "Restart preserves all counters")
    for phase in [CheckpointPhase.ledger, .commit, .acknowledge] {
        let name = "failure-\(phase)"
        var failing: UsageScanner? = makeScanner(name)
        try failing!.saveIfNeeded(force: true)
        let id = checkpointAdmit(failing!, name)
        failing!.ledger.cursors["synthetic"] = Cursor(offset: 42)
        failing!.checkpointWillRun = { step in
            if step == phase { throw RequestArchive.failure("Synthetic phase failure") }
        }
        do { try failing!.saveIfNeeded(force: true); preconditionFailure("Expected phase failure") } catch {}
        let disk = try UsageScanner.loadLedger(from: failing!.stateURL)
        let committed = phase == .acknowledge
        check(!disk.entries.isEmpty == committed && (disk.cursors["synthetic"]?.offset == 42) == committed,
              "Totals and cursors share the commit")
        check(failing!.ledgerStore!.contains(id) == committed, "Event identity shares the ledger commit")
        let invisible = try failing!.requestArchive!.count
        check(invisible == 0 && failing!.needsSave, "Failed phase is retriable and details stay pending")
        failing = nil
        let restart = makeScanner(name)
        let visible = try restart.requestArchive!.count
        check(visible == (committed ? 1 : 0), "Restart acknowledges only durable totals")
        if phase != .acknowledge { _ = checkpointAdmit(restart, name); try restart.saveIfNeeded(force: true) }
        check(restart.identityKnown(id) == true, "Restart/retry knows exact original ID")
    }
    let retry = makeScanner("retry")
    try retry.saveIfNeeded(force: true)
    let durableID = checkpointAdmit(retry, "durable")
    retry.checkpointWillRun = { if $0 == .acknowledge { throw RequestArchive.failure("Synthetic ack failure") } }
    do { try retry.saveIfNeeded(force: true); preconditionFailure("Expected ack failure") } catch {}
    let writes = retry.persistenceCount
    let unsavedID = checkpointAdmit(retry, "not-yet-durable")
    retry.checkpointWillRun = nil
    try retry.saveIfNeeded(now: retry.lastSave)
    let visible = try retry.requestArchive!.count
    check(visible == 1 && retry.ledgerStore!.contains(durableID) == true && retry.ledgerStore!.contains(unsavedID) == false,
          "Retry only acknowledges captured durable IDs, not newer in-memory admissions")
    check(retry.persistenceCount == writes && retry.ledger.eventIDs == [unsavedID], "Ack retry needs no encoding and retires only captured IDs")
    try retry.saveIfNeeded(force: true)
    let finalCount = try retry.requestArchive!.count
    check(finalCount == 2 && !retry.needsSave, "Final flush settles new usage and checkpoint work")
    do {
        let owner = makeScanner("paged-retry")
        let archive = owner.requestArchive!
        try archive.begin()
        let durable = Set((0..<1500).map { checkpointAdmit(owner, "durable-\($0)") })
        try archive.commit()
        // Abort at the last durable ID in sorted order, after at least one full page.
        func archiveSQL(_ sql: String) {
            var db: OpaquePointer?
            check(sqlite3_open_v2(owner.requestArchiveURL.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
                  "Open the synthetic archive")
            defer { sqlite3_close(db) }
            check(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, "Configure late acknowledgement failure")
        }
        archiveSQL("""
            CREATE TRIGGER fail_late BEFORE UPDATE OF admitted ON requests WHEN OLD.id='\(durable.max()!)'
            BEGIN SELECT RAISE(ABORT, 'synthetic acknowledgement failure'); END;
            """)
        do { try owner.saveIfNeeded(force: true); preconditionFailure("Expected late acknowledgement failure") } catch {}
        let rolledBack = try archive.count
        check(rolledBack == 0 && owner.archiveAckPending && owner.persistenceCount == 1,
              "A later failure rolls back earlier pages without losing the committed ledger")
        archiveSQL("DROP TRIGGER fail_late")
        // Observe the writer's own uncommitted first page. A capacity hold
        // must undo it without rewriting the already durable ledger.
        var heldAfter = 0
        owner.scanBudget = ScanBudget(available: {
            heldAfter = try archive.count
            return heldAfter == 0 ? UInt64.max : ScanBudget.reserve
        }, footprint: { 0 }, memoryLimit: 100)
        do { try owner.finishArchiveAcknowledgement(); preconditionFailure("Expected low disk on page two") }
        catch { check(error.localizedDescription.contains("5 GB"), "Report the disk hold") }
        let afterHold = try archive.count
        check(heldAfter == 1000 && afterHold == 0 && owner.archiveAckPending && owner.persistenceCount == 1,
              "Disk pressure rolls back every page and leaves the durable IDs ready for retry")
        owner.scanBudget = nil
        try archive.begin()
        let pending = Set((0..<1100).map { checkpointAdmit(owner, "pending-\($0)") })
        try archive.commit()
        try owner.finishArchiveAcknowledgement()
        var visible = Set<String>()
        try archive.forEach { visible.insert($0.recordID!) }
        check(visible == durable && owner.ledger.eventIDs == pending && owner.persistenceCount == 1,
              "A mixed-page retry admits exactly the committed identities")
    }
    let restarted = makeScanner("paged-retry")
    let restartCount = try restarted.requestArchive!.count
    check(restarted.loadError == nil && restartCount == 1500, "Restart leaves the uncommitted pages hidden")
    let transactionRetry = makeScanner("commit-retry")
    _ = checkpointAdmit(transactionRetry, "commit-retry")
    transactionRetry.checkpointWillRun = { if $0 == .commit { throw RequestArchive.failure("Synthetic pre-commit failure") } }
    do { try transactionRetry.saveIfNeeded(force: true); preconditionFailure("Expected pre-commit failure") } catch {}
    transactionRetry.checkpointWillRun = nil
    try transactionRetry.saveIfNeeded(force: true)
    check(transactionRetry.persistenceCount == 1 && !transactionRetry.needsSave, "A rolled-back transaction can retry without duplicating usage")
}
print("PASS: 10000 IDs in five bounded recovery batches, storage-phase failure/restart, exact retry visibility and no idle rewrites")

for when in ["before", "after"] {
    let url = root.appendingPathComponent("crash-\(when).json")
    let child = Process()
    child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    child.arguments = ["--crash-usage-commit", url.path, when]
    try child.run()
    child.waitUntilExit()
    check(child.terminationReason == .uncaughtSignal && child.terminationStatus == SIGKILL,
          "Crash fixture dies at the real transaction boundary")
    let scanner = UsageScanner(home: root, stateURL: url)
    let committed = when == "after"
    let id = UsageScanner.foreignIdentity(harness: "checkpoint-test", messageID: "crash")
    let details = try scanner.requestArchive!.count
    check(scanner.loadError == nil && !scanner.ledger.entries.isEmpty == committed &&
          (scanner.ledger.cursors["crash"]?.offset == 23) == committed &&
          scanner.identityKnown(id) == committed && details == (committed ? 1 : 0),
          "Process kill restores totals, cursor and ID together and acknowledges only committed detail")
}
print("PASS: SIGKILL before COMMIT and after COMMIT before archive acknowledgement")

// Kill a real history scan after the first durable prefix, before archive acknowledgement.
do {
    let home = root.appendingPathComponent("scan-interruption")
    let directory = home.appendingPathComponent("sessions")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let log = directory.appendingPathComponent("synthetic.jsonl")
    let state = home.appendingPathComponent("ledger.json")
    func usage(_ n: Int) throws -> Data {
        let total = tokens1.mapValues { ($0 as! Int) * n }
        return try record("event_msg", ["type": "token_count", "info": ["total_token_usage": total, "last_token_usage": tokens1]])
    }
    var bytes = Data()
    for n in 1...4 { bytes += try usage(n) }
    let prefix = bytes.count
    for n in 5...11 { bytes += try usage(n) }
    try bytes.write(to: log)
    let child = Process()
    child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    child.arguments = ["--crash-scan", state.path]
    try child.run()
    child.waitUntilExit()
    check(child.terminationReason == .uncaughtSignal && child.terminationStatus == SIGKILL, "Interrupted after a real scan checkpoint")
    let owner = UsageScanner(home: home, stateURL: state)
    owner.readAccount = false
    owner.scanBatchLimit = 4
    let visible = try owner.requestArchive!.count
    check(owner.loadError == nil && visible == 4 && owner.ledger.historyImportedAt == nil &&
          owner.ledger.historyCursors?["sessions/synthetic.jsonl"]?.offset == UInt64(prefix),
          "Only a validated prefix survives and the interrupted history is not marked complete")
    let resumed = owner.scan(historical: true)
    check(resumed.error == nil && owner.lastWork.codexBytes == bytes.count - prefix &&
          resumed.entries.reduce(0) { $0 + $1.tokens.total } == 11 * 110, "Resume reads only the remaining tail")
    let append = try usage(12)
    let handle = try FileHandle(forWritingTo: log)
    try handle.seekToEnd()
    try handle.write(contentsOf: append)
    try handle.close()
    let updated = owner.scan(historical: true, changedPaths: [log])
    let count = try owner.requestArchive!.count
    check(updated.error == nil && owner.lastWork.codexBytes == append.count && count == 12 &&
          updated.entries.reduce(0) { $0 + $1.tokens.total } == 12 * 110, "A tiny append is admitted exactly once")
    let repeated = owner.scan(historical: true)
    check(repeated.error == nil && owner.lastWork.codexBytes == 0 &&
          repeated.entries == updated.entries, "Settled windows do not replay")
}
print("PASS: SIGKILL during history scan, exact prefix recovery, tiny append and idle rescan")

do {
    let state = root.appendingPathComponent("unopened.json")
    let hold = ScanBudget(available: { ScanBudget.reserve }, footprint: { 0 }, memoryLimit: 100)
    let paused = UsageScanner(home: root, stateURL: state, scanBudget: hold)
    check(paused.loadError != nil && !FileManager.default.fileExists(atPath: LedgerStore.url(for: state).path)
          && !FileManager.default.fileExists(atPath: paused.requestArchiveURL.path), "Low space prevents opening a writer")
    let local = ScanBudget.local(root)
    check(try! local.footprint() > 0 && local.available() > 0, "Read local capacity and process footprint")
}

// Simulate pressure just after a committed window. No real volume is filled.
for resource in ["memory", "disk"] {
    let home = root.appendingPathComponent("scan-hold-" + resource)
    let directory = home.appendingPathComponent("sessions")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let state = home.appendingPathComponent("ledger.json")
    let log = directory.appendingPathComponent("synthetic.jsonl")
    var data = Data()
    for n in 1...9 {
        let total = tokens1.mapValues { ($0 as! Int) * n }
        data += try record("event_msg", ["type": "token_count", "info": ["total_token_usage": total, "last_token_usage": tokens1]])
    }
    try data.write(to: log)
    do {
        let owner = UsageScanner(home: home, stateURL: state)
        owner.readAccount = false
        owner.scanBatchLimit = 4
        owner.ledger.started = Date(timeIntervalSince1970: 2_000_000_000)
        var pressure = false
        owner.checkpointWillRun = { if $0 == .acknowledge { pressure = true } }
        owner.scanBudget = ScanBudget(available: { pressure && resource == "disk" ? ScanBudget.reserve : UInt64.max },
            footprint: { pressure && resource == "memory" ? 100 : 0 }, memoryLimit: 100)
        let held = owner.scan(historical: true)
        let visible = try owner.requestArchive!.count
        check(held.error != nil && owner.persistenceCount == 1 && visible == 0 && owner.archiveAckPending,
              "Resource pressure before acknowledgement leaves the durable prefix pending")
    }
    let reopened = UsageScanner(home: home, stateURL: state)
    reopened.readAccount = false
    let recovered = try reopened.requestArchive!.count
    check(recovered == 4, "Startup acknowledges exactly the durable prefix before resuming")
    let result = reopened.scan(historical: true)
    let visible = try reopened.requestArchive!.count
    check(result.error == nil && visible == 9 && result.entries.reduce(0) { $0 + $1.tokens.total } == 990,
          "Resource pause resumes exactly once after restart")
}
print("PASS: disk and memory limits preserve committed history and resume at the next request")

// Measure actual SQLite WAL frame bytes for a metadata-only source read and
// one admission. Start each fixture from the same kind of legacy snapshot.
func walBytes(_ url: URL) throws -> Int {
    let wal = URL(fileURLWithPath: LedgerStore.url(for: url).path + "-wal")
    guard FileManager.default.fileExists(atPath: wal.path) else { return 0 }
    return try wal.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
}

for size in [10_000, 100_000] {
    let home = root.appendingPathComponent("volume-\(size)")
    let sessions = home.appendingPathComponent("sessions")
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    let url = home.appendingPathComponent("ledger.json")
    let log = sessions.appendingPathComponent("synthetic.jsonl")
    var value = entry("2026-09-13")
    value.date = Date()
    value.pricingDay = nil
    UsageMetadata.recoverPricingDay(&value)
    var legacy = Ledger()
    legacy.entries = (0..<size).map { index in
        var item = value
        item.session = "history-\(index)"
        item.recordID = "synthetic-\(index)"
        return item
    }
    for index in 0..<(size / 2) {
        let key = "sessions/retained-\(index).jsonl"
        legacy.cursors[key] = Cursor(offset: UInt64(index))
    }
    legacy.historyCursors = legacy.cursors
    let legacyBytes = try JSONEncoder().encode(legacy)
    try PrivateCache.write(legacyBytes, to: url)
    var metadata = legacy
    metadata.entries = []
    let legacyMetadataBytes = try JSONEncoder().encode(metadata).count
    let scanner = UsageScanner(home: home, stateURL: url, retainRequests: false)
    scanner.readAccount = false
    check(scanner.loadError == nil, scanner.loadError ?? "Migration succeeded")
    let marker = try Data(contentsOf: url)
    let baseline = try walBytes(url)
    let line = Data("{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_started\"}}\n".utf8)
    try line.write(to: log)
    _ = scanner.scan(changedPaths: [log])
    try scanner.saveIfNeeded(force: true)
    let cursorWAL = try walBytes(url)
    let metadataBytes = cursorWAL - baseline
    let id = checkpointAdmit(scanner, "volume")
    try scanner.saveIfNeeded(force: true)
    let admissionBytes = try walBytes(url) - cursorWAL
    let idleBefore = try walBytes(url)
    try scanner.saveIfNeeded(force: true)
    let idleBytes = try walBytes(url) - idleBefore
    let disk = try UsageScanner.loadLedger(from: url)
    check(disk.entries.count == size + 1 && disk.cursors["sessions/synthetic.jsonl"]?.offset == UInt64(line.count) &&
          scanner.ledgerStore?.contains(id) == true, "Rows, cursor and ID survive reload")
    check(metadataBytes > 0 && metadataBytes < 64 * 1024 && admissionBytes > 0 &&
          admissionBytes < 64 * 1024 && idleBytes == 0, "Single changes touch a small bounded set of WAL pages")
    check(try! Data(contentsOf: url) == marker, "Subsequent commits leave the legacy migration marker unchanged")
    let attrs = try FileManager.default.attributesOfItem(atPath: LedgerStore.url(for: url).path)
    check((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600, "Usage database remains private")
    print("PASS: write volume \(size) entries, \(size) cursor rows: previous JSON \(legacyBytes.count) full / \(legacyMetadataBytes) cursor-only payload bytes; SQLite WAL \(admissionBytes) admission / \(metadataBytes) cursor-only / \(idleBytes) idle bytes")
}

for version in [1, 2] {
    let url = root.appendingPathComponent("migrate-\(version).json")
    let id = "pending-\(version)"
    var legacy = Ledger()
    legacy.checkpointID = UUID()
    legacy.started = date("2026-09-01")
    legacy.entries = [entry("2026-09-07", id: "indexed")]
    if version == 1 {
        legacy.entries.append(entry("2026-09-07", id: id))
        legacy.eventIDs = [id]
    }
    legacy.eventIndexReady = true
    let baselineBytes = try JSONEncoder().encode(legacy)
    try PrivateCache.write(baselineBytes, to: url)
    var metadata = legacy
    metadata.entries = []
    metadata.cursors["legacy"] = Cursor(offset: 42)
    metadata.eventIDs = version == 2 ? [id] : []
    let checkpoint = version == 1
        ? LedgerMetadataCheckpoint(baseline: legacy.checkpointID!, metadata: metadata)
        : LedgerMetadataCheckpoint(version: 2, baseline: legacy.checkpointID!, metadata: metadata,
                                   baseCount: 1, appended: [entry("2026-09-07", id: id)])
    let checkpointURL = UsageScanner.metadataURL(for: url)
    let checkpointBytes = try JSONEncoder().encode(checkpoint)
    try PrivateCache.write(checkpointBytes, to: checkpointURL)
    let indexURL = url.deletingPathExtension().appendingPathExtension("events.sqlite")
    do {
        let oldIndex = try EventIndex(url: indexURL, required: false)
        try oldIndex.commit(["indexed"])
    }
    let indexBytes = try Data(contentsOf: indexURL)
    let archive = try RequestArchive(url: url.deletingPathExtension().appendingPathExtension("requests.sqlite"))
    try archive.record(entry("2026-09-07", id: id))
    var scanner: UsageScanner? = UsageScanner(home: root, stateURL: url)
    check(scanner!.loadError == nil && scanner!.ledger.entries.count == 2 &&
          scanner!.ledger.cursors["legacy"]?.offset == 42, "Migrate exact versioned baseline and metadata")
    let details = try archive.count
    check(scanner!.identityKnown(id) == true && scanner!.identityKnown("indexed") == true && details == 1,
          "Migrate indexed and pending identities before acknowledging request details")
    let preserved = url.deletingPathExtension().appendingPathExtension("before-sqlite.json")
    check(try! Data(contentsOf: preserved) == baselineBytes && (try! Data(contentsOf: checkpointURL)) == checkpointBytes &&
          (try! Data(contentsOf: indexURL)) == indexBytes, "Migration preserves predecessor files")
    check((try? JSONDecoder().decode(Ledger.self, from: Data(contentsOf: url))) == nil, "Old readers refuse the migration marker")
    scanner = nil
    let db = LedgerStore.url(for: url)
    try FileManager.default.moveItem(at: db, to: db.appendingPathExtension("held"))
    let missing = UsageScanner(home: root, stateURL: url)
    check(missing.loadError?.contains("database is missing") == true && !FileManager.default.fileExists(atPath: db.path),
          "A missing migrated store must not reimport stale legacy state")
}

let malformedV2Cases: [(String, Int?, String)] = [
    ("mismatched-count", 2, "entry count"),
    ("missing-count", nil, "checkpoint is invalid"),
]
for (name, baseCount, expectedError) in malformedV2Cases {
    let url = root.appendingPathComponent("legacy-v2-\(name).json")
    let checkpointURL = UsageScanner.metadataURL(for: url)
    var legacy = Ledger()
    let baseline = UUID()
    legacy.checkpointID = baseline
    legacy.entries = [entry("2026-09-07", id: "baseline")]
    var metadata = legacy
    metadata.entries = []
    let checkpoint = LedgerMetadataCheckpoint(version: 2, baseline: baseline, metadata: metadata,
                                              baseCount: baseCount, appended: [entry("2026-09-07", id: "appended")])
    let original = try JSONEncoder().encode(legacy)
    let sidecar = try JSONEncoder().encode(checkpoint)
    try PrivateCache.write(original, to: url)
    try PrivateCache.write(sidecar, to: checkpointURL)

    let scanner = UsageScanner(home: root, stateURL: url)
    check(scanner.loadError?.contains(expectedError) == true, "Reject malformed v2 checkpoint: " + name)
    do {
        try scanner.saveIfNeeded(force: true)
        preconditionFailure("A malformed v2 checkpoint must block quit flush")
    } catch {}
    check(try! Data(contentsOf: url) == original && (try! Data(contentsOf: checkpointURL)) == sidecar &&
          !FileManager.default.fileExists(atPath: LedgerStore.url(for: url).path),
          "Refused migration preserves both legacy files and publishes no database")
}
print("PASS: malformed v2 migration refuses a missing or mismatched base count and preserves the original files")

for change in ["none", "ledger", "checkpoint", "index"] {
    let url = root.appendingPathComponent("unsealed-\(change).json")
    let checkpointURL = UsageScanner.metadataURL(for: url)
    let indexURL = url.deletingPathExtension().appendingPathExtension("events.sqlite")
    var legacy = Ledger()
    legacy.checkpointID = UUID()
    legacy.eventIndexReady = true
    legacy.cursors["first"] = Cursor(offset: 7)
    try PrivateCache.write(legacy, to: url)
    try PrivateCache.write(LedgerMetadataCheckpoint(baseline: legacy.checkpointID!, metadata: legacy), to: checkpointURL)
    _ = try EventIndex(url: indexURL, required: false)
    let backup = url.deletingPathExtension().appendingPathExtension("before-sqlite.json")
    // A blocking file stops the upgrade after the SQLite database is published
    // and before the marker replaces the predecessor. Leave that state intact.
    try PrivateCache.write(Data("synthetic blocking file".utf8), to: backup)
    let interrupted = UsageScanner(home: root, stateURL: url)
    check(interrupted.loadError != nil && FileManager.default.fileExists(atPath: LedgerStore.url(for: url).path),
          "Interrupted publication leaves a complete SQLite database beside the predecessor")
    do { _ = try UsageScanner.loadLedger(from: url); preconditionFailure("An unmarked database must not become the profile snapshot") } catch {}
    try FileManager.default.removeItem(at: backup)
    switch change {
    case "ledger":
        legacy.checkpointID = UUID()
        legacy.cursors["first"]?.offset = 99
        legacy.entries.append(entry("2026-09-07", id: "older-build-admission"))
        try PrivateCache.write(legacy, to: url)
    case "checkpoint":
        legacy.cursors["first"]?.offset = 99
        try PrivateCache.write(LedgerMetadataCheckpoint(baseline: legacy.checkpointID!, metadata: legacy), to: checkpointURL)
    case "index":
        try EventIndex(url: indexURL, required: true).commit(["synthetic-legacy-recovery-id"])
    default:
        break
    }
    let resumed = UsageScanner(home: root, stateURL: url)
    if change == "none" {
        let marked = try LedgerStore.isMigrationMarker(url)
        check(resumed.loadError == nil && marked && resumed.ledger.cursors["first"]?.offset == 7,
              "An unchanged predecessor can resume publication after interruption")
    } else {
        check(resumed.loadError?.contains("Legacy usage changed") == true && resumed.ledger.cursors == legacy.cursors,
              "Resuming after an older build saves holds and displays the latest readable ledger")
        let old = try UsageScanner.loadLegacyLedger(from: url)
        let staged = try LedgerStore.read(LedgerStore.url(for: url))
        check(old.entries == legacy.entries && old.cursors == legacy.cursors &&
              staged.entries.isEmpty && staged.cursors["first"]?.offset == 7 &&
              !FileManager.default.fileExists(atPath: backup.path), "Both versions survive a changed " + change)
        do { try resumed.saveIfNeeded(force: true); preconditionFailure("Competing versions must block quit flush") } catch {}
    }
}
print("PASS: interrupted migration resumes a matching predecessor and refuses changed legacy ledger, checkpoint or index")

do {
    let files = FileManager.default
    let original = root.appendingPathComponent("backup-source")
    let copy = root.appendingPathComponent("backup-restored")
    for directory in [original, copy] { try files.createDirectory(at: directory, withIntermediateDirectories: true) }
    let url = original.appendingPathComponent("ledger.json")
    var legacy = Ledger()
    legacy.cursors["legacy"] = Cursor(offset: 7)
    try PrivateCache.write(legacy, to: url)
    let id: String
    let entries: [Entry]
    do {
        let writer = UsageScanner(home: original, stateURL: url)
        check(writer.loadError == nil, "Restore fixture opens its legacy profile")
        id = checkpointAdmit(writer, "backup")
        writer.ledger.cursors["legacy"]?.offset = 42
        try writer.saveIfNeeded(force: true)
        entries = writer.ledger.entries
    }

    let restoredURL = copy.appendingPathComponent("ledger.json")
    for name in ["ledger.sqlite", "ledger.requests.sqlite"] {
        try files.copyItem(at: original.appendingPathComponent(name), to: copy.appendingPathComponent(name))
    }
    do { _ = try UsageScanner.loadLedger(from: restoredURL); preconditionFailure("A copied database alone is not a restore set") } catch {}
    try files.copyItem(at: url, to: restoredURL)
    let restored = UsageScanner(home: copy, stateURL: restoredURL)
    let restoredCount = try restored.requestArchive!.count
    check(restored.loadError == nil && restored.ledger.entries == entries &&
          restored.ledger.cursors["legacy"]?.offset == 42 && restored.identityKnown(id) == true && restoredCount == 1,
          "A stopped profile restores entries, cursor, identities and acknowledged details together")
}
print("PASS: quit and restore the SQLite profile and request archive with the migration marker")

do {
    let url = root.appendingPathComponent("legacy-invalid.json")
    var legacy = Ledger()
    legacy.checkpointID = UUID()
    legacy.cursors["legacy"] = Cursor(offset: 7)
    let baseline = try JSONEncoder().encode(legacy)
    try PrivateCache.write(baseline, to: url)
    let checkpoint = UsageScanner.metadataURL(for: url)
    try PrivateCache.write(Data("broken checkpoint".utf8), to: checkpoint)
    let broken = UsageScanner(home: root, stateURL: url)
    check(broken.loadError != nil && !FileManager.default.fileExists(atPath: LedgerStore.url(for: url).path),
          "Malformed legacy data blocks migration")
    check(try! Data(contentsOf: url) == baseline && (try! Data(contentsOf: checkpoint)) == Data("broken checkpoint".utf8),
          "Failed migration preserves its original files")
    var stale = Ledger()
    stale.checkpointID = UUID()
    stale.cursors["legacy"] = Cursor(offset: 99)
    try PrivateCache.write(LedgerMetadataCheckpoint(baseline: stale.checkpointID!, metadata: stale), to: checkpoint)
    let scanner = UsageScanner(home: root, stateURL: url)
    check(scanner.loadError == nil && scanner.ledger.cursors["legacy"]?.offset == 7, "Stale checkpoint cannot replace the current ledger")
}
print("PASS: v1 and v2 legacy migration, pending archive acknowledgement, stale/corrupt checkpoint and missing-store protection")

do {
    let recoveryHome = root.appendingPathComponent("checkpoint-recovery")
    try FileManager.default.createDirectory(at: recoveryHome.appendingPathComponent("sessions"), withIntermediateDirectories: true)
    let scanner = UsageScanner(home: recoveryHome, stateURL: recoveryHome.appendingPathComponent("ledger.json"))
    scanner.readAccount = false
    let id = UsageScanner.foreignIdentity(harness: "recovery", messageID: "original")
    let original = entry("2026-09-07", id: id)
    scanner.persistAdmitted(original, fingerprint: id, date: original.date)
    scanner.checkpointWillRun = { if $0 == .acknowledge { throw RequestArchive.failure("Synthetic recovery ack failure") } }
    do { try scanner.saveIfNeeded(force: true); preconditionFailure("Expected ack failure") } catch {}
    let writes = scanner.persistenceCount
    do { _ = try scanner.recoverCostDetails(); preconditionFailure("Recovery must settle pending checkpoint first") } catch {}
    check(scanner.persistenceCount == writes, "Recovery failure retries acknowledgement without another transaction")
    scanner.checkpointWillRun = nil
    _ = try scanner.recoverCostDetails()
    let count = try scanner.requestArchive!.count
    check(count == 1 && scanner.ledger.entries.reduce(0) { $0 + $1.tokens.total } == original.tokens.total,
          "Cost recovery settles admitted detail and preserves original counters")
    check(!scanner.needsSave && scanner.ledger.eventIDs?.isEmpty == true, "Recovery publishes through checkpoint owner")
    // A fully recovered repeat is a no-op. Exercise the write-failure path on
    // a genuine legacy qualification upgrade instead of demanding a no-op write.
    scanner.ledger.costMetadataVersion = 1
    scanner.markDirty()
    try scanner.saveIfNeeded(force: true)
    scanner.checkpointWillRun = { if $0 == .acknowledge { throw RequestArchive.failure("Synthetic recovery acknowledgement failure") } }
    do { _ = try scanner.recoverCostDetails(); preconditionFailure("Expected recovered-ledger checkpoint failure") } catch {}
    let recoveryWrites = scanner.persistenceCount
    scanner.checkpointWillRun = nil
    try scanner.saveIfNeeded(force: true)
    check(scanner.persistenceCount == recoveryWrites && !scanner.needsSave, "Recovered durable metadata retries without re-encoding")
}
print("PASS: cost recovery settles pending checkpoint and persists recovered metadata through retryable phases")

check(CostRateHistory.percentChange(from: 5, to: 4) == "-20.0%",
      "Sol input reduction is a signed tenth-percent, not an invented 0%")
check(CostRateHistory.percentChange(from: 30, to: 20) == "-33.3%",
      "Output reduction keeps tenths")
check(CostRateHistory.percentChange(from: 0, to: 4) == "Unavailable",
      "A zero prior published rate is unavailable, not 0%")
let solBefore = CostRateRule.modern("gpt-5.6-sol", input: "5", cached: "0.5", output: "30")
let solAfter = CostRateRule.modern("gpt-5.6-sol", input: "4", cached: "0.4", output: "20")
check(CostRateHistory.changeCaption(from: solBefore, to: solAfter)
      == "Change from previous: input -20.0% · cache read -20.0% · output -33.3%",
      "Input, cache, and output changes share one caption")
print("PASS: published rate-history changes share one signed-percent face")
