import Foundation

struct CostLine {
    var entry: Entry
    var estimate: CostEstimate
}
/// Numerator and denominator always describe the same fully priced records.
/// Input-only requests contribute cost; a zero output denominator is unavailable.
struct CostOutput {
    var cost: Decimal = 0
    var input = 0
    var output = 0
    var unpricedOutput = 0
    var missingOutputRecords = 0
    var usdPerMillionOutput: Decimal? { output > 0 ? cost * 1_000_000 / Decimal(output) : nil }
    var inputPerOutput: Decimal? { output > 0 ? Decimal(input) / Decimal(output) : nil }
    var outputCoverage: Double? {
        let total = output + unpricedOutput
        return total > 0 ? Double(output) / Double(total) : nil
    }
    mutating func add(_ entry: Entry, estimate: CostEstimate) {
        if let amounts = estimate.amounts {
            cost += amounts.total; input += entry.tokens.input; output += entry.tokens.output
        } else if entry.hasField("output_tokens") {
            unpricedOutput += entry.tokens.output
        } else { missingOutputRecords += entry.eventCount }
    }
}
struct CostRow: Identifiable {
    var id: String
    var title: String
    var amounts = CostAmounts()
    var pricedTokens = 0
    var unpricedTokens = 0
    var records = 0
    var reportedUsd: Decimal?
    var reportedPartial = false
    var reportedUnverified = false
    var hasPricedRecords = false
    var output = CostOutput()
}
struct CostDay: Identifiable {
    var date: Date
    var amounts = CostAmounts()
    var unpricedTokens = 0
    var output = CostOutput()
    var id: Date { date }
}
struct CostContextIndex: Codable {
    var bands: [String: String] = [:]
    var uncertainSessions = Set<String>()
    init(_ source: [Entry]) { append(source) }
    mutating func append(_ source: [Entry]) {
        for entry in source {
            if entry.provider == nil || entry.model == "Unknown model" { uncertainSessions.insert(entry.session) }
            let key = CostReport.sessionKey(entry), previous = bands[key], next = entry.contextBand ?? "unknown"
            if previous == "long" || next == "long" { bands[key] = "long" }
            else if previous == "unknown" || next == "unknown" { bands[key] = "unknown" }
            else { bands[key] = "short" }
        }
    }
}

struct CostReport {
    var calculatedAt: Date?
    var lines: [CostLine] = []
    var completeness = CostCoverage()
    var amounts = CostAmounts()
    var output = CostOutput()
    var pricedTokens = 0
    var unpricedTokens = 0
    var unknownEffortTokens = 0
    var models: [CostRow] = []
    var efforts: [CostRow] = []
    var days: [CostDay] = []
    var timeline: [CostDay] = []
    var minuteResolution = false
    var dailyOnlyAmount = CostAmounts()
    var issues: [String: Int] = [:]
    var totalTokens: Int { pricedTokens + unpricedTokens }
    var coverage: Double? { totalTokens > 0 ? Double(pricedTokens) / Double(totalTokens) : nil }
    var coverageText: String { CostPricing.percent(coverage) }
    var reportedGrokUsd: Decimal? {
        let amounts = models.compactMap(\.reportedUsd)
        return amounts.isEmpty ? nil : amounts.reduce(0, +)
    }
    var reportedGrokQualification: String {
        if models.contains(where: { $0.reportedPartial }) { return "Includes costs Grok marked partial. Missing amounts remain unavailable." }
        if models.contains(where: { $0.reportedUnverified }) { return "Cost coverage or completeness is unverified for some retained records." }
        return "Completeness as reported by Grok; independently unverified."
    }
    var hasPricedRecords: Bool { lines.contains { $0.estimate.amounts != nil } }
    var availabilityMessage: String {
        guard calculatedAt != nil else { return "Cost results are not available yet." }
        if lines.isEmpty { return "No usage matches this selection." }
        if totalTokens == 0 { return "Selected records contain zero processed tokens. Pricing coverage has no token denominator." }
        if !hasPricedRecords { return "Estimate unavailable. Selected usage has no supported price." }
        if unpricedTokens > 0 { return "Partial estimate. Unpriced usage is excluded from the amount." }
        return "All selected processed tokens have a supported price."
    }
    func statusMessage(sourceAvailable: Bool) -> String {
        sourceAvailable ? availabilityMessage : "Cost estimate unavailable. No successful usage read is available."
    }
    static func sessionKey(_ entry: Entry) -> String { "\(entry.provider ?? "unknown")|\(entry.model)|\(entry.session)" }
    static func build(source: [Entry], query: UsageQuery, catalog: [String: TaskInfo], effort: String = "All levels",
                      service: CostService = .standard, basis: CostPriceBasis = .reference, card: CostRateCard = .reference, now: Date = Date(), context: CostContextIndex? = nil, prefiltered: Bool = false) -> Self {
        let context = context ?? CostContextIndex(source)
        let bands = context.bands, uncertainSessions = context.uncertainSessions
        var result = Self(), models: [String: CostRow] = [:], efforts: [String: CostRow] = [:], days: [Date: CostDay] = [:]
        result.calculatedAt = now
        func add(_ rows: inout [String: CostRow], key: String, title: String, entry: Entry, estimate: CostEstimate) {
            var row = rows[key] ?? CostRow(id: key, title: title)
            if let value = estimate.amounts { row.amounts = row.amounts + value; row.pricedTokens += entry.tokens.total; row.hasPricedRecords = true }
            else { row.unpricedTokens += entry.tokens.total }
            if entry.provider == "xai", entry.harness == Harness.grok {
                row.reportedPartial = row.reportedPartial || entry.costIsPartial == true
                row.reportedUnverified = row.reportedUnverified || entry.costIsPartial == nil || entry.costUsdTicks == nil || (entry.costUsdTicks ?? 0) < 0
                if let ticks = entry.costUsdTicks, ticks >= 0 { row.reportedUsd = (row.reportedUsd ?? 0) + Decimal(ticks) / 10_000_000_000 }
            }
            row.output.add(entry, estimate: estimate)
            row.records += entry.eventCount; rows[key] = row
        }
        let bounds = query.timeBounds(now: now)
        for entry in source where (prefiltered || query.matches(entry, catalog: catalog, bounds: bounds)) && (effort == "All levels" || (entry.effort ?? "Unknown") == effort) {
            let observedBand = bands[sessionKey(entry)]
            let sessionBand = observedBand == "long" ? "long" : (uncertainSessions.contains(entry.session) ? nil : observedBand)
            var estimate = basis == .historical ? CostRateHistory.estimate(entry, service: service, sessionBand: sessionBand) : CostPricing.estimate(entry, card: card, service: service, sessionBand: sessionBand)
            if estimate.priceBasis == nil { estimate.priceBasis = basis.rawValue }
            result.completeness.add(entry)
            result.lines.append(CostLine(entry: entry, estimate: estimate))
            result.output.add(entry, estimate: estimate)
            let date = Calendar.current.startOfDay(for: entry.date)
            var day = days[date] ?? CostDay(date: date)
            day.output.add(entry, estimate: estimate)
            if let value = estimate.amounts {
                result.amounts = result.amounts + value; result.pricedTokens += entry.tokens.total
                day.amounts = day.amounts + value
            } else {
                result.unpricedTokens += entry.tokens.total; day.unpricedTokens += entry.tokens.total
                result.issues[estimate.unavailable ?? "Unknown pricing", default: 0] += entry.tokens.total
            }
            if entry.effort == nil { result.unknownEffortTokens += entry.tokens.total }
            days[date] = day
            add(&models, key: "\(entry.provider ?? "Unknown")|\(entry.model)", title: "\(entry.model) · \(entry.provider ?? "Unknown provider")", entry: entry, estimate: estimate)
            add(&efforts, key: entry.effort ?? "Unknown", title: entry.effort ?? "Unknown", entry: entry, estimate: estimate)
        }
        let order: (CostRow, CostRow) -> Bool = { a, b in a.amounts.total == b.amounts.total ? a.id < b.id : a.amounts.total > b.amounts.total }
        result.models = models.values.sorted(by: order); result.efforts = efforts.values.sorted(by: order)
        result.days = days.values.sorted { $0.date < $1.date }
        // Days already cover every selected line, including unpriced records, after effort filtering.
        result.minuteResolution = UsageTimeline.usesMinutes(query: query, bounds: bounds, dayCount: days.count)
        if result.minuteResolution {
            var minutes: [Date: CostAmounts] = [:]
            for line in result.lines {
                guard let amounts = line.estimate.amounts else { continue }
                guard line.entry.bucket != "day" else { result.dailyOnlyAmount = result.dailyOnlyAmount + amounts; continue }
                let minute = Calendar.current.dateInterval(of: .minute, for: line.entry.date)!.start
                minutes[minute] = (minutes[minute] ?? CostAmounts()) + amounts
            }
            var cumulative = CostAmounts()
            result.timeline = minutes.keys.sorted().map { date in
                cumulative = cumulative + minutes[date]!
                return CostDay(date: date, amounts: cumulative)
            }
        } else { result.timeline = result.days }
        return result
    }
    func csv(card: CostRateCard = .reference, service: CostService = .standard) -> String {
        func quote(_ value: String) -> String { RequestExport.quote(value) }
        let header = "timestamp,session,provider,model,reasoning_level,input,cached_input,cache_write_input,output,reasoning_subset,granularity,record_count,context_band,effective_context_band,context_scope,reference_rate_card,reference_service,currency,estimated_usd,input_usd,cached_usd,cache_write_usd,reasoning_usd,answer_usd,unpriced_reason,schema_version,rate_card,service_selection,applied_service,observed_service,requested_service,price_basis,effective_from,effective_until,verified_on,rate_source,unsplit_output_usd,cache_write_5m_input,cache_write_1h_input,observed_speed,provider_reported_usd,provider_cost_completeness,model_calls"
        let iso = ISO8601DateFormatter()
        let rows = lines.map { line -> String in
            let e = line.entry, a = line.estimate.amounts
            let referenceRule = card.rules.first { $0.provider == e.provider && $0.model == e.model }
            let referenceSource = referenceRule.map { ($0.source ?? card.source).absoluteString } ?? ""
            var values: [String] = [iso.string(from: e.date), e.session, e.provider ?? "Unknown", e.model, e.effort ?? "Unknown"]
            values += [e.hasField("input_tokens") ? String(e.tokens.input) : "", e.hasField("cached_input_tokens") ? String(e.tokens.cached) : "", e.tokens.cacheWrite.map { String($0) } ?? "", e.hasField("output_tokens") ? String(e.tokens.output) : "", e.tokens.thinking.map(String.init) ?? (e.hasField("reasoning_output_tokens") ? String(e.tokens.reasoning) : "")]
            let reference = line.estimate.priceBasis == CostPriceBasis.reference.rawValue
            values += [e.bucket ?? "event", String(e.eventCount), e.contextBand ?? "Unknown", line.estimate.effectiveContextBand ?? "Unknown", line.estimate.contextScope ?? "Unknown", reference ? (line.estimate.rateCardID ?? card.id) : "", reference ? service.rawValue : "", "USD"]
            let amounts: [Decimal?] = [a?.total, a?.input, a?.cached, a?.cacheWrite, e.tokens.thinking != nil || e.hasField("reasoning_output_tokens") ? a?.reasoning : nil, e.tokens.thinking != nil || e.hasField("reasoning_output_tokens") ? a?.answer : nil]
            values += amounts.map { $0.map(CostPricing.decimal) ?? "" }
            values.append(line.estimate.unavailable ?? "")
            values += ["3", line.estimate.rateCardID ?? (reference ? card.id : ""), service.rawValue, line.estimate.appliedService ?? "", e.observedService ?? "", e.requestedService ?? "", line.estimate.priceBasis ?? "", line.estimate.effectiveFrom ?? "", line.estimate.effectiveUntil ?? "", line.estimate.verifiedOn ?? (reference ? (referenceRule?.verifiedOn ?? card.observedOn) : ""), line.estimate.rateSource ?? (reference ? referenceSource : "")]
            let reported = e.provider == "xai" && e.harness == Harness.grok ? e.costUsdTicks.flatMap { $0 >= 0 ? Decimal($0) / 10_000_000_000 : nil } : nil
            values += [a.map { CostPricing.decimal($0.unsplitOutput) } ?? "", e.tokens.cacheWrite5m.map(String.init) ?? "", e.tokens.cacheWrite1h.map(String.init) ?? "", e.observedSpeed ?? "", reported.map(CostPricing.decimal) ?? "", reported == nil ? "" : e.costIsPartial.map { $0 ? "partial" : "reported complete" } ?? "unverified", e.modelCalls.map(String.init) ?? ""]
            return values.map(quote).joined(separator: ",")
        }
        return ([header] + rows).joined(separator: "\n")
    }
}
