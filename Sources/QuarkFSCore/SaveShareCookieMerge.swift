import Foundation

/// Only the in-memory, flat Cookie header is merged. Work in bytes: cookie
/// names are case-sensitive HTTP tokens and values are not Unicode text.
enum SaveShareCookieMerge {
    private typealias Bytes = ArraySlice<UInt8>
    private static func whitespace(_ c: UInt8) -> Bool { c == 32 || c == 9 || c == 13 || c == 10 }
    private static func trimmed(_ value: Bytes) -> Bytes {
        var v = value
        while let b = v.first, whitespace(b) { v = v.dropFirst() }
        while let b = v.last, whitespace(b) { v = v.dropLast() }
        return v
    }
    private static func token(_ c: UInt8) -> Bool {
        switch c {
        case 48...57, 65...90, 97...122, 33,35,36,37,38,39,42,43,45,46,94,95,96,124,126: return true
        default: return false
        }
    }
    private static func validValue(_ c: UInt8) -> Bool {
        (32...126).contains(c) && c != 34 && c != 59 && c != 92
    }
    private static func records(_ bytes: [UInt8]) -> [Bytes] {
        var output: [Bytes] = [], start = 0
        for i in bytes.indices where bytes[i] == 44 {
            var j = i + 1
            while j < bytes.count && whitespace(bytes[j]) { j += 1 }
            let first = j
            while j < bytes.count && token(bytes[j]) { j += 1 }
            let tokenEnd = j
            while j < bytes.count && whitespace(bytes[j]) { j += 1 }
            if tokenEnd > first, j < bytes.count, bytes[j] == 61 {
                output.append(trimmed(bytes[start..<i])); start = i + 1
            }
        }
        output.append(trimmed(bytes[start..<bytes.count]))
        return output
    }
    private static func pair(_ b: Bytes) -> (Bytes, Bytes)? {
        guard let i = b.firstIndex(of: 61) else { return nil }
        return (b[..<i], b[(i + 1)...])
    }
    private static func asciiFold(_ byte: UInt8) -> UInt8 {
        (65...90).contains(byte) ? byte + 32 : byte
    }
    private static func matches(_ bytes: Bytes, _ name: String) -> Bool {
        bytes.elementsEqual(name.utf8, by: { asciiFold($0) == $1 })
    }
    private static func expiration(_ val: Bytes) -> Date? {
        // DateFormatter accepts missing spaces and truncated years even with
        // isLenient=false. Match the two layouts before interpreting fields.
        // Space runs, one-digit hours, fractional seconds, three-digit GMT offsets
        // and pre-1582 dates may differ from the engine on noncanonical input.
        guard val.count >= 29 else { return nil }
        let v = Array(val)
        guard v[3] == 44, v[4] == 32, v[7] == v[11], v[7] == 32 || v[7] == 45,
              v[16] == 32, v[19] == 58, v[22] == 58, v[25] == 32,
              ["mon","tue","wed","thu","fri","sat","sun"].contains(where: { matches(v[0..<3], $0) }) else { return nil }
        func number(_ r: Range<Int>) -> Int? {
            guard v[r].allSatisfy({ (48...57).contains($0) }) else { return nil }
            return v[r].reduce(0) { $0 * 10 + Int($1 - 48) }
        }
        let months = ["jan","feb","mar","apr","may","jun","jul","aug","sep","oct","nov","dec"]
        guard let m = months.firstIndex(where: { matches(v[8..<11], $0) }),
              let d = number(5..<7), let y = number(12..<16), let h = number(17..<19),
              let min = number(20..<22), let s = number(23..<25),
              (1...31).contains(d), y > 0, h < 24, min < 60, s < 60 else { return nil }
        let zone = v[26...]
        let off: Int
        let numericName = zone.first == 43 || zone.first == 45
        if numericName {
            // Go treats a signed number in the MST layout as a zone name, not an offset.
            var hours = 0
            for digit in zone.dropFirst() {
                guard (48...57).contains(digit) else { return nil }
                hours = hours * 10 + Int(digit - 48)
                guard hours <= 23 else { return nil }
            }
            off = 0
        } else if zone.starts(with: "GMT".utf8), zone.count > 3 {
            let rest = zone.dropFirst(3)
            guard let sign = rest.first, sign == 43 || sign == 45, (2...3).contains(rest.count),
                  rest.dropFirst().allSatisfy({ (48...57).contains($0) }),
                  let hours = Int(String(decoding: rest.dropFirst(), as: UTF8.self)), hours <= 23 else { return nil }
            off = (sign == 45 ? -1 : 1) * hours * 3600
        } else {
            let upper = zone.allSatisfy { (65...90).contains($0) }
            guard (upper && (zone.count == 3 || ((4...5).contains(zone.count) && zone.last == 84))) ||
                    zone.elementsEqual("WITA".utf8) || zone.elementsEqual("ChST".utf8) || zone.elementsEqual("MeST".utf8) else { return nil }
            // As in Go, an unrecognised abbreviation has a zero offset. For
            // the machine's own abbreviation use only its offset on this date.
            off = 0
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let parts = DateComponents(year: y, month: m+1, day: d, hour: h, minute: min, second: s)
        guard let date = calendar.date(from: parts) else { return nil }
        let actual = calendar.dateComponents([.year,.month,.day,.hour,.minute,.second], from: date)
        guard actual.year == y, actual.month == m+1, actual.day == d, actual.hour == h,
              actual.minute == min, actual.second == s else { return nil }
        if !numericName, off == 0, let abbreviation = TimeZone.current.abbreviation(for:date), zone.elementsEqual(abbreviation.utf8) {
            return date.addingTimeInterval(TimeInterval(-TimeZone.current.secondsFromGMT(for:date)))
        }
        return date.addingTimeInterval(TimeInterval(-off))
    }

    static func merge(_ input: String, headers: [String], now: Date) -> String {
        var entries = Array(input.utf8).split(separator: 59).map(trimmed).filter { !$0.isEmpty }.map(Array.init)
        for header in headers {
            for record in records(Array(header.utf8)) {
                let attributes = record.split(separator: 59, omittingEmptySubsequences: false)
                guard let first = attributes.first, let (rawName, rawValue) = pair(trimmed(first)) else { continue }
                let name = trimmed(rawName)
                guard !name.isEmpty, name.allSatisfy(token) else { continue }
                let quoted = rawValue.count >= 2 && rawValue.first == 34 && rawValue.last == 34
                let value = quoted ? rawValue.dropFirst().dropLast() : rawValue
                guard value.allSatisfy(validValue) else { continue }
                var maxAge: Int?, expires: Date?
                for attribute in attributes.dropFirst() {
                    let field = trimmed(attribute)
                    let (key, val) = pair(field) ?? (field, field.suffix(0))
                    guard val.allSatisfy(validValue) else { continue }
                    if matches(key, "max-age"), let age = Int(String(decoding: val, as: UTF8.self)),
                       age == 0 || val.first != 48 { maxAge = age }
                    if matches(key, "expires") { expires = expiration(val) }
                }
                let remove = maxAge.map { $0 <= 0 } == true || expires.map { $0 < now } == true
                let wrap = quoted || value.contains(32) || value.contains(44)
                var replacement = Array(name) + [61]
                if wrap { replacement.append(34) }
                replacement.append(contentsOf: value)
                if wrap { replacement.append(34) }
                var replaced = false
                entries = entries.compactMap { old in
                    guard let (n, _) = pair(old[...]), trimmed(n).elementsEqual(name) else { return old }
                    guard !remove && !replaced else { return nil }
                    replaced = true; return replacement
                }
                if !remove && !replaced { entries.append(replacement) }
            }
        }
        return entries.map { String(decoding: $0, as: UTF8.self) }.joined(separator: "; ")
    }
}
