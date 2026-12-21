import Foundation

/// Reads the timestamps of the API, `2026-05-01T14:30:00Z` or `2026-05-01T14:30:00.123-04:00`, without a date formatter: a formatter
/// takes 30 to 60 microseconds a date and a list of orders has several in each order.
enum Timestamp {
    /// The date, or nil for anything else, which the caller gives to its date formatter.
    static func parse(_ text: String) -> Date? {
        var text = text

        return text.withUTF8 { bytes -> Date? in
            var at = 0

            func digits(_ count: Int) -> Int? {
                guard at + count <= bytes.count else { return nil }

                var value = 0

                for index in at ..< at + count {
                    let digit = Int(bytes[index]) - 48

                    guard digit >= 0, digit <= 9 else { return nil }

                    value = value * 10 + digit
                }

                at += count

                return value
            }

            func expect(_ character: Character) -> Bool {
                guard at < bytes.count, bytes[at] == character.asciiValue else { return false }

                at += 1

                return true
            }

            guard let year = digits(4), expect("-"), let month = digits(2), expect("-"), let day = digits(2), expect("T"),
                  let hour = digits(2), expect(":"), let minute = digits(2), expect(":"), let second = digits(2) else { return nil }

            guard (1 ... 12).contains(month), day >= 1, day <= daysIn(month: month, year: year), hour < 24, minute < 60, second < 60 else { return nil }

            var fraction = 0.0

            if at < bytes.count, bytes[at] == UInt8(ascii: ".") {
                at += 1

                var scale = 0.1
                var seen = 0

                while at < bytes.count, bytes[at] >= 48, bytes[at] <= 57 {
                    fraction += Double(bytes[at] - 48) * scale
                    scale /= 10
                    seen += 1
                    at += 1
                }

                guard seen > 0 else { return nil }
            }

            var offset = 0

            if expect("Z") {
                offset = 0
            } else if at < bytes.count, bytes[at] == UInt8(ascii: "+") || bytes[at] == UInt8(ascii: "-") {
                let sign = bytes[at] == UInt8(ascii: "-") ? -1 : 1
                at += 1

                guard let hours = digits(2), hours < 24 else { return nil }

                _ = expect(":")

                guard let minutes = digits(2), minutes < 60 else { return nil }

                offset = sign * (hours * 3600 + minutes * 60)
            } else {
                return nil
            }

            guard at == bytes.count else { return nil }

            let seconds = daysFromCivil(year: year, month: month, day: day) * 86400 + hour * 3600 + minute * 60 + second - offset

            return Date(timeIntervalSince1970: Double(seconds) + fraction)
        }
    }

    private static func daysIn(month: Int, year: Int) -> Int {
        switch month {
        case 2: return (year % 4 == 0 && year % 100 != 0) || year % 400 == 0 ? 29 : 28
        case 4, 6, 9, 11: return 30
        default: return 31
        }
    }

    /// Days since 1970-01-01 of a date in the proleptic Gregorian calendar.
    private static func daysFromCivil(year: Int, month: Int, day: Int) -> Int {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yearOfEra = y - era * 400
        let dayOfYear = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear

        return era * 146097 + dayOfEra - 719468
    }
}

extension JSONDecoder {
    /// A decoder that reads the timestamps of the API with `Timestamp` and leaves what that does not read to `formatter`.
    static func reading(timestampsAs formatter: DateFormatter) -> JSONDecoder {
        let decoder = JSONDecoder()

        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)

            if let date = Timestamp.parse(text) ?? formatter.date(from: text) {
                return date
            }

            throw DecodingError.dataCorrupted(DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Date string does not match format expected by formatter."))
        }

        return decoder
    }

    /// The decoder of the stream: the same timestamps as a call reads.
    static func forStream() -> JSONDecoder {
        reading(timestampsAs: CodableHelper().dateFormatter)
    }
}
