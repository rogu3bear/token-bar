import Foundation

/// ISO-8601 event timestamps from Codex, Claude Code, and UTC day bounds.
///
/// Fractional seconds are optional. A stamp that one reader admits must parse
/// the same way everywhere those logs are tailed. Grok six-digit offsets stay
/// on `GrokUsage.date` until that extra truncation can share this parser.
enum EventTime {
    private static let fractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private static let plain = ISO8601DateFormatter()

    static func parse(_ value: String) -> Date? {
        fractional.date(from: value) ?? plain.date(from: value)
    }

    static func parse(_ raw: Any?) -> Date? {
        guard let value = raw as? String else { return nil }
        return parse(value)
    }
}

enum CodexEventTime {
    private static let format = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

    // Only canonical UTC milliseconds from modern Codex logs. Other spellings
    // and calendar edge cases retain the scanner's existing formatter behavior.
    static func milliseconds(_ stamp: String) -> Date? {
        let bytes = Array(stamp.utf8.prefix(25))
        guard bytes.count == 24, bytes[4] == 45, bytes[7] == 45, bytes[10] == 84,
              bytes[13] == 58, bytes[16] == 58, bytes[19] == 46, bytes[23] == 90 else { return nil }
        for i in [0, 1, 2, 3, 5, 6, 8, 9, 11, 12, 14, 15, 17, 18, 20, 21, 22] {
            guard (48...57).contains(bytes[i]) else { return nil }
        }
        func pair(_ i: Int) -> Int { (Int(bytes[i]) - 48) * 10 + Int(bytes[i + 1]) - 48 }
        let year = pair(0) * 100 + pair(2), month = pair(5), day = pair(8)
        guard (2020...2037).contains(year), (1...12).contains(month),
              pair(11) < 24, pair(14) < 60, pair(17) < 60 else { return nil }
        // No Gregorian century exceptions occur in the supported range.
        let lengths = [31, year % 4 == 0 ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard (1...lengths[month - 1]).contains(day), let date = try? format.parse(stamp) else { return nil }
        // Foundation's ISO formatter and FormatStyle can differ below a
        // microsecond. Recover the original formatter's Unix millisecond value.
        return Date(timeIntervalSince1970: (date.timeIntervalSince1970 * 1000).rounded() / 1000)
    }
}
