import Foundation

func parseISO8601Date(_ raw: String) -> Date? {
    guard !raw.isEmpty else { return nil }
    let b = Array(raw.utf8)
    if b.count >= 20, b[4] == 0x2D, b[7] == 0x2D, (b[10] == 0x54 || b[10] == 0x74),
       b[13] == 0x3A, b[16] == 0x3A
    {
        func digits(_ start: Int, _ count: Int) -> Int? {
            var v = 0
            for i in start ..< (start + count) {
                let c = b[i]
                guard c >= 0x30 && c <= 0x39 else { return nil }
                v = v * 10 + Int(c - 0x30)
            }
            return v
        }
        if let year = digits(0, 4), let month = digits(5, 2), let day = digits(8, 2),
           let hour = digits(11, 2), let minute = digits(14, 2), let second = digits(17, 2),
           month >= 1, month <= 12, day >= 1, day <= 31,
           hour <= 23, minute <= 59, second <= 60
        {
            var idx = 19
            var frac = 0.0
            if idx < b.count && b[idx] == 0x2E {
                idx += 1
                var scale = 0.1
                let fracStart = idx
                while idx < b.count && b[idx] >= 0x30 && b[idx] <= 0x39 {
                    frac += Double(b[idx] - 0x30) * scale
                    scale *= 0.1
                    idx += 1
                }
                if idx == fracStart { return nil }
            }
            var tzOffset: Int? = nil
            if idx == b.count - 1 && (b[idx] == 0x5A || b[idx] == 0x7A) {
                tzOffset = 0
            } else if idx + 6 == b.count && (b[idx] == 0x2B || b[idx] == 0x2D) && b[idx + 3] == 0x3A,
                      let tzH = digits(idx + 1, 2), let tzM = digits(idx + 4, 2),
                      tzH <= 23, tzM <= 59
            {
                let sign = b[idx] == 0x2B ? 1 : -1
                tzOffset = sign * (tzH * 3600 + tzM * 60)
            } else if idx + 5 == b.count && (b[idx] == 0x2B || b[idx] == 0x2D),
                      let tzH = digits(idx + 1, 2), let tzM = digits(idx + 3, 2),
                      tzH <= 23, tzM <= 59
            {
                let sign = b[idx] == 0x2B ? 1 : -1
                tzOffset = sign * (tzH * 3600 + tzM * 60)
            }
            if let tz = tzOffset {
                let y = year - (month <= 2 ? 1 : 0)
                let era = (y >= 0 ? y : y - 399) / 400
                let yoe = y - era * 400
                let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
                let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
                let days = era * 146097 + doe - 719468
                let secs = Double(days * 86400 + hour * 3600 + minute * 60 + second - tz) + frac
                return Date(timeIntervalSince1970: secs)
            }
        }
    }
    let iso = ISO8601DateFormatter()
    iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = iso.date(from: raw) { return d }
    iso.formatOptions = [.withInternetDateTime]
    return iso.date(from: raw)
}

func formatISO8601Date(_ date: Date) -> String {
    let iso = ISO8601DateFormatter()
    iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return iso.string(from: date)
}

struct StampDate {
    let date: Date
    let tolerance: TimeInterval
}

func itemDate(_ item: Item, place: Place) -> StampDate? {
    if place.local {
        if let m = item.modified { return StampDate(date: m, tolerance: 1) }
        if let m = (try? fm.attributesOfItem(atPath: place.path)[.modificationDate]) as? Date {
            return StampDate(date: m, tolerance: 1)
        }
        return nil
    }
    if place.s3 {
        if let m = item.modified { return StampDate(date: m, tolerance: 2) }
        return nil
    }
    guard let token = item.versionToken else { return nil }
    if token.hasPrefix("sftp:") || token.hasPrefix("ftp:") {
        let raw: String
        if token.hasPrefix("sftp:") {
            let p4 = token.split(separator: ":", maxSplits: 3, omittingEmptySubsequences: false)
            if p4.count == 4, p4[2].isEmpty || (p4[2].count == 3 && p4[2].allSatisfy(\.isNumber)) {
                raw = String(p4[3])
            } else {
                let p3 = token.split(separator: ":", maxSplits: 2)
                guard p3.count == 3 else { return nil }
                raw = String(p3[2])
            }
        } else {
            let p3 = token.split(separator: ":", maxSplits: 2)
            guard p3.count == 3 else { return nil }
            raw = String(p3[2])
        }
        if raw.count >= 14, raw.prefix(14).allSatisfy(\.isNumber) {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = TimeZone(secondsFromGMT: 0)
            f.dateFormat = "yyyyMMddHHmmss"
            if let d = f.date(from: String(raw.prefix(14))) { return StampDate(date: d, tolerance: 2) }
        }
        if token.hasPrefix("sftp:"), !raw.isEmpty, raw.count <= 13, raw.allSatisfy(\.isNumber),
           let epoch = TimeInterval(raw), epoch > 0 {
            return StampDate(date: Date(timeIntervalSince1970: epoch), tolerance: 2)
        }
        let tokens = raw.split(whereSeparator: { $0 == " " || $0 == "-" })
        if tokens.count == 3 {
            let joined = tokens.joined(separator: " ")
            let now = Date()
            let year = Calendar(identifier: .gregorian).component(.year, from: now)
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = TimeZone.current
            if tokens[2].contains(":") {
                f.dateFormat = "yyyy MMM d HH:mm"
                if var d = f.date(from: "\(year) \(joined)") {
                    if d.timeIntervalSince(now) > 48 * 3600 {
                        d = f.date(from: "\(year - 1) \(joined)") ?? d
                    }
                    return StampDate(date: d, tolerance: 60)
                }
            } else {
                f.dateFormat = "MMM d yyyy"
                if let d = f.date(from: joined) { return StampDate(date: d, tolerance: 86400) }
            }
        }
        return nil
    }
    if token.hasPrefix("cloud:") || token.hasPrefix("drive:") {
        let parts = token.split(separator: ":", maxSplits: 2)
        guard parts.count == 3 else { return nil }
        let rest = String(parts[2])
        if let d = parseISO8601Date(rest) { return StampDate(date: d, tolerance: 2) }
        if let z = rest.firstIndex(of: "Z"), let d = parseISO8601Date(String(rest[...z])) {
            return StampDate(date: d, tolerance: 2)
        }
        return nil
    }
    if token.hasPrefix("dav:") {
        let parts = token.split(separator: ":", maxSplits: 2)
        guard parts.count == 3 else { return nil }
        let raw = String(parts[2].split(separator: "|", maxSplits: 1).first ?? parts[2])
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        if let d = f.date(from: raw) { return StampDate(date: d, tolerance: 2) }
    }
    return nil
}
