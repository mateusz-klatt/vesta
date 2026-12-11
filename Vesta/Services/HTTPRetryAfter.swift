import Foundation

/// Parses an HTTP `Retry-After` value (delta-seconds or HTTP-date) into a delay capped at `maximum`.
enum HTTPRetryAfter {
    static func delay(_ header: String?, now: Date, maximum: TimeInterval) -> TimeInterval? {
        guard let value = header?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        if value.utf8.allSatisfy({ (0x30...0x39).contains($0) }) {
            return min(TimeInterval(UInt64(value) ?? .max), maximum)
        }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.isLenient = false
        // HTTP-date uses IMF-fixdate and accepts the two historical formats.
        let formats = [
            "EEE, dd MMM yyyy HH:mm:ss 'GMT'",
            "EEEE, dd-MMM-yy HH:mm:ss 'GMT'",
            "EEE MMM dd HH:mm:ss yyyy",
            "EEE MMM  d HH:mm:ss yyyy",
            "EEE MMM d HH:mm:ss yyyy",
        ]
        for format in formats {
            formatter.dateFormat = format
            // Reject normalized invalid dates and inputs that only parse partially.
            if let date = formatter.date(from: value), formatter.string(from: date) == value {
                return min(max(0, date.timeIntervalSince(now)), maximum)
            }
        }
        return nil
    }
}
