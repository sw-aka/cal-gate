import Foundation

public enum DateParseError: Error, Equatable {
    case unrecognised(String)
}

/// Parses the date strings agents send.
///
/// - `YYYY-MM-DD` is an all-day date at local midnight of `timeZone`.
/// - An ISO 8601 date-time with an offset or `Z` is an absolute instant.
/// - A date-time without an offset is read in `timeZone`.
public enum DateParsing {
    public static func parse(_ s: String, timeZone: TimeZone = .current) throws -> (date: Date, allDay: Bool) {
        let text = s.trimmingCharacters(in: .whitespaces)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone

        if text.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil {
            guard let day = makeFormatter("yyyy-MM-dd", timeZone: timeZone).date(from: text) else {
                throw DateParseError.unrecognised(s)
            }
            return (calendar.startOfDay(for: day), true)
        }

        for formatter in offsetFormatters {
            if let date = formatter.date(from: text) {
                return (date, false)
            }
        }

        for pattern in ["yyyy-MM-dd'T'HH:mm:ss.SSS", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm"] {
            if let date = makeFormatter(pattern, timeZone: timeZone).date(from: text) {
                return (date, false)
            }
        }

        throw DateParseError.unrecognised(s)
    }

    private static let offsetFormatters: [ISO8601DateFormatter] = {
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return [plain, fractional]
    }()

    private static func makeFormatter(_ pattern: String, timeZone: TimeZone) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = pattern
        formatter.isLenient = false
        return formatter
    }
}

/// JSON with ISO 8601 dates (fractional seconds kept) and sorted keys.
public enum JSONCoding {
    public static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(isoFractional.string(from: date))
        }
        return encoder
    }

    public static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let text = try container.decode(String.self)
            if let date = isoFractional.date(from: text) ?? isoPlain.date(from: text) {
                return date
            }
            // Agents writing batch files may use the same short forms as CLI flags.
            if let parsed = try? DateParsing.parse(text) { return parsed.date }
            throw DecodingError.dataCorruptedError(
                in: container, debugDescription: "invalid ISO 8601 date: \(text)")
        }
        return decoder
    }

    /// `value` as it reads back from its persisted form, or nil.
    static func normalized<T: Codable>(_ value: T) -> T? {
        guard let data = try? encoder.encode(value) else { return nil }
        return try? decoder.decode(T.self, from: data)
    }

    private static let isoFractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let isoPlain: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()
}

extension Calendar {
    /// Whole days between two dates. Counts dates, so clock changes and days without a midnight do not matter.
    public func days(from: Date, to: Date) -> Int {
        guard let a = noon(from), let b = noon(to) else { return 0 }
        return dateComponents([.day], from: a, to: b).day ?? 0
    }

    private func noon(_ date: Date) -> Date? { self.date(bySettingHour: 12, minute: 0, second: 0, of: date) }

    /// The last second of the day a date falls on.
    public func endOfDay(_ date: Date) -> Date {
        // From noon, because some days have no midnight.
        guard let noon = noon(date), let next = self.date(byAdding: .day, value: 1, to: noon)
        else { return date }
        return startOfDay(for: next).addingTimeInterval(-1)
    }
}
