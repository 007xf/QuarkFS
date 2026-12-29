import Foundation

/// Only the in-memory, flat Cookie header is merged. Work in bytes: cookie
/// names are case-sensitive HTTP tokens and values are not Unicode text.
/// Deliberate limits to engine parity: a numeric local zone abbreviation (e.g. +08)
/// is treated as a label, stored names are trimmed of ASCII whitespace only, and a
/// combined-header fragment not starting with name= remains with the previous cookie.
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
        // Space runs, one-digit hours, fractional seconds and pre-1582 dates
        // may differ from the engine on noncanonical input.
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
        let numericName = zone.first == 43 || zone.first == 45
        let gmtName = zone.starts(with: "GMT".utf8) && zone.count > 3
        if numericName || gmtName {
            // The signed hours are a zone name, not an adjustment to the instant.
            let signed = gmtName ? zone.dropFirst(3) : zone
            guard signed.count >= 2, signed.first == 43 || signed.first == 45 else { return nil }
            var hours = 0
            for digit in signed.dropFirst() {
                guard (48...57).contains(digit) else { return nil }
                hours = hours * 10 + Int(digit - 48)
                guard hours <= 23 else { return nil }
            }
        } else {
            if zone.starts(with: "UTC".utf8), !zone.elementsEqual("UTC".utf8) { return nil }
            let upper = zone.allSatisfy { (65...90).contains($0) }
            guard (upper && (zone.count == 3 || ((4...5).contains(zone.count) && zone.last == 84))) ||
                    zone.elementsEqual("WITA".utf8) || zone.elementsEqual("ChST".utf8) || zone.elementsEqual("MeST".utf8) else { return nil }
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let parts = DateComponents(year: y, month: m+1, day: d, hour: h, minute: min, second: s)
        guard let date = calendar.date(from: parts) else { return nil }
        let actual = calendar.dateComponents([.year,.month,.day,.hour,.minute,.second], from: date)
        guard actual.year == y, actual.month == m+1, actual.day == d, actual.hour == h,
              actual.minute == min, actual.second == s else { return nil }
        // Only a plain abbreviation of the machine's own zone uses its local offset.
        if !numericName, !gmtName, let abbreviation = TimeZone.current.abbreviation(for:date), zone.elementsEqual(abbreviation.utf8) {
            return date.addingTimeInterval(TimeInterval(-TimeZone.current.secondsFromGMT(for:date)))
        }
        return date
    }

    /// One item of a flat header, as it is written there.
    struct Item { let name: String, pair: String }

    private static func split(_ flat: String) -> [[UInt8]] {
        Array(flat.utf8).split(separator: 59).map(trimmed).filter { !$0.isEmpty }.map(Array.init)
    }
    private static func joined(_ entries: [[UInt8]]) -> String {
        entries.map { String(decoding: $0, as: UTF8.self) }.joined(separator: "; ")
    }
    /// Puts the replacement where the first item of that name is. Nil removes them all.
    private static func set(_ name: Bytes, to replacement: [UInt8]?, in entries: inout [[UInt8]]) {
        var next = replacement
        entries = entries.compactMap { old in
            guard let (n, _) = pair(old[...]), trimmed(n).elementsEqual(name) else { return old }
            defer { next = nil }
            return next
        }
        if let next { entries.append(next) }
    }

    /// The items of `new` that have a value and are not the same in `old`.
    static func changes(from old: String, to new: String) -> [Item] {
        let known = Set(split(old))
        return split(new).compactMap { entry in
            guard !known.contains(entry), let (rawName, value) = pair(entry[...]) else { return nil }
            let name = trimmed(rawName)
            guard !name.isEmpty, !value.isEmpty, !value.elementsEqual([34, 34]) else { return nil }
            return Item(name: String(decoding: name, as: UTF8.self), pair: String(decoding: entry, as: UTF8.self))
        }
    }
    /// Takes over the items unchanged.
    static func setting(_ items: [Item], in flat: String) -> String {
        var entries = split(flat)
        for item in items { set(Array(item.name.utf8)[...], to: Array(item.pair.utf8), in: &entries) }
        return joined(entries)
    }

    static func merge(_ input: String, headers: [String], now: Date) -> String {
        var entries = split(input)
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
                set(name, to: remove ? nil : replacement, in: &entries)
            }
        }
        return joined(entries)
    }
}
