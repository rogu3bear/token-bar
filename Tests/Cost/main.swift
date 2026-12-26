import Foundation

// Deliberate process exit proves that a stopped producer leaves one reusable slot.
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--abandon-cost-workspace" {
    do {
        let workspace = try CostRecoveryWorkspace(stateURL: URL(fileURLWithPath: CommandLine.arguments[2]))
        let state = try workspace.prepare()
        let scanner = UsageScanner(home: state.deletingLastPathComponent(), stateURL: state)
        var row = Entry(date: Date(), session: "synthetic", model: "synthetic", tokens: Tokens(["input_tokens": 1, "output_tokens": 1]), account: nil)
        row.recordID = "synthetic-interrupted-event"
        scanner.persistAdmitted(row, fingerprint: row.recordID!, date: row.date)
        try scanner.saveIfNeeded(force: true)
        withExtendedLifetime(workspace) { _exit(0) }
    } catch { _exit(9) }
}

func check(_ condition: @autoclosure () -> Bool, _ message: String) { precondition(condition(), message) }
let now = Date()
func usage(input: Int = 1_000_000, cached: Int = 600_000, writes: Int? = 100_000, output: Int = 100_000, reasoning: Int = 80_000) -> Tokens {
    var values = ["input_tokens": input, "cached_input_tokens": cached, "output_tokens": output, "reasoning_output_tokens": reasoning]
    if let writes { values["cache_write_input_tokens"] = writes }
    return Tokens(values)
}
func entry(_ date: Date = now, model: String = "gpt-6-astra", effort: String? = "high", band: String? = "short", tokens: Tokens = usage()) -> Entry {
    var e = Entry(date: date, session: "synthetic", model: model, tokens: tokens, account: nil)
    e.tokenFields = UsageMetadata.fields.filter { $0 != "cache_write_input_tokens" || tokens.cacheWrite != nil }
    e.provider = "openai"; e.effort = effort; e.contextBand = band; e.costMetadataVersion = 1
    return e
}
let priced = CostPricing.estimate(entry()).amounts!
check(priced.total == Decimal(string: "9.85")!, "Input/cache reads/cache writes/output must be disjoint")
check(priced.reasoning == 4 && priced.answer == 1, "Reasoning is a subset of output, not an extra charge")
let long = CostPricing.estimate(entry(band: "long")).amounts!
check(long.total == Decimal(string: "17.2")!, "Long context changes both input/cache and output rates")
check(CostPricing.estimate(entry(band: "long"), service: .fast).amounts!.total == long.total * 2, "Fast comparison uses the applicable long rates")
check(CostPricing.estimate(entry(effort: "low")).amounts!.total == priced.total, "Effort must never become a price multiplier")
check(CostPricing.estimate(entry(effort: nil)).amounts!.total == priced.total, "Unknown effort can still have a known price")
check(CostPricing.estimate(entry(model: "gpt-6-astra-custom")).amounts == nil, "Never guess aliases")
check(CostPricing.estimate(entry(band: nil)).amounts == nil, "Never infer short context from aggregate counts")
check(CostPricing.estimate(entry(tokens: usage(writes: nil))).amounts == nil, "Unknown cache writes are not zero")
check(CostPricing.estimate(entry(tokens: usage(writes: -1))).amounts == nil, "Reject negative writes")
check(CostPricing.estimate(entry(tokens: usage(cached: 950_000))).amounts == nil, "Reject overlapping cache partitions")
check(CostPricing.estimate(entry(tokens: usage(reasoning: 100_001))).amounts == nil, "Reject reasoning above output")
var unknown = entry(); unknown.provider = nil
check(CostPricing.estimate(unknown).amounts == nil, "A model name does not establish a provider")
print("PASS: decimal pricing, five disjoint contributions, long context, Fast scenario, effort independence and unavailable evidence")

// Expected amounts are computed from the published disjoint tariff columns.
for (model, expected) in [("gpt-6.1-sol", "1.91"), ("gpt-6-sol", "1.97"), ("gpt-6-luna", "0.0985"), ("gpt-daybreak-blue-latest", "3.94")] {
    let estimate = CostPricing.estimate(entry(model: model))
    check(estimate.amounts?.total == Decimal(string: expected)!, "Verified model uses its own cache-read rate: " + model)
    check(estimate.rateSource == CostRateCard.modelSource(model).absoluteString && estimate.verifiedOn == "2026-10-02",
          "Reference exports retain the exact model source and observation date")
    check(CostPricing.estimate(entry(model: model, band: "long"), service: .fast).amounts!.total
          == CostPricing.estimate(entry(model: model, band: "long")).amounts!.total * 2,
          "New request-wide models apply Fast after the long-context tariff")
}
check(CostPricing.estimate(entry(model: "gpt-5.4", tokens: usage(writes: 0)), sessionBand: "short").amounts?.total == Decimal(string: "2.65")!,
      "GPT-5.4 uses its verified standard rate")
check(CostPricing.estimate(entry(model: "gpt-5.4", tokens: usage(writes: 0)), sessionBand: "long").amounts?.total == Decimal(string: "4.55")!,
      "GPT-5.4 retains session-wide context pricing")
check(CostPricing.estimate(entry(model: "gpt-5.4-mini", band: nil, tokens: usage(writes: nil))).amounts?.total == Decimal(string: "0.795")!,
      "GPT-5.4 Mini has no verified context surcharge or separately priced cache writes")
check(CostPricing.estimate(entry(model: "gpt-5.4-mini", tokens: usage(writes: 1))).amounts == nil
      && CostPricing.estimate(entry(model: "gpt-5.4-mini", tokens: usage(writes: 0)), service: .fast).amounts == nil,
      "An unsupported Mini write or Fast tariff stays unpriced")
for model in ["codex-auto-review", "gpt-5.3-codex-spark", "grok-4.7-build", "gpt-6.1-sol-custom"] {
    check(CostPricing.estimate(entry(model: model)).amounts == nil, "Unverified models are never aliased: " + model)
}
var foreignSol = entry(model: "gpt-6.1-sol"); foreignSol.provider = "anthropic"
check(CostPricing.estimate(foreignSol).amounts == nil, "New rates remain provider-scoped")

func historical(_ model: String, _ day: String, band: String = "short", writes: Int? = 0, service: CostService = .standard) -> CostEstimate {
    var row = entry(model: model, band: band, tokens: usage(writes: writes)); row.pricingDay = day
    return CostRateHistory.estimate(row, service: service, sessionBand: band)
}
for (model, launch, next) in [("gpt-6-sol", "2026-09-22", "2026-09-23"), ("gpt-6-luna", "2026-09-22", "2026-09-23"), ("gpt-6.1-sol", "2026-09-29", "2026-09-30")] {
    check(historical(model, "2026-09-21").amounts == nil && historical(model, launch).amounts == nil,
          "Pre-launch and ambiguous launch-day records stay unpriced")
    check(historical(model, next).amounts != nil && historical(model, next).verifiedOn == "2026-10-02",
          "Published launch evidence prices later short-context records")
    check(historical(model, "2026-10-01", band: "long").amounts == nil
          && historical(model, "2026-10-02", band: "long").amounts != nil,
          "Current long-context rates are not backdated")
    check(historical(model, "2026-10-01", service: .fast).amounts == nil
          && historical(model, "2026-10-02", service: .fast).amounts != nil,
          "Current Fast rates are not backdated")
}
check(historical("gpt-6-sol", "2026-09-23", writes: 1).amounts == nil
      && historical("gpt-6.1-sol", "2026-09-30", writes: 1).amounts != nil,
      "Only GPT-6.1 Sol's launch establishes a dated cache-write price")
check(historical("gpt-5.4", "2026-04-20").amounts?.total == Decimal(string: "2.65")!,
      "GPT-5.4's dated launch supports old short-context usage")
for model in ["gpt-5.4-mini", "gpt-daybreak-blue-latest"] {
    check(historical(model, "2026-10-01").amounts == nil && historical(model, "2026-10-02").amounts != nil,
          "Observation-only prices do not manufacture an older tariff or alias binding")
}
print("PASS: October pricing, distinct Sol cache rates, model provenance, older standard rates, historical cutovers and unsupported scenarios")

let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: now)!
let rows = [entry(yesterday, effort: "low"), entry(effort: "high"), entry(effort: nil), unknown]
let report = CostReport.build(source: rows, query: UsageQuery(period: 1), catalog: [:], now: now)
check(report.pricedTokens == 3_300_000 && report.unpricedTokens == 1_100_000 && report.coverage == 0.75, "Coverage includes unpriced usage")
check(report.efforts.contains { $0.id == "Unknown" }, "Missing effort has a visible bin")
check(report.output.output == 300_000 && report.output.unpricedOutput == 100_000 && report.output.outputCoverage == 0.75,
      "Output coverage keeps priced and unpriced output in separate cohorts")
check(report.output.usdPerMillionOutput == Decimal(string: "98.5")! && report.output.inputPerOutput == 10,
      "Full input/cache/output cost is normalized against the same priced output, never unpriced output")
check(report.models.reduce(0) { $0 + $1.output.output } == report.output.output
      && report.days.reduce(Decimal.zero) { $0 + $1.output.cost } == report.amounts.total,
      "Model and daily output comparisons reconcile with the selected priced cohort")
let inputOnly = entry(tokens: usage(input: 100, cached: 0, writes: 0, output: 0, reasoning: 0))
let inputOnlyReport = CostReport.build(source: [inputOnly], query: UsageQuery(period: 1), catalog: [:], now: now)
check(inputOnlyReport.output.cost > 0 && inputOnlyReport.output.usdPerMillionOutput == nil,
      "Input-only work has cost but no cost-per-output denominator")
let mixedOutput = CostReport.build(source: [entry(), inputOnly], query: UsageQuery(period: 1), catalog: [:], now: now)
check(mixedOutput.output.usdPerMillionOutput == Decimal(string: "98.51")!,
      "Input-only requests remain in the full cost numerator when priced output exists")
var absentOutput = entry(); absentOutput.tokenFields?.removeAll { $0 == "output_tokens" }
let missingOutputReport = CostReport.build(source: [entry(), absentOutput], query: UsageQuery(period: 1), catalog: [:], now: now)
check(missingOutputReport.output.missingOutputRecords == 1 && missingOutputReport.output.unpricedOutput == 0
      && missingOutputReport.output.usdPerMillionOutput == Decimal(string: "98.5")!,
      "Missing output fields never become a measured zero or dilute the priced ratio")
var otherAccount = entry(); otherAccount.account = Account(id: "other", label: "Synthetic", plan: "pro")
let outputScoped = CostReport.build(source: [entry(), otherAccount, unknown], query: UsageQuery(period: 1, account: "other"), catalog: [:], now: now)
check(outputScoped.output.output == 100_000 && outputScoped.output.unpricedOutput == 0,
      "Output comparisons follow the same account selection as cost")
check(CostReport.build(source: [entry()], query: UsageQuery(period: 1, model: "absent"), catalog: [:], now: now).output.usdPerMillionOutput == nil,
      "An empty filtered selection has no output comparison")
print("PASS: matched cost/output cohorts, daily and model reconciliation, input-only cost, absent output and account/model filters")
let high = CostReport.build(source: rows, query: UsageQuery(period: 0), catalog: [:], effort: "high", now: now)
check(high.lines.count == 2 && high.unpricedTokens > 0, "Combined date and effort filtering preserves unknown prices")
check(CostReport.build(source: rows, query: UsageQuery(period: 4, start: now, end: yesterday), catalog: [:]).lines.isEmpty, "Reversed date range has no usage")
var oldSession = entry(yesterday, model: "gpt-5.5", effort: "low", band: "long", tokens: usage(writes: 0))
var currentSession = entry(model: "gpt-5.5", effort: "high", tokens: usage(writes: 0))
let session = CostReport.build(source: [oldSession, currentSession], query: UsageQuery(period: 0), catalog: [:], effort: "high", now: now)
check(session.amounts.total == CostPricing.estimate(currentSession, sessionBand: "long").amounts!.total, "Session context must consider excluded dates and efforts")
var uncertainSession = oldSession; uncertainSession.provider = nil; uncertainSession.contextBand = nil
let uncertainReport = CostReport.build(source: [uncertainSession, currentSession], query: UsageQuery(period: 0), catalog: [:], effort: "high", now: now)
check(uncertainReport.pricedTokens == 0, "Unattributed older session context must not be assumed short")
var malicious = entry(); malicious.session = "=1+1,\"line\"\nnext"
let csv = CostReport.build(source: [malicious, unknown], query: UsageQuery(period: 1), catalog: [:]).csv()
check(csv.contains("\"'=1+1,"), "CSV neutralizes formula-leading labels")
check(csv.contains("\"Provider not recorded\"") && csv.contains("\"provider-text-2026-10-19\""), "CSV carries missing-price reasons and dated reference basis")
print("PASS: time/model/effort reports, coverage, unknown bins, session-wide tariff outside filters and safe CSV")

let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: root) }
let scanner = UsageScanner(home: root, stateURL: root.appendingPathComponent("state.json"))
var cursor = Cursor()
func data(_ type: String, _ payload: [String: Any], date: Date = now) -> Data {
    try! JSONSerialization.data(withJSONObject: ["type": type, "timestamp": ISO8601DateFormatter().string(from: date), "payload": payload], options: [.sortedKeys])
}
func counts(_ input: Int, output: Int, write: Int = 0) -> [String: Any] {
    ["input_tokens": input, "cached_input_tokens": 0, "cache_write_input_tokens": write, "output_tokens": output, "reasoning_output_tokens": output / 2]
}
func event(_ total: [String: Any], _ last: [String: Any], date: Date = now) -> Data {
    data("event_msg", ["type": "token_count", "info": ["total_token_usage": total, "last_token_usage": last]], date: date)
}
scanner.consume(data("session_meta", ["model_provider": "openai"]), session: "s", cursor: &cursor, account: nil, poll: now)
scanner.consume(data("turn_context", ["model": "gpt-6-astra", "effort": "high", "turn_id": "one"]), session: "s", cursor: &cursor, account: nil, poll: now)
scanner.consume(event(counts(CostPricing.threshold, output: 10), counts(CostPricing.threshold, output: 10)), session: "s", cursor: &cursor, account: nil, poll: now)
check(scanner.ledger.entries[0].contextBand == "short" && scanner.ledger.entries[0].effort == "high", "Threshold is strictly greater than CostPricing.threshold; capture effort")
scanner.consume(data("turn_context", ["model": "gpt-6-astra", "turn_id": "two"]), session: "s", cursor: &cursor, account: nil, poll: now)
scanner.consume(event(counts(CostPricing.threshold * 2 + 1, output: 20), counts(CostPricing.threshold + 1, output: 10)), session: "s", cursor: &cursor, account: nil, poll: now)
check(scanner.ledger.entries[1].contextBand == "long" && scanner.ledger.entries[1].effort == nil, "Missing new-turn effort must not inherit high")
scanner.consume(event(counts(600_000, output: 30), counts(100, output: 2)), session: "s", cursor: &cursor, account: nil, poll: now)
check(scanner.ledger.entries.last!.contextBand == nil, "Multiple-request deltas do not have an established request band")
var fork = Cursor(); fork.turnID = "two"; fork.model = "gpt-6-astra"
let previousCount = scanner.ledger.entries.count
scanner.consume(event(counts(600_000, output: 30), counts(100, output: 2)), session: "fork", cursor: &fork, account: nil, poll: now)
check(scanner.ledger.entries.count == previousCount, "Cost metadata does not change logical event deduplication")
let legacyJSON = "{\"date\":0,\"session\":\"s\",\"model\":\"m\",\"tokens\":{\"input\":10,\"cached\":0,\"output\":2,\"reasoning\":0}}"
let legacy = try JSONDecoder().decode(Entry.self, from: Data(legacyJSON.utf8))
check(legacy.provider == nil && legacy.effort == nil && legacy.tokens.cacheWrite == nil, "Legacy ledgers decode without inventing metadata")
print("PASS: recorded provider/effort, missing-effort reset, exact threshold, multi-call uncertainty, fork dedup and legacy decoding")

let home = root.appendingPathComponent("recovery")
let sessions = home.appendingPathComponent("sessions")
try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
let id = "11111111-1111-1111-1111-111111111111"
let a = counts(100, output: 10, write: 10), b = counts(300, output: 30, write: 30), last = counts(200, output: 20, write: 20)
let records = [data("session_meta", ["model_provider": "openai"], date: yesterday),
               data("turn_context", ["model": "gpt-6-astra", "effort": "low", "turn_id": "r1"], date: yesterday), event(a, a, date: yesterday),
               data("turn_context", ["model": "gpt-6-astra", "effort": "high", "turn_id": "r2"], date: yesterday), event(b, last, date: yesterday)]
try records.reduce(Data()) { $0 + $1 + Data([10]) }.write(to: sessions.appendingPathComponent("rollout-" + id + ".jsonl"))
let ledgerURL = home.appendingPathComponent("state.json")
let recovery = UsageScanner(home: home, stateURL: ledgerURL)
_ = recovery.scan(historical: true)
_ = recovery.scan()
var saved = recovery.ledger
func oldCursor(_ cursor: Cursor) -> Cursor { var c = cursor; c.provider = nil; c.effort = nil; c.previous?.cacheWrite = nil; return c }
saved.cursors = saved.cursors.mapValues(oldCursor)
saved.historyCursors = saved.historyCursors?.mapValues(oldCursor)
var retained = Entry(date: Calendar.current.startOfDay(for: yesterday), session: id, model: "gpt-6-astra", tokens: Tokens(["input_tokens": 300, "output_tokens": 30, "reasoning_output_tokens": 15]), account: nil)
retained.bucket = "day"; retained.sampleCount = 2
var unavailable = retained; unavailable.session = "missing-source"
saved.entries = [retained, unavailable]
recovery.ledger = saved
recovery.markDirty()
let originalOffsets = recovery.ledger.cursors.mapValues(\.offset)
try recovery.saveIfNeeded(force: true)
let beforePlanCheckpoint = try UsageScanner.loadLedger(from: ledgerURL)
recovery.recordPlan("Synthetic checkpoint plan", date: Date(), account: nil, evidence: "test", model: nil)
try recovery.saveIfNeeded(force: true)
let afterPlanCheckpoint = try UsageScanner.loadLedger(from: ledgerURL)
check(beforePlanCheckpoint.entries == afterPlanCheckpoint.entries &&
      afterPlanCheckpoint.plans?.values.contains { $0.plan == "Synthetic checkpoint plan" } == true,
      "Rollback fixture persists its plan independently of the usage rows")
let before = recovery.ledger.entries.reduce(0) { $0 + $1.tokens.total }
_ = try recovery.recoverCostDetails()
check(recovery.ledger.entries.reduce(0) { $0 + $1.tokens.total } == before, "Recovery never drops or adds historical totals")
check(recovery.ledger.cursors.mapValues(\.offset) == originalOffsets, "Recovery cannot advance live cursors")
check(recovery.ledger.cursors.values.allSatisfy { $0.provider == "openai" && $0.effort == "high" && $0.previous?.cacheWrite == 30 }, "Recover metadata at the exact persisted EOF boundary")
var partial = entry(); partial.provider = nil
let enrichedPartial = CostRecovery.reconcile(original: [partial], reconstructed: [entry()])
check(enrichedPartial.groups == 1 && enrichedPartial.entries[0].provider == "openai", "Partially upgraded unknown metadata can still be enriched")
check(Set(recovery.ledger.entries.filter { $0.session == id }.compactMap(\.effort)) == ["low", "high"], "Recover both effort bins")
check(recovery.ledger.entries.first { $0.session == "missing-source" }?.costMetadataVersion == nil, "Missing raw history remains unchanged")
let again = UsageScanner(home: home, stateURL: ledgerURL)
check(again.ledger.entries.count == 3, "Effort bins survive restart and compaction")
check(again.ledger.entries.filter { $0.session == id }.reduce(0) { $0 + ($1.tokens.cacheWrite ?? 0) } == 30, "Cache writes survive historical reduction")
try again.saveIfNeeded(force: true)
let rollbackBeforeRepeat = Set(try FileManager.default.contentsOfDirectory(atPath: home.path).filter { $0.hasPrefix("ledger-before-cost-") })
let ledgerBeforeRepeat = try UsageScanner.loadLedger(from: ledgerURL)
let repeatWrites = again.persistenceCount
_ = try again.recoverCostDetails()
check(again.ledger.entries.reduce(0) { $0 + $1.tokens.total } == before, "Repeated recovery is idempotent")
let rollbackAfterRepeat = Set(try FileManager.default.contentsOfDirectory(atPath: home.path).filter { $0.hasPrefix("ledger-before-cost-") })
let ledgerAfterRepeat = try UsageScanner.loadLedger(from: ledgerURL)
check(rollbackAfterRepeat == rollbackBeforeRepeat,
      "Unchanged recovery cannot accumulate another full-history rollback copy")
check(ledgerAfterRepeat.entries == ledgerBeforeRepeat.entries && again.persistenceCount == repeatWrites,
      "Unchanged recovery does not replace the durable ledger")
again.ledger.costRecoverySummary = "Earlier recovery status"
again.markMetadataDirty()
try again.saveIfNeeded(force: true)
let statusRevision = again.ledger.reportRevision
_ = try again.recoverCostDetails()
let statusOnlyBackups = Set(try FileManager.default.contentsOfDirectory(atPath: home.path).filter { $0.hasPrefix("ledger-before-cost-") })
let statusOnlyRestored = try UsageScanner.loadLedger(from: ledgerURL)
check(statusOnlyRestored.entries == ledgerBeforeRepeat.entries && statusOnlyBackups == rollbackBeforeRepeat && again.ledger.reportRevision == statusRevision,
      "A recovery-status-only change updates metadata, without another history copy or report revision")
check(statusOnlyRestored.costRecoverySummary == again.ledger.costRecoverySummary && statusOnlyRestored.costRecoverySummary != "Earlier recovery status",
      "The recovery status remains durable through the committed ledger")
var mismatch = retained; mismatch.tokens.input += 1
check(CostRecovery.reconcile(original: [mismatch], reconstructed: recovery.ledger.entries).groups == 0, "Changed source totals cannot replace history")
let preservedFiles = try FileManager.default.contentsOfDirectory(atPath: home.path)
check(preservedFiles.contains { $0.hasPrefix("ledger-before-cost-") }, "Preserve private rollback ledger")
let rollbackLedgers = try preservedFiles.filter { $0.hasPrefix("ledger-before-cost-") }.map {
    try UsageScanner.loadLedger(from: home.appendingPathComponent($0))
}
check(rollbackLedgers.allSatisfy { $0.plans?.values.contains { $0.plan == "Synthetic checkpoint plan" } == true },
      "Self-contained rollback includes metadata stored outside the full history baseline")
check(again.scan(historical: true).entries.reduce(0) { $0 + $1.tokens.total } == before, "Recovery preserves cursors and committed event identities")
// Exercise the same scanner history/live/rebuild sequence as the native model.
// Read clocks may add WAL frames. The admitted rows and separately stored
// archive and rollback artifacts should stay the same without new source usage.
_ = again.scan()
try again.saveIfNeeded(force: true)
func durableFiles() throws -> [String: Data] {
    var result: [String: Data] = [:]
    for name in try FileManager.default.contentsOfDirectory(atPath: home.path)
        where (name.hasPrefix("state.") || name.hasPrefix("ledger-before-cost-")) &&
              !name.hasSuffix("-wal") && !name.hasSuffix("-shm") && name != LedgerStore.url(for: ledgerURL).lastPathComponent {
        result[name] = try Data(contentsOf: home.appendingPathComponent(name))
    }
    return result
}
let warmFiles = try durableFiles()
let warmRows = try again.requestArchive!.count
for iteration in 0..<20 {
    check(again.scan(historical: true).error == nil && again.scan().error == nil, "Normal unchanged refresh remains readable")
    if iteration % 4 == 0 { _ = try again.recoverCostDetails() }
    try again.saveIfNeeded(force: true)
    let files = try durableFiles()
    check(Set(files.keys) == Set(warmFiles.keys), "Repeated normal workflow creates no additional persistent artifacts")
    for (name, bytes) in warmFiles {
        check(files[name] == bytes, "Unchanged history, archive, index and rollback bytes stay stable: " + name)
    }
    let disk = try UsageScanner.loadLedger(from: ledgerURL)
    check(disk.entries == ledgerAfterRepeat.entries, "Read-clock updates preserve admitted entries")
}
check(try! again.requestArchive!.count == warmRows, "Unchanged refreshes do not append archive rows")
let newUsage = [data("turn_context", ["model": "gpt-6-astra", "effort": "high", "turn_id": "r3"], date: yesterday),
                event(counts(350, output: 35, write: 35), counts(50, output: 5, write: 5), date: yesterday)]
let appendHandle = try FileHandle(forWritingTo: sessions.appendingPathComponent("rollout-" + id + ".jsonl"))
try appendHandle.seekToEnd()
try appendHandle.write(contentsOf: newUsage.reduce(Data()) { $0 + $1 + Data([10]) })
try appendHandle.close()
_ = again.scan(historical: true); _ = again.scan(); try again.saveIfNeeded(force: true)
check(again.ledger.entries.reduce(0) { $0 + $1.tokens.total } == before + 55 && (try! again.requestArchive!.count) == warmRows + 1,
      "A genuine append admits exactly its own tokens and one detail row")
let appendedArchive = try Data(contentsOf: again.requestArchiveURL)
for _ in 0..<5 { _ = again.scan(historical: true); _ = again.scan(); try again.saveIfNeeded(force: true) }
let replayedArchive = try Data(contentsOf: again.requestArchiveURL)
check(replayedArchive == appendedArchive && again.ledger.entries.reduce(0) { $0 + $1.tokens.total } == before + 55,
      "Warm refresh after real growth does not append the same usage again")
// A retained ledger can need archive backfill without any summary enrichment.
// Copy only synthetic ledger/index evidence into a fresh archive namespace.
let archiveOnlyURL = home.appendingPathComponent("archive-only.json")
try again.ledgerStore!.backup(to: LedgerStore.url(for: archiveOnlyURL))
let archiveOnly = UsageScanner(home: home, stateURL: archiveOnlyURL)
let archiveOnlyEntries = archiveOnly.ledger.entries
let archiveOnlyRevision = archiveOnly.ledger.reportRevision
check(try! archiveOnly.requestArchive!.count == 0, "Archive-only fixture starts without retained details")
_ = try archiveOnly.recoverCostDetails()
check(archiveOnly.ledger.entries == archiveOnlyEntries && (try! archiveOnly.requestArchive!.count) == warmRows + 1,
      "Missing archive details still materialize without replacing matching ledger entries")
check(archiveOnly.ledger.reportRevision != archiveOnlyRevision,
      "Committed archive-only enrichment invalidates derived report caches")
let archiveOnlyRecoveredRevision = archiveOnly.ledger.reportRevision
_ = try archiveOnly.recoverCostDetails()
check(archiveOnly.ledger.reportRevision == archiveOnlyRecoveredRevision,
      "Repeating archive-only backfill becomes a no-op once its details are retained")
// Repeated changed recoveries keep no verified rollback copy once retention applies.
do {
    let state = home.appendingPathComponent("retention/state.json")
    try FileManager.default.createDirectory(at: state.deletingLastPathComponent(), withIntermediateDirectories: true)
    let scanner = UsageScanner(home: home, stateURL: state)
    _ = scanner.scan(historical: true); _ = scanner.scan()
    let usage = LedgerRetention.usage(scanner.ledger.entries)
    func recover() throws -> Int {
        // The legacy qualification makes each recovery a real change.
        scanner.ledger.costMetadataVersion = 1; scanner.markDirty()
        _ = try scanner.recoverCostDetails()
        check(LedgerRetention.usage(scanner.ledger.entries) == usage, "Recovery keeps every day, task and model total")
        return LedgerRetention.rollbacks(beside: state).count
    }
    let kept = try (0..<4).map { _ in try recover() }
    check(kept == [1, 2, 3, 4], "Without retention each changed recovery leaves a rollback copy")
    let suite = "test.retention." + UUID().uuidString
    let preferences = UserDefaults(suiteName: suite)!
    defer { preferences.removePersistentDomain(forName: suite) }
    scanner.appliesRetention = LedgerRetention.applies(defaults: preferences, preview: false)
    check(!LedgerRetention.applies(defaults: preferences, preview: true), "Preview stores never apply retention")
    preferences.set(false, forKey: LedgerRetention.applyKey)
    check(!LedgerRetention.applies(defaults: preferences, preview: false), "An explicit opt-out remains effective")
    preferences.set(true, forKey: LedgerRetention.applyKey)
    check(!LedgerRetention.applies(defaults: preferences, preview: true), "An explicit opt-in cannot affect previews")
    let bounded = try (0..<4).map { _ in try recover() }
    check(bounded == [2, 2, 2, 2], "A verified recovery removes its own copy and older copies stay capped")
    for _ in 0..<3 {
        scanner.ledger.costMetadataVersion = 1; scanner.markDirty()
        try scanner.saveIfNeeded(force: true)
        let previous = Set(LedgerRetention.rollbacks(beside: state).map(\.url))
        enum Failure: Error { case interrupted }
        scanner.checkpointWillRun = { if $0 == .commit { throw Failure.interrupted } }
        do { _ = try scanner.recoverCostDetails(); check(false, "Expected the recovery commit to fail") }
        catch Failure.interrupted {}
        scanner.checkpointWillRun = nil
        let copies = LedgerRetention.rollbacks(beside: state)
        let newCopies = copies.filter { !previous.contains($0.url) }
        check(copies.count == 2 && newCopies.count == 1, "Failed recovery retains its own copy within the cap")
        let backup = try LedgerStore.read(newCopies[0].url)
        check(backup.costMetadataVersion == 1 && LedgerRetention.usage(backup.entries) == usage, "Failure leaves the pre-recovery ledger readable")
    }
    try scanner.saveIfNeeded(force: true)
    print("recovery copies: disabled \(kept), default \(bounded), after failures \(LedgerRetention.rollbacks(beside: state).count)")
    let changed = scanner.ledger.entries.dropLast()
    check(!scanner.recoveryIsVerified(original: Array(changed)), "A recovery whose totals differ is not verified")
}
print("PASS: 20 native scanner refreshes and five rebuilds preserve usage and rollback artifacts; one real append adds exactly one row")
print("PASS: end-to-end raw-log backfill, exact totals, missing-source retention, restart, cache-write bins, idempotence and rollback")

var freshCursor = Cursor(); freshCursor.offset = 100; freshCursor.model = "gpt-6-astra"; freshCursor.turnID = "t"; freshCursor.previous = usage(); freshCursor.provider = "openai"; freshCursor.effort = "high"
var savedCursor = freshCursor; savedCursor.provider = nil; savedCursor.effort = nil; savedCursor.previous?.cacheWrite = nil
check(CostRecovery.enrichCursor(savedCursor, from: freshCursor).provider == "openai", "Exact boundary enriches unknown cursor metadata")
savedCursor.offset = 99
check(CostRecovery.enrichCursor(savedCursor, from: freshCursor).provider == nil, "Different offsets cannot borrow future metadata")
savedCursor.offset = 100; savedCursor.provider = "different-provider"
check(CostRecovery.enrichCursor(savedCursor, from: freshCursor).effort == nil, "Conflicting known provider must not borrow metadata")
print("PASS: cursor metadata boundary and known-provider conflict preservation")

// Review regressions: preserve a known cache-write count even with incomplete metadata.
var tenWrites = entry(tokens: usage(writes: 10)); tenWrites.effort = nil
var twentyWrites = tenWrites; twentyWrites.effort = "high"; twentyWrites.tokens.cacheWrite = 20
let conflictingWrites = CostRecovery.reconcile(original: [tenWrites], reconstructed: [twentyWrites])
check(conflictingWrites.groups == 0 && conflictingWrites.entries[0].tokens.cacheWrite == 10, "Recovery cannot change known writes from 10 to 20 when effort was unknown")
var sameWrites = tenWrites; sameWrites.effort = "high"
check(CostRecovery.reconcile(original: [tenWrites], reconstructed: [sameWrites]).groups == 1, "Exact known writes still permit recovery of unknown effort")
var missingWrites = sameWrites; missingWrites.tokens.cacheWrite = nil
check(CostRecovery.reconcile(original: [tenWrites], reconstructed: [missingWrites]).groups == 0, "Known writes cannot become unknown")
var unversionedWrites = tenWrites; unversionedWrites.costMetadataVersion = nil
check(CostRecovery.reconcile(original: [unversionedWrites], reconstructed: [twentyWrites]).groups == 0, "Known cache writes remain protected without a metadata-version marker")
let sessionCSV = session.csv()
check(session.lines[0].entry.contextBand == "short" && session.lines[0].estimate.effectiveContextBand == "long" && session.lines[0].estimate.contextScope == "session", "Observed request band and applied session band have distinct owners")
check(sessionCSV.contains("context_band,effective_context_band,context_scope") && sessionCSV.contains("\"short\",\"long\",\"session\""), "CSV explains session-wide long pricing outside the selected period")
let sinceSignIn = CostReport.build(source: rows, query: UsageQuery(period: 5, start: now.addingTimeInterval(-60)), catalog: [:], now: now)
check(sinceSignIn.lines.count == 3, "Since sign-in filters the Cost report at the same shared boundary")
print("PASS: review regressions for exact known writes, applied session tariff CSV, and Since sign-in filtering")

var grokTicks = entry(); grokTicks.provider = "xai"; grokTicks.model = "grok-4.6-build"; grokTicks.costUsdTicks = 12_345
check(CostPricing.estimate(grokTicks).amounts == nil, "xAI provider/model is not an OpenAI rate-card match")
check(grokTicks.costUsdTicks == 12_345, "Grok costUsdTicks stays off the OpenAI historical/reference estimate")
check(CostPricing.estimate(entry()).amounts != nil, "OpenAI fixtures still price after Grok stays unpriced")
print("PASS: Grok ticks remain distinct from OpenAI API-equivalent cost")
let costMinuteDay = Calendar.current.startOfDay(for: now)
let costMinuteNow = costMinuteDay.addingTimeInterval(3600)
let minuteCosts = CostReport.build(source: [entry(costMinuteDay.addingTimeInterval(60)), entry(costMinuteDay.addingTimeInterval(180))], query: UsageQuery(), catalog: [:], now: costMinuteNow)
check(minuteCosts.minuteResolution && minuteCosts.timeline.count == 2, "A single-day cost chart needs separate minute positions")
check(minuteCosts.timeline.last?.amounts.total == minuteCosts.amounts.total, "Minute cost cumulative total must reconcile")
var dayCost = entry(costMinuteDay); dayCost.bucket = "day"
let dailyCost = CostReport.build(source: [dayCost], query: UsageQuery(), catalog: [:], now: costMinuteNow)
check(dailyCost.timeline.isEmpty && dailyCost.dailyOnlyAmount.total == dailyCost.amounts.total, "A daily cost bucket cannot invent a midnight measurement")
print("PASS: minute cost timeline reconciles and daily-only estimates remain outside the minute line")

do {
    let prior = Calendar.current.date(byAdding: .day, value: -1, to: costMinuteNow)!
    let selected = [entry(prior, model: "unknown", effort: "low"), entry(costMinuteNow, effort: "high")]
    let all = UsageQuery(period: 1)
    let mixed = CostReport.build(source: selected, query: all, catalog: [:], now: costMinuteNow)
    check(!mixed.minuteResolution && mixed.timeline.count == 2 && mixed.timeline.first?.unpricedTokens == selected[0].tokens.total,
          "A day with only unpriced records still counts toward daily resolution")
    let filtered = CostReport.build(source: selected, query: all, catalog: [:], effort: "high", now: costMinuteNow)
    check(filtered.minuteResolution && filtered.timeline.count == 1 && filtered.timeline.first?.amounts.total == filtered.amounts.total,
          "Filtering to one day of effort switches a broad selection to cumulative minutes")
    let custom = UsageQuery(period: 4, start: prior, end: prior)
    check(CostReport.build(source: [], query: custom, catalog: [:], now: costMinuteNow).minuteResolution,
          "An empty custom day ends at exclusive midnight and still uses minutes")
    check(!CostReport.build(source: [], query: all, catalog: [:], now: costMinuteNow).minuteResolution,
          "An empty all-time selection stays daily")
}
print("PASS: cost resolution follows filtered days, unpriced records and empty selection bounds")

let emptySelection = CostReport.build(source: rows, query: UsageQuery(period: 1, model: "no-matching-model"), catalog: [:], now: now)
check(emptySelection.calculatedAt == now && emptySelection.coverage == nil && !emptySelection.hasPricedRecords, "Empty selection has no coverage denominator or estimate")
check(emptySelection.availabilityMessage.contains("No usage matches"), "Empty selection is explicit")
let zeroSelection = CostReport.build(source: [entry(tokens: usage(input: 0, cached: 0, writes: 0, output: 0, reasoning: 0))], query: UsageQuery(period: 1), catalog: [:], now: now)
check(zeroSelection.hasPricedRecords && zeroSelection.amounts.total == 0 && zeroSelection.coverage == nil, "A supported zero-token record is a measured zero cost, with undefined token coverage")
let unpricedSelection = CostReport.build(source: [unknown], query: UsageQuery(period: 1), catalog: [:], now: now)
check(unpricedSelection.coverage == 0 && !unpricedSelection.hasPricedRecords, "Unpriced nonzero usage has measured zero coverage")
check(report.availabilityMessage.contains("Partial estimate") && report.coverage == 0.75, "Mixed pricing is partial rather than unavailable")
check(CostPricing.percent(0.75) == "75.0%" && CostPricing.percent(0) == "0.0%" && CostPricing.percent(nil) == "—",
      "Coverage percent is tenths or an em dash")
check(report.coverageText == CostPricing.percent(report.coverage) && report.coverageText == "75.0%", "Headline and evidence share one coverage face")
check(CostPricing.percent(report.output.outputCoverage) == "75.0%", "Output coverage uses the same percent face")
check(CostReport().coverageText == "—", "Uncalculated coverage is an em dash, not 0%")
check(CostReport().calculatedAt == nil && CostReport().coverage == nil, "Uncalculated report is unavailable")
print("PASS: uncalculated, empty selection, measured zero, unpriced and partial cost availability")
check(emptySelection.statusMessage(sourceAvailable: false).contains("unavailable"), "A failed source cannot masquerade as an empty selection")

check(zeroSelection.models.first?.hasPricedRecords == true && zeroSelection.efforts.first?.hasPricedRecords == true, "Zero-cost detail rows remain priced rather than labeled Unpriced")

let mixedZero = CostReport.build(source: [entry(tokens: usage(input: 0, cached: 0, writes: 0, output: 0, reasoning: 0)), unknown], query: UsageQuery(period: 1), catalog: [:], now: now)
check(mixedZero.hasPricedRecords && mixedZero.coverage == 0 && mixedZero.availabilityMessage.contains("Partial"), "Known zero plus unpriced usage is a partial estimate")

// The indexed/cached path must remain equivalent to the reference aggregation.
let cacheNow = Calendar.current.startOfDay(for: now).addingTimeInterval(3600)
var cacheRows = [entry(cacheNow.addingTimeInterval(-86400), band: "long"),
                 entry(cacheNow.addingTimeInterval(-10), band: "short"),
                 entry(cacheNow.addingTimeInterval(2), band: "short")]
for i in cacheRows.indices { cacheRows[i].model = "gpt-5.5"; cacheRows[i].tokens.cacheWrite = 0 }
cacheRows[2].session = "future"
let engine = ReportEngine()
var cacheInputs = ReportRevisionInputs(entries: 1, catalog: 1, query: UsageQuery(), effort: "All levels", service: .standard, basis: .reference)
let cacheResult = engine.build(source: cacheRows, inputs: cacheInputs, catalog: [:], now: cacheNow)
let directUsage = UsageReport.build(entries: cacheRows, query: cacheInputs.query, catalog: [:], now: cacheNow)
let directCost = CostReport.build(source: cacheRows, query: cacheInputs.query, catalog: [:], now: cacheNow)
check(cacheResult.0.csv() == directUsage.csv() && cacheResult.1.csv() == directCost.csv(), "Indexed reports preserve exports, selection and session-wide tariffs")
check(cacheResult.1.lines.first?.estimate.effectiveContextBand == "long", "Out-of-period long-context observation still controls pricing")
_ = engine.build(source: cacheRows, inputs: cacheInputs, catalog: [:], now: cacheNow.addingTimeInterval(1))
check(engine.indexBuilds == 1 && engine.usageBuilds == 1 && engine.costBuilds == 1, "Unchanged inputs perform no aggregation")
cacheInputs.service = .fast
_ = engine.build(source: cacheRows, inputs: cacheInputs, catalog: [:], now: cacheNow.addingTimeInterval(1))
check(engine.indexBuilds == 1 && engine.usageBuilds == 1 && engine.costBuilds == 2, "Pricing-only changes reuse the date index and History report")
let futureResult = engine.build(source: cacheRows, inputs: cacheInputs, catalog: [:], now: cacheNow.addingTimeInterval(2))
check(futureResult.0.entries.count == 2 && engine.usageBuilds == 2, "Future entry invalidates at its exact clock boundary")
cacheRows[1].contextBand = nil
cacheInputs.entries += 1
let enriched = engine.build(source: cacheRows, inputs: cacheInputs, catalog: [:], now: cacheNow.addingTimeInterval(2))
check(engine.indexBuilds == 2 && enriched.1.csv() == CostReport.build(source: cacheRows, query: cacheInputs.query, catalog: [:], service: .fast, now: cacheNow.addingTimeInterval(2)).csv(), "Metadata revision rebuilds indexed context without changing cost semantics")
for period in [0, 1, 2, 3, 4, 5, 6] {
    let query = UsageQuery(period: period, start: cacheNow.addingTimeInterval(-86400), end: cacheNow)
    let selected = ReportIndex(cacheRows).select(query, catalog: [:], now: cacheNow)
    check(selected == cacheRows.filter { query.includes($0, catalog: [:], now: cacheNow) }, "Indexed date bounds match period \(period)")
}
print("PASS: indexed/cache equivalence, out-of-period tariffs, pricing-only reuse, metadata invalidation and future-clock boundaries")

do {
    let lazy = ReportEngine()
    let inputs = ReportRevisionInputs(entries: 1, catalog: 1, query: UsageQuery(), effort: "All levels", service: .standard, basis: .reference)
    _ = lazy.build(source: cacheRows, inputs: inputs, catalog: [:], now: cacheNow.addingTimeInterval(10))
    _ = lazy.build(source: cacheRows, inputs: inputs, catalog: [:], now: cacheNow.addingTimeInterval(3600))
    check(lazy.indexBuilds == 1 && lazy.usageBuilds == 1 && lazy.costBuilds == 1, "Returning to unchanged reports after an hour reuses all aggregation")
    let rolledBack = lazy.build(source: cacheRows, inputs: inputs, catalog: [:], now: cacheNow.addingTimeInterval(1))
    check(lazy.usageBuilds == 2 && !rolledBack.0.entries.contains(where: { $0.session == "future" }), "Clock rollback cannot retain a record that is future again")
    let midnight = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: cacheNow))!
    let tomorrow = lazy.build(source: cacheRows, inputs: inputs, catalog: [:], now: midnight)
    check(tomorrow.0.entries.isEmpty && lazy.indexBuilds == 1 && lazy.usageBuilds == 3, "Today expires at local midnight without rebuilding the unchanged source index")

    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "America/Chicago")!
    for (month, day, hours) in [(3, 8, 23), (11, 1, 25)] {
        let start = calendar.date(from: DateComponents(year: 2026, month: month, day: day))!
        let validity = ReportValidity(now: start, futureRecord: nil, calendar: calendar)
        check(validity.until.timeIntervalSince(start) == Double(hours * 3600), "Local-day expiry honors daylight-saving transitions")
        check(validity.contains(start.addingTimeInterval(3600), calendar: calendar) && !validity.contains(validity.until, calendar: calendar), "Cached values span the actual local day only")
        var otherZone = calendar; otherZone.timeZone = TimeZone(secondsFromGMT: 0)!
        var otherWeek = calendar; otherWeek.firstWeekday = calendar.firstWeekday == 1 ? 2 : 1
        check(!validity.contains(start, calendar: otherZone) && !validity.contains(start, calendar: otherWeek), "Timezone and calendar changes invalidate cached selections")
        check(!validity.contains(start.addingTimeInterval(-1), calendar: calendar), "Clock rollback invalidates even within the same local day")
    }
}
print("PASS: lazy page reuse, midnight, future-record, clock rollback, calendar and timezone boundaries")

// Relaunch and new usage must not re-index settled entries.
do {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("report-index.json")
    let contentID = UUID()
    var inputs = cacheInputs
    let original = ReportEngine(storageURL: url)
    let first = original.build(source: cacheRows, inputs: inputs, catalog: [:], now: cacheNow, sourceID: contentID)
    let restarted = ReportEngine(storageURL: url)
    let restored = restarted.build(source: cacheRows, inputs: inputs, catalog: [:], now: cacheNow, sourceID: contentID)
    check(restarted.indexRestores == 1 && restarted.indexBuilds == 0, "Restart restores the durable index without rebuilding it")
    check(restored.0.csv() == first.0.csv() && restored.1.csv() == first.1.csv(), "Durable index preserves exact reports")
    var appended = cacheRows
    var late = cacheRows[0]; late.date = cacheNow.addingTimeInterval(-100); late.session = "new-task"
    appended.append(late); inputs.entries += 1
    let updated = restarted.build(source: appended, inputs: inputs, catalog: [:], now: cacheNow, sourceID: UUID())
    check(restarted.indexBuilds == 0 && restarted.indexAppends == 1, "Only appended observations extend a restored index")
    check(updated.0.csv() == UsageReport.build(entries: appended, query: inputs.query, catalog: [:], now: cacheNow).csv(), "Late dated appends keep chronological selection correct")
    let mismatched = ReportEngine(storageURL: url)
    _ = mismatched.build(source: cacheRows, inputs: inputs, catalog: [:], now: cacheNow, sourceID: contentID)
    check(mismatched.indexRestores == 0 && mismatched.indexBuilds == 1, "A crash's newer cache cannot substitute for the older durable ledger")
    try Data("broken".utf8).write(to: url)
    let corrupt = ReportEngine(storageURL: url)
    _ = corrupt.build(source: cacheRows, inputs: inputs, catalog: [:], now: cacheNow, sourceID: contentID)
    check(corrupt.indexBuilds == 1, "A damaged derived index rebuilds from saved usage")
}
print("PASS: durable report index restart, incremental append, late events, mismatched baseline and corrupt-cache recovery")

// Same observed account/window interval: no cross-window sums or model tariff inference.
let meterNow = Calendar.current.startOfDay(for: now).addingTimeInterval(3600)
let meterAccount = Account(id: "meter-account", label: "Synthetic", plan: "pro")
func allowance(_ seconds: Double, _ used: Double, reset: Date? = nil) -> QuotaReading {
    QuotaReading(accountID: meterAccount.id, bucket: "standard", name: "Codex", window: "primary", minutes: 300,
                 used: used, reset: reset ?? meterNow.addingTimeInterval(3600), date: meterNow.addingTimeInterval(seconds))
}
func metered(_ seconds: Double, model: String = "gpt-6-astra") -> Entry {
    var value = entry(meterNow.addingTimeInterval(seconds), model: model, tokens: usage(input: 1000, cached: 200, writes: 0, output: 100, reasoning: 20))
    value.account = meterAccount; value.harness = "codex-cli"; value.requestInputTokens = 1000
    return value
}
let meterHistory = [allowance(-600, 10), allowance(-300, 11), allowance(0, 13)]
let meterSource = [metered(-450), metered(-150, model: "gpt-5.6-sol")]
let windowID = meterHistory[0].id
let meterReport = MeteringComparison.build(history: meterHistory, windowID: windowID, accountID: meterAccount.id,
    source: meterSource, query: UsageQuery(period: 1), effort: "All levels", now: meterNow)
check(meterReport.intervals.map(\.usedPoints) == [1, 2] && meterReport.intervals.map(\.tokensPerPoint) == [1100, 550],
      "Matched intervals expose observed allowance divergence for identical local token mix")
check(meterReport.intervals[0].cached == 200 && meterReport.intervals[0].input == 1000,
      "Cache reads remain a subset of input")
let mixedMeter = MeteringComparison.build(history: meterHistory, windowID: windowID, accountID: meterAccount.id,
    source: meterSource + [metered(-350, model: "gpt-5.6-sol")], query: UsageQuery(period: 1), effort: "All levels", now: meterNow)
check(mixedMeter.intervals[0].models.count == 2, "Mixed-model usage remains explicitly mixed at the account level")
let resetHistory = [allowance(-1800, 5), allowance(-600, 10), allowance(-300, 1, reset: meterNow.addingTimeInterval(7200)), allowance(0, 0)]
check(MeteringComparison.build(history: resetHistory, windowID: windowID, accountID: meterAccount.id,
    source: meterSource, query: UsageQuery(period: 1), effort: "All levels", now: meterNow).intervals.isEmpty,
    "Long gaps, resets and decreases cannot become comparable depletion intervals")
var unbound = metered(-400); unbound.account = nil
let incompleteMeter = MeteringComparison.build(history: meterHistory, windowID: windowID, accountID: meterAccount.id,
    source: meterSource + [unbound], query: UsageQuery(period: 1), effort: "All levels", now: meterNow)
check(incompleteMeter.intervals[0].tokensPerPoint == nil && incompleteMeter.intervals[0].unattributed == 1100,
      "Unattributed usage prevents a seemingly complete local ratio")
var coarseMeter = metered(-400); coarseMeter.bucket = "day"
check(MeteringComparison.build(history: meterHistory, windowID: windowID, accountID: meterAccount.id,
    source: meterSource + [coarseMeter], query: UsageQuery(period: 1), effort: "All levels", now: meterNow).intervals.allSatisfy { $0.tokensPerPoint == nil },
    "Unreconciled daily records prevent precise metering ratios")
check(MeteringComparison.build(history: meterHistory, windowID: windowID, accountID: meterAccount.id,
    source: meterSource, query: UsageQuery(period: 1, model: "gpt-6-astra"), effort: "All levels", now: meterNow).intervals.isEmpty,
    "A model-filtered denominator cannot explain whole-account allowance")
let comparisonStore = UsageComparisonStore()
var comparisonState = LiveState()
comparisonState.accounts[meterAccount.id] = LiveAccount(id: meterAccount.id, email: "sample@example.com", plan: "pro", observed: meterNow, quotas: [meterHistory.last!])
comparisonState.quotaHistory = meterHistory
let comparisonQuery = UsageQuery(period: 1)
func refreshComparison(_ revision: UInt64 = 1, quota: UInt64 = 1, query: UsageQuery? = nil) {
    comparisonStore.refresh(source: meterSource, revision: revision, quotaRevision: quota, state: comparisonState,
                            currentID: meterAccount.id, query: query ?? comparisonQuery, effort: "All levels", now: meterNow)
}
func settleComparison() {
    let deadline = Date().addingTimeInterval(10)
    while comparisonStore.busy && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    check(!comparisonStore.busy, "Background comparison completes")
}
refreshComparison(); settleComparison()
check(comparisonStore.metering[windowID]?.intervals.count == 2, "Background owner publishes interval evidence")
refreshComparison(); settleComparison()
check(comparisonStore.builds == 1, "Navigation/re-entry reuses unchanged comparison results")
refreshComparison(2); settleComparison()
check(comparisonStore.builds == 2, "Usage revision invalidates comparison")
refreshComparison(2, quota: 2); settleComparison()
check(comparisonStore.builds == 3, "Retained quota revision invalidates comparison")
refreshComparison(2, quota: 2, query: UsageQuery(period: 1, model: "gpt-6-astra")); settleComparison()
check(comparisonStore.metering[windowID]?.intervals.isEmpty == true, "Query changes replace incompatible comparisons")
print("PASS: matched allowance/token intervals, divergence, mixed models, resets/gaps, attribution/timing gaps and process-owned reuse/invalidation")

var previousDayBucket = coarseMeter; previousDayBucket.date = meterNow.addingTimeInterval(-86400)
let preciseDay = MeteringComparison.build(history: meterHistory, windowID: windowID, accountID: meterAccount.id,
    source: meterSource + [previousDayBucket], query: UsageQuery(period: 1), effort: "All levels", now: meterNow)
check(preciseDay.coarseRecords == 1 && preciseDay.intervals.allSatisfy { $0.tokensPerPoint != nil },
      "A coarse bucket on another day cannot invalidate precise intervals")
var foreign = unbound; foreign.provider = "anthropic"; foreign.harness = ClaudeCodeUsage.harness
check(MeteringComparison.build(history: meterHistory, windowID: windowID, accountID: meterAccount.id,
    source: meterSource + [foreign], query: UsageQuery(period: 1), effort: "All levels", now: meterNow).intervals[0].tokensPerPoint == 1100,
    "Known foreign usage is outside the unknown Codex attribution denominator")
refreshComparison(3, quota: 3); settleComparison()
let completeBeforeQueue = comparisonStore.calculatedAt
refreshComparison(4, quota: 4); refreshComparison(5, quota: 5)
check(comparisonStore.calculatedAt == completeBeforeQueue && comparisonStore.metering[windowID]?.intervals.count == 2,
      "Source/quota changes preserve the last completed result in the same scope")
settleComparison()
check(comparisonStore.metering[windowID]?.intervals.count == 2 && comparisonStore.calculatedAt != nil,
      "Coalesced background updates publish without starving the view")
print("PASS: coarse timing is interval-local, foreign-tool scope is separate, queued updates preserve completed comparison")

let timingArchiveURL = root.appendingPathComponent("meter-timing.sqlite")
let timingArchive = try RequestArchive(url: timingArchiveURL)
var detailOne = metered(-450); detailOne.recordID = "meter-detail-one"
var detailTwo = metered(-150); detailTwo.recordID = "meter-detail-two"
try timingArchive.record(detailOne, admitted: true); try timingArchive.record(detailTwo, admitted: true)
var dailyMeter = detailOne; dailyMeter.date = Calendar.current.startOfDay(for: meterNow)
dailyMeter.tokens = detailOne.tokens + detailTwo.tokens; dailyMeter.bucket = "day"; dailyMeter.sampleCount = 2
dailyMeter.recordID = nil; dailyMeter.requestInputTokens = nil
let archivedComparison = UsageComparisonStore()
archivedComparison.refresh(source: [dailyMeter], revision: 1, quotaRevision: 1, state: comparisonState,
    currentID: meterAccount.id, query: comparisonQuery, effort: "All levels", now: meterNow,
    archiveURL: timingArchiveURL, archiveCount: 2)
let archiveDeadline = Date().addingTimeInterval(10)
while archivedComparison.busy && Date() < archiveDeadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
check(archivedComparison.metering[windowID]?.coarseRecords == 0 && archivedComparison.metering[windowID]?.intervals.map(\.tokensPerPoint) == [1100, 550],
      "Background comparison recovers exact matching archived timing after daily compaction")
var since = comparisonQuery; since.period = 5; since.start = meterNow.addingTimeInterval(-600)
check(MeteringComparison.build(history: meterHistory, windowID: windowID, accountID: meterAccount.id, source: [dailyMeter],
    query: since, effort: "All levels", now: meterNow).coarseRecords == 2,
    "A bucket starting before a partial-day selection still makes overlapping intervals uncertain")
print("PASS: reconciled request archive supplies exact metering timing; partial-day coarse overlap stays unavailable")

// Exercise indexed archive reads through the production decoder, not a synthetic
// replacement list. Irrelevant days/accounts must never be materialized.
let boundedArchiveURL = root.appendingPathComponent("bounded-meter.sqlite")
let boundedArchive = try RequestArchive(url: boundedArchiveURL)
try boundedArchive.record(detailOne, admitted: true); try boundedArchive.record(detailTwo, admitted: true)
var oldDetail = detailOne; oldDetail.date = oldDetail.date.addingTimeInterval(-10 * 86400)
oldDetail.recordID = "outside-period"; try boundedArchive.record(oldDetail, admitted: true)
let irrelevantRows = 1024
for index in 0..<irrelevantRows {
    var irrelevant = oldDetail; irrelevant.recordID = "irrelevant-\(index)"
    try boundedArchive.record(irrelevant, admitted: true)
}
var oldDaily = oldDetail; oldDaily.bucket = "day"; oldDaily.recordID = nil
var foreignDetail = detailOne; foreignDetail.session = "foreign-account"
foreignDetail.account = Account(id: "foreign", label: "Synthetic foreign", plan: "pro")
foreignDetail.recordID = "foreign-detail"; try boundedArchive.record(foreignDetail, admitted: true)
var foreignDaily = foreignDetail; foreignDaily.bucket = "day"; foreignDaily.recordID = nil
var archiveOpens = 0
var failRead = false
let boundedDetails = ComparisonDetails(open: { _ in
    archiveOpens += 1
    return { group in
        if failRead { throw RequestArchive.failure("Injected interrupted group read") }
        var rows: [Entry] = []
        try boundedArchive.forEach(group: group) { rows.append($0) }
        return rows
    }
})
let boundedStore = UsageComparisonStore(details: boundedDetails)
let boundedSource = [dailyMeter, oldDaily, foreignDaily]
func settle(_ store: UsageComparisonStore) {
    let deadline = Date().addingTimeInterval(10)
    while store.busy && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    check(!store.busy, "Bounded comparison completes")
}
func refreshBounded(_ source: [Entry], revision: UInt64, count: Int, at: Date = meterNow) {
    boundedStore.refresh(source: source, revision: revision, quotaRevision: 1, state: comparisonState,
        currentID: meterAccount.id, query: comparisonQuery, effort: "All levels", now: at,
        archiveURL: boundedArchiveURL, archiveCount: count)
    settle(boundedStore)
}
refreshBounded(boundedSource, revision: 1, count: 4 + irrelevantRows)
check(boundedArchive.decodedRowCount == 2 && archiveOpens == 1 && boundedArchive.readVMSteps < irrelevantRows,
      "Group-index read work stays below irrelevant row count; only relevant account/day payloads decode")
check(boundedStore.metering[windowID]?.intervals.map(\.tokensPerPoint) == [1100, 550],
      "Indexed group reads preserve exact reconciliation")
var currentAppend = metered(-30); currentAppend.session = "new-current-task"; currentAppend.recordID = "current-append"
try boundedArchive.record(currentAppend, admitted: true)
refreshBounded(boundedSource + [currentAppend], revision: 2, count: 5 + irrelevantRows)
check(boundedArchive.decodedRowCount == 2 && archiveOpens == 1
      && boundedStore.metering[windowID]?.intervals.last?.tokensPerPoint == 1100,
      "A new current request updates counters without reopening or decoding unchanged recovered history")
let previousIntervals = boundedStore.metering[windowID]?.intervals.map(\.tokensPerPoint)
var extraDetail = metered(-100); extraDetail.recordID = "new-historical-detail"
try boundedArchive.record(extraDetail, admitted: true)
var changedDaily = dailyMeter; changedDaily.tokens = changedDaily.tokens + extraDetail.tokens; changedDaily.sampleCount = 3
failRead = true
refreshBounded([changedDaily, currentAppend], revision: 3, count: 6 + irrelevantRows)
check(boundedStore.recoveryError != nil && boundedStore.metering[windowID]?.intervals.map(\.tokensPerPoint) == previousIntervals,
      "An interrupted group read is visible and preserves the completed comparison")
failRead = false
refreshBounded([changedDaily, currentAppend], revision: 3, count: 6 + irrelevantRows, at: meterNow.addingTimeInterval(31))
check(boundedStore.recoveryError == nil && boundedStore.metering[windowID]?.intervals.last?.tokensPerPoint == 1650,
      "The identical source/query/count can retry a failed expansion and publish recovered timing")

var openAttempts = 0
let retryOpenStore = UsageComparisonStore(details: ComparisonDetails(open: { url in
    openAttempts += 1
    if openAttempts == 1 { throw RequestArchive.failure("Injected transient open failure") }
    let archive = try RequestArchive(url: url, readOnly: true)
    return { group in
        var rows: [Entry] = []; try archive.forEach(group: group) { rows.append($0) }; return rows
    }
}))
func retryOpen(at: Date = meterNow) {
    retryOpenStore.refresh(source: [dailyMeter], revision: 1, quotaRevision: 1, state: comparisonState,
        currentID: meterAccount.id, query: comparisonQuery, effort: "All levels", now: at,
        archiveURL: timingArchiveURL, archiveCount: 2)
    settle(retryOpenStore)
}
retryOpen()
check(retryOpenStore.recoveryError != nil && retryOpenStore.metering[windowID]?.coarseRecords == 2,
      "An archive-open failure retains visible coarse uncertainty")
retryOpen()
check(openAttempts == 1 && retryOpenStore.builds == 1,
      "A one-second dashboard refresh cannot loop on the same failed archive")
retryOpen(at: meterNow.addingTimeInterval(31))
check(openAttempts == 2 && retryOpenStore.recoveryError == nil
      && retryOpenStore.metering[windowID]?.intervals.map(\.tokensPerPoint) == [1100, 550],
      "A later same-source refresh retries archive open instead of caching the failure")
print("PASS: indexed period/account recovery, historical cache reuse on append, visible read failure and same-source open/read retries")

let scopedDetails = ComparisonDetails()
let intervals = [MeteringInterval(start: meterNow.addingTimeInterval(-600), end: meterNow.addingTimeInterval(-300), usedPoints: 1),
                 MeteringInterval(start: meterNow.addingTimeInterval(-450), end: meterNow.addingTimeInterval(-200), usedPoints: 1),
                 MeteringInterval(start: meterNow.addingTimeInterval(-100), end: meterNow, usedPoints: 1)]
let points = [-600.0, -500, -300, -200, -150, -100, -50, 0, 10].map { metered($0) }
let selectedPoints = try scopedDetails.recover(points, intervals: intervals, account: meterAccount.id, url: nil, archiveCount: nil)
check(selectedPoints.map { $0.date.timeIntervalSince(meterNow) } == [-500, -300, -200, -50, 0],
      "Merged interval lookup preserves open starts, closed ends, overlaps and excluded gaps")
print("PASS: merged interval scope boundaries and indexed physical archive read work")

do {
    let stamp = Date(timeIntervalSince1970: 1_000_000_000)
    let idle = UsageComparisonStore.calculatedCaption(stamp, updating: false)
    check(idle == "Calculated " + stamp.formatted(date: .abbreviated, time: .standard),
          "Idle comparison caption is the absolute calculation clock")
    check(UsageComparisonStore.calculatedCaption(stamp, updating: true)
          == idle + " · previous result while updating",
          "A refresh labels the retained calculation instead of implying a new one")
    check(UsageComparisonStore().calculatedCaption == nil,
          "An uncalculated comparison has no calculated-at caption")
}
print("PASS: account-total and allowance-window comparisons share one calculated-at caption")

// Provider tariffs use their own counter and context contracts.
func claudeEntry(_ model: String, five: Int? = 60_000, hour: Int? = 40_000) -> Entry {
    var e = entry(model: model, band: nil)
    e.provider = "anthropic"; e.harness = "Claude Code"
    e.tokenFields = ClaudeCodeUsage.recordedFields
    e.tokens.cacheWrite5m = five; e.tokens.cacheWrite1h = hour
    return e
}
for (model, total) in [("claude-fable-5-1", "9.7"), ("claude-opus-5-5", "3.94"), ("claude-sonnet-5-5", "1.97"), ("claude-haiku-4-5-20251001", "1.015"), ("claude-fable-5", "10.15"), ("claude-opus-5", "5.075"), ("claude-opus-4-8", "5.075"), ("claude-sonnet-5", "2.03"), ("claude-opus-4-6", "5.075"), ("claude-opus-4-7", "5.075"), ("claude-sonnet-4-6", "3.045")] {
    let result = CostPricing.estimate(claudeEntry(model))
    check(result.amounts?.total == Decimal(string: total)!, "Claude exact tariff/duration arithmetic: " + model)
    check(result.amounts?.reasoning == 0 && result.amounts?.answer == 0 && result.amounts!.unsplitOutput > 0,
          "Missing thinking split stays combined, never measured answer")
    check(result.rateSource == ProviderCostRates.anthropicSource.absoluteString, "Claude source survives into estimates")
}
var claude = claudeEntry("claude-opus-5-5")
check(CostPricing.estimate(claude, service: .fast).amounts!.total == Decimal(string: "7.88")!, "Claude Fast stacks with cache lifetimes")
check(CostPricing.estimate(claudeEntry("claude-sonnet-5-5"), service: .fast).amounts == nil, "Unsupported Claude Fast remains unavailable")
check(CostPricing.estimate(claudeEntry("claude-opus-5", five: nil, hour: nil)).amounts == nil, "Aggregate writes cannot select a TTL")
claude.tokens.cacheWrite = 0; claude.tokens.cacheWrite5m = nil; claude.tokens.cacheWrite1h = nil
check(CostPricing.estimate(claude).amounts != nil, "Measured zero writes need no duration assumption")
claude = claudeEntry("claude-opus-5-5"); claude.tokens.cacheWrite1h = 40_001
check(CostPricing.estimate(claude).amounts == nil, "Duration counters must sum exactly to writes")
claude = claudeEntry("claude-opus-5-5"); claude.tokens.thinking = 80_000
check(CostPricing.estimate(claude).amounts?.reasoning == Decimal(string: "1.6")! && CostPricing.estimate(claude).amounts?.unsplitOutput == 0,
      "Recorded thinking is a subset, not an additional charge")
claude.observedService = "standard"; claude.observedSpeed = "fast"
check(CostPricing.appliedService(.observed, entry: claude) == .fast, "Claude speed selects Fast even when service tier says standard")
claude.observedSpeed = nil
check(CostPricing.estimate(claude, service: .observed).amounts == nil, "Unrecorded speed is not observed Standard")
claude.pricingDay = "2026-09-30"
check(CostRateHistory.estimate(claude, service: .standard, sessionBand: nil).amounts == nil, "Current Claude tariff is not backdated")
claude.pricingDay = "2026-10-02"
check(CostRateHistory.estimate(claude, service: .standard, sessionBand: nil).amounts != nil, "Dated Claude observation prices current records")

var grok = entry(model: "grok-4.7", tokens: usage(input: 199_999, cached: 100_000, writes: 0, output: 10_000, reasoning: 5_000))
grok.provider = "xai"; grok.harness = Harness.grok; grok.contextBand = "long"; grok.requestInputTokens = 199_999
check(CostPricing.estimate(grok).amounts?.total == Decimal(string: "0.309998")!, "Grok ignores OpenAI context band and uses its own 200k threshold")
grok.requestInputTokens = 200_000
check(CostPricing.estimate(grok).amounts?.total == Decimal(string: "0.619996")!, "Grok long context doubles output as well as input")
grok.requestInputTokens = nil
check(CostPricing.estimate(grok).amounts == nil, "Multi-call Grok turn is not one long request")
grok.model = "grok-4.7-build"; grok.costUsdTicks = 25_000_000_000; grok.modelCalls = 4
let providerReport = CostReport.build(source: [claudeEntry("claude-opus-5-5"), grok], query: UsageQuery(period: 1), catalog: [:])
check(providerReport.reportedGrokUsd == Decimal(string: "2.5")! && providerReport.amounts.total == Decimal(string: "3.94")!,
      "Recorded Grok cost stays separate from API-equivalent estimates")
let providerCSV = providerReport.csv()
check(providerCSV.contains("provider_reported_usd") && providerCSV.contains("unsplit_output_usd") && providerCSV.contains("unverified"), "Export retains provider costs and combined-output provenance")
var originalClaude = claudeEntry("claude-opus-5-5", five: nil, hour: nil)
var recoveredClaude = claudeEntry("claude-opus-5-5")
recoveredClaude.tokens.thinking = 80_000
check(CostRecovery.reconcile(original: [originalClaude], reconstructed: [recoveredClaude]).groups == 1, "Exact Claude totals admit duration/thinking enrichment")
originalClaude.tokens.cacheWrite5m = 61_000; originalClaude.tokens.cacheWrite1h = 39_000
check(CostRecovery.reconcile(original: [originalClaude], reconstructed: [recoveredClaude]).groups == 0, "Known duration conflicts cannot overwrite history")
check((recoveredClaude.tokens + recoveredClaude.tokens).cacheWrite1h == 80_000 && (recoveredClaude.tokens + Tokens()).cacheWrite1h == nil,
      "Aggregation sums known durations and preserves unavailable details")
check(UsageMetadata.aggregationKey(originalClaude) != UsageMetadata.aggregationKey(claudeEntry("claude-opus-5-5", five: nil, hour: nil)), "Compaction separates known and unknown duration cohorts")
print("PASS: Claude tariffs, cache lifetimes, optional output splits, Fast speed, Grok request threshold, recorded dollars and provider metadata recovery")

check(providerCSV.split(separator: "\n").last!.split(separator: ",", omittingEmptySubsequences: false)[35] == "\"\"", "Unknown Build tariff never exports an OpenAI source binding")
let unresolvedClaudeCSV = CostReport.build(source: [claudeEntry("claude-opus-5", five: nil, hour: nil)], query: UsageQuery(period: 1), catalog: [:]).csv()
check(unresolvedClaudeCSV.contains(ProviderCostRates.anthropicSource.absoluteString), "Known Claude tariff retains its own source when counter metadata is unavailable")
print("PASS: mixed-provider export provenance never assigns OpenAI sources to unsupported Grok IDs")

var sonnetObservation = claudeEntry("claude-sonnet-5-5")
sonnetObservation.pricingDay = "2026-10-18"
check(CostRateHistory.estimate(sonnetObservation, service: .standard, sessionBand: nil).amounts?.total == Decimal(string: "2.03")!,
      "Updated Claude reference rate does not rewrite the retained October2 historical observation")
sonnetObservation.pricingDay = "2026-10-19"
check(CostRateHistory.estimate(sonnetObservation, service: .standard, sessionBand: nil).amounts?.total == Decimal(string: "1.97")!,
      "October19 Claude observation uses the verified five-percent Sonnet cache-read tariff")
check(CostPricing.estimate(sonnetObservation).verifiedOn == "2026-10-19" &&
      CostPricing.estimate(entry()).verifiedOn == "2026-10-02", "Provider refresh retains each tariff's own verification date")
var haiku = claudeEntry("claude-haiku-5-5")
haiku.tokens = usage(input: 100_000, cached: 60_000, writes: 10_000, output: 10_000, reasoning: 0)
haiku.tokens.cacheWrite5m = 6_000; haiku.tokens.cacheWrite1h = 4_000
haiku.requestInputTokens = 100_000
check(CostPricing.estimate(haiku).amounts?.total == Decimal(string: "0.01015")!,
      "Haiku5.5 keeps its base tariff at exactly100k prompt tokens, including cache reads and writes")
haiku.requestInputTokens = 100_001
check(CostPricing.estimate(haiku).amounts?.total == Decimal(string: "0.05075")!,
      "Haiku5.5 applies fivefold input/cache/output rates only above100k per request")
haiku.requestInputTokens = nil
check(CostPricing.estimate(haiku).amounts == nil, "Haiku5.5 cannot infer request length from a cumulative or daily record")
haiku.pricingDay = "2026-10-18"
check(CostRateHistory.estimate(haiku, service: .standard, sessionBand: nil).amounts == nil,
      "New Claude tariff is not copied into unverified historical dates")
print("PASS: dated Anthropic refresh, preserved historical cache prices and exact Haiku5.5 request threshold")

do {
    let fixture = FileManager.default.temporaryDirectory.appendingPathComponent("tokenbar-workspace-test-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: fixture) }
    let state = fixture.appendingPathComponent("ledger.json")
    try Data("original-ledger-is-not-scratch".utf8).write(to: state)
    let retained = fixture.appendingPathComponent("TokenBar-cost-retained-evidence")
    try Data("keep".utf8).write(to: retained)
    func abandonedAttempt() throws -> Int32 {
        let child = Process(); child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = ["--abandon-cost-workspace", state.path]
        try child.run(); child.waitUntilExit(); return child.terminationStatus
    }
    var fileCounts: [Int] = []
    for _ in 0..<3 {
        let status = try abandonedAttempt()
        check(status == 0, "Interrupted producer can claim its owned derived slot")
        let root = fixture.appendingPathComponent("cost-recovery-workspace")
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey])!
            .compactMap { $0 as? URL }.filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
        fileCounts.append(files.count)
    }
    check(Set(fileCounts).count == 1, "Repeated interrupted producers reuse one workspace instead of adding per-attempt copies")
    let workspace = try CostRecoveryWorkspace(stateURL: state)
    let competing = try abandonedAttempt()
    check(competing == 9, "A live workspace owner refuses another producer before reset")
    let fresh = try workspace.prepare()
    let (store, freshLedger) = try LedgerStore.open(for: fresh)
    let archive = try RequestArchive(url: fresh.deletingPathExtension().appendingPathExtension("requests.sqlite"))
    let count = try archive.count
    check(store.contains("synthetic-interrupted-event") == false && count == 0 && freshLedger.entries.isEmpty,
          "Restart resets only derived identities, detail rows and ledger before reconstruction")
    workspace.finish()
    check(!FileManager.default.fileExists(atPath: workspace.root.path), "Normal completion removes its own temporary workspace")
    let retainedBytes = try Data(contentsOf: retained)
    check(retainedBytes == Data("keep".utf8), "Unrelated retained scratch evidence is untouched")
    let originalBytes = try Data(contentsOf: state)
    check(originalBytes == Data("original-ledger-is-not-scratch".utf8), "Reconstruction reset never opens or alters the admitted ledger")
}
print("PASS: single-slot cost scratch, process interruption/restart, exclusive ownership and ordinary completion cleanup")

do {
    let fixture = FileManager.default.temporaryDirectory.appendingPathComponent("tokenbar-workspace-alias-test-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: fixture) }
    let admittedURL = fixture.appendingPathComponent("admitted.sqlite")
    do {
        let admitted = try RequestArchive(url: admittedURL)
        var row = entry(); row.recordID = "synthetic-preserved-event"
        try admitted.record(row, admitted: true)
    }
    for kind in ["symlink", "hardlink", "sidecar"] {
        let parent = fixture.appendingPathComponent(kind)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let state = parent.appendingPathComponent("ledger.json")
        let ledger: URL
        do {
            let abandoned = try CostRecoveryWorkspace(stateURL: state)
            ledger = try abandoned.prepare()
            // Leaving the scope releases custody without successful-return cleanup.
        }
        let alias = ledger.deletingPathExtension().appendingPathExtension(kind == "sidecar" ? "requests.sqlite-journal" : "requests.sqlite")
        if kind != "sidecar" { try FileManager.default.removeItem(at: alias) }
        if kind == "hardlink" { try FileManager.default.linkItem(at: admittedURL, to: alias) }
        else { try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: admittedURL) }
        let original = try Data(contentsOf: admittedURL)
        let restarted = try CostRecoveryWorkspace(stateURL: state)
        var refused = false
        do { _ = try restarted.prepare() } catch { refused = true }
        restarted.finish()
        let retained = try Data(contentsOf: admittedURL)
        let admitted = try RequestArchive(url: admittedURL, readOnly: true)
        let count = try admitted.count
        check(refused && original == retained && count == 1, "Aliased derived " + kind + " is refused before changing an admitted store")
        check(FileManager.default.fileExists(atPath: restarted.root.path), "Refused workspace bytes remain available for diagnosis")
    }
}
print("PASS: interrupted workspace rejects symlink, hardlink and SQLite sidecar aliases without changing admitted bytes/rows")

do {
    let fixture = FileManager.default.temporaryDirectory.appendingPathComponent("tokenbar-workspace-owner-test-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: fixture) }
    for change in ["missing", "changed", "replacement"] {
        let parent = fixture.appendingPathComponent(change)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let workspace = try CostRecoveryWorkspace(stateURL: parent.appendingPathComponent("ledger.json"))
        let ledger = try workspace.prepare()
        let archiveURL = ledger.deletingPathExtension().appendingPathExtension("requests.sqlite")
        do {
            let archive = try RequestArchive(url: archiveURL)
            var row = entry(); row.recordID = "synthetic-owned-row"
            try archive.record(row, admitted: true)
        }
        let original = try Data(contentsOf: archiveURL)
        let marker = workspace.root.appendingPathComponent("owner")
        let binding = try Data(contentsOf: marker)
        var preservedArchive = archiveURL
        if change == "missing" { try FileManager.default.removeItem(at: marker) }
        else if change == "changed" { try Data("changed ownership".utf8).write(to: marker) }
        else {
            let displaced = parent.appendingPathComponent("displaced-owned-workspace")
            try FileManager.default.moveItem(at: workspace.root, to: displaced)
            preservedArchive = displaced.appendingPathComponent("main/ledger.requests.sqlite")
            try FileManager.default.createDirectory(at: workspace.root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try binding.write(to: marker); try PrivateFile.protect(marker)
        }
        workspace.finish()
        check(FileManager.default.fileExists(atPath: workspace.root.path), "Cleanup refuses changed ownership before any reset: " + change)
        var refused = false
        do { _ = try workspace.prepare() } catch { refused = true }
        workspace.finish()
        let retained = try Data(contentsOf: preservedArchive)
        check(refused && retained == original && FileManager.default.fileExists(atPath: workspace.root.path),
              "Missing/changed ownership or replaced root is preserved before reset and cleanup: " + change)
    }
}
print("PASS: reset and cleanup revalidate current marker binding and the retained root identity under custody")
