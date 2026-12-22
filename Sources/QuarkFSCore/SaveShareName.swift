import Foundation

/// HTML and filename transformations used by the pinned read-only engine. Never
/// normalize Unicode: composed and decomposed names can name different files.
public enum SaveShareName {
    public static let legacyEntities: [String: UInt32] = [
        "AElig": 198, "AMP": 38, "Aacute": 193, "Acirc": 194, "Agrave": 192, "Aring": 197,
        "Atilde": 195, "Auml": 196, "COPY": 169, "Ccedil": 199, "ETH": 208, "Eacute": 201,
        "Ecirc": 202, "Egrave": 200, "Euml": 203, "GT": 62, "Iacute": 205, "Icirc": 206,
        "Igrave": 204, "Iuml": 207, "LT": 60, "Ntilde": 209, "Oacute": 211, "Ocirc": 212,
        "Ograve": 210, "Oslash": 216, "Otilde": 213, "Ouml": 214, "QUOT": 34, "REG": 174,
        "THORN": 222, "Uacute": 218, "Ucirc": 219, "Ugrave": 217, "Uuml": 220, "Yacute": 221,
        "aacute": 225, "acirc": 226, "acute": 180, "aelig": 230, "agrave": 224, "amp": 38,
        "aring": 229, "atilde": 227, "auml": 228, "brvbar": 166, "ccedil": 231, "cedil": 184,
        "cent": 162, "copy": 169, "curren": 164, "deg": 176, "divide": 247, "eacute": 233,
        "ecirc": 234, "egrave": 232, "eth": 240, "euml": 235, "frac12": 189, "frac14": 188,
        "frac34": 190, "gt": 62, "iacute": 237, "icirc": 238, "iexcl": 161, "igrave": 236,
        "iquest": 191, "iuml": 239, "laquo": 171, "lt": 60, "macr": 175, "micro": 181,
        "middot": 183, "nbsp": 160, "not": 172, "ntilde": 241, "oacute": 243, "ocirc": 244,
        "ograve": 242, "ordf": 170, "ordm": 186, "oslash": 248, "otilde": 245, "ouml": 246,
        "para": 182, "plusmn": 177, "pound": 163, "quot": 34, "raquo": 187, "reg": 174,
        "sect": 167, "shy": 173, "sup1": 185, "sup2": 178, "sup3": 179, "szlig": 223,
        "thorn": 254, "times": 215, "uacute": 250, "ucirc": 251, "ugrave": 249, "uml": 168,
        "uuml": 252, "yacute": 253, "yen": 165, "yuml": 255,
    ]
    private static let c1: [UInt32] = [
        0x20AC,0x81,0x201A,0x192,0x201E,0x2026,0x2020,0x2021,0x2C6,0x2030,0x160,0x2039,0x152,0x8D,0x17D,0x8F,
        0x90,0x2018,0x2019,0x201C,0x201D,0x2022,0x2013,0x2014,0x2DC,0x2122,0x161,0x203A,0x153,0x9D,0x17E,0x178
    ]
    private static func digit(_ c: UInt32) -> Int32? {
        switch c {
        case 48...57: return Int32(c-48)
        case 65...70: return Int32(c-55)
        case 97...102: return Int32(c-87)
        default: return nil
        }
    }
    private static func alphaNum(_ c: UInt32) -> Bool {
        (48...57).contains(c) || (65...90).contains(c) || (97...122).contains(c)
    }
    private static func html(_ raw: String) -> [UInt32]? {
        let a = raw.unicodeScalars.map(\.value)
        var out: [UInt32] = [], i = 0
        while i < a.count {
            guard a[i] == 38, i+1 < a.count else { out.append(a[i]); i += 1; continue }
            if a[i+1] == 35 {
                var j = i+2
                let hex = j < a.count && (a[j] == 120 || a[j] == 88)
                if hex { j += 1 }
                var value: Int32 = 0
                while j < a.count, let d = digit(a[j]), hex || d < 10 {
                    value = value &* (hex ? 16 : 10) &+ d
                    j += 1
                }
                if j < a.count && a[j] == 59 { j += 1 }
                if j-i <= 3 { out.append(contentsOf: a[i..<j]) }
                else if (0x80...0x9F).contains(value) { out.append(c1[Int(value)-0x80]) }
                else if value <= 0 || value > 0x10FFFF || (0xD800...0xDFFF).contains(value) { out.append(0xFFFD) }
                else { out.append(UInt32(value)) }
                i = j; continue
            }
            var j = i+1
            while j < a.count && alphaNum(a[j]) { j += 1 }
            guard j > i+1 else { out.append(38); i += 1; continue }
            let semi = j < a.count && a[j] == 59
            var found: (Int, UInt32)?
            let maxCount = min(j-i-1, 6)
            if maxCount >= 2 {
                for n in stride(from: maxCount, through: 2, by: -1) {
                    let key = String(decoding: a[i+1..<i+1+n].map { UInt8($0) }, as: UTF8.self)
                    if let value = legacyEntities[key] { found = (n, value); break }
                }
            }
            if semi {
                guard let (n, value) = found, n == j-i-1 else { return nil }
                out.append(value); i = j+1
            } else if let (n, value) = found {
                out.append(value); i += n+1
            } else { out.append(contentsOf: a[i..<j]); i = j }
        }
        return out
    }

    private static let quote: UInt32 = 0x201B, dot: UInt32 = 0xFF0E, edgeSpace: UInt32 = 0x2420
    private static let wide: Set<UInt32> = [0xFF0A,0xFF1C,0xFF1E,0xFF1F,0xFF1A,0xFF5C,0xFF02,0xFF0F,0xFF3C]
    private static func fromBackend(_ c: UInt32) -> UInt32? {
        if (0x2400...0x241F).contains(c) { return c - 0x2400 }
        if c == 0x2421 { return 127 }
        return wide.contains(c) ? c - 0xFEE0 : nil
    }
    private static func bytes(_ c: UInt32) -> [UInt8] { Array(String(Unicode.Scalar(c)!).utf8) }
    private static func decoded(_ s: [UInt32]) -> [UInt8] {
        if s == [dot] { return [46] }
        if s == [dot,dot] { return [46,46] }
        if s == [quote,dot] { return bytes(dot) }
        if s == [quote,dot,quote,dot] { return bytes(dot)+bytes(dot) }
        var i = 0, end = s.count
        var out: [UInt8] = [], suffix: [UInt8] = []
        if i < end {
            let quoted = s[i] == quote
            let n = i + (quoted ? 1 : 0)
            if n < end, s[n] == edgeSpace || s[n] == 0xFF5E {
                out += bytes(quoted ? s[n] : (s[n] == edgeSpace ? 32 : 126)); i = n+1
            }
        }
        if i < end, s[end-1] == edgeSpace || s[end-1] == dot {
            let c = s[end-1]
            if end-i >= 2 && s[end-2] == quote { suffix = bytes(c); end -= 2 }
            else { suffix = [c == edgeSpace ? 32 : 46]; end -= 1 }
        }
        while i < end {
            let c = s[i]
            if c == quote, i+1 < end {
                let n = s[i+1]
                if n == quote || fromBackend(n) != nil { out += bytes(n); i += 2; continue }
                if i+2 < end, let a = digit(n), let b = digit(s[i+2]) {
                    out.append(UInt8(a*16+b)); i += 3; continue
                }
            }
            out += bytes(fromBackend(c) ?? c); i += 1
        }
        return out+suffix
    }

    public static func decodeFileName(_ raw: String) -> String? {
        guard let source = html(raw) else { return nil }
        let octets = decoded(source)
        let s = String(decoding: octets, as: UTF8.self)
        // Native decoding preserves an initial U+FEFF. Invalid raw bytes would
        // produce replacement characters, so require an exact byte round trip.
        guard s.utf8.elementsEqual(octets) else { return nil }
        let a = s.unicodeScalars.map(\.value)
        switch a {
        case [46]: return "．"
        case [46,46]: return "．．"
        case [dot]: return "‛．"
        case [dot,dot]: return "‛．‛．"
        default: break
        }
        var result = String.UnicodeScalarView()
        for c in a {
            if c <= 31 { result.append(Unicode.Scalar(0x2400+c)!); continue }
            if c == 127 { result.append("␡"); continue }
            if c == 47 { result.append("／"); continue }
            if (0x2400...0x241F).contains(c) || c == 0x2421 || c == quote || c == 0xFF0F { result.append("‛") }
            result.append(Unicode.Scalar(c)!)
        }
        return String(result)
    }

    /// The same text for all names that some system may take for the same, in
    /// any case and any Unicode form (strings are compared without regard to that).
    /// The first step is for the capital ß, which would only become a small one.
    static func loose(_ name: String) -> String { name.precomposedStringWithCanonicalMapping.lowercased().uppercased().lowercased() }

    /// The form in which the engine sends a name, and reads it back as the same or as an equal one.
    package static func encodeFileName(_ name: String) -> String {
        var s = standard(name.unicodeScalars.map(\.value))[...]
        switch Array(s) {
        case [46]: return text([dot])
        case [46,46]: return text([dot,dot])
        case [dot]: return text([quote,dot])
        case [dot,dot]: return text([quote,dot,quote,dot])
        default: break
        }
        var start = [UInt32](), end = [UInt32]()
        switch s.first {
        case 32: start = [edgeSpace]
        case 126: start = [0xFF5E]
        case let c? where c == edgeSpace || c == 0xFF5E: start = [quote,c]
        default: break
        }
        if !start.isEmpty { s.removeFirst() }
        switch s.last {
        case 32: end = [edgeSpace]
        case 46: end = [dot]
        case let c? where c == edgeSpace || c == dot: end = [quote,c]
        default: break
        }
        if !end.isEmpty { s.removeLast() }
        let middle = s.flatMap { c -> [UInt32] in
            if c == quote || fromBackend(c) != nil { return [quote,c] }
            if c <= 31 { return [c+0x2400] }
            if c == 127 { return [0x2421] }
            return [wide.contains(c+0xFEE0) ? c+0xFEE0 : c]
        }
        // Also if a combining mark follows, which makes one character of both.
        return text(start+middle+end).replacingOccurrences(of: "&", with: "&amp;", options: .literal)
            .replacingOccurrences(of: "'", with: "&#39;", options: .literal)
    }
    private static func text(_ s: [UInt32]) -> String {
        var view = String.UnicodeScalarView()
        view.append(contentsOf: s.compactMap(Unicode.Scalar.init))
        return String(view)
    }
    /// What a name in the form that `decodeFileName` returns stands for.
    private static func standard(_ s: [UInt32]) -> [UInt32] {
        switch s {
        case [dot]: return [46]
        case [dot,dot]: return [46,46]
        case [quote,dot]: return [dot]
        case [quote,dot,quote,dot]: return [dot,dot]
        default: break
        }
        func own(_ c: UInt32) -> UInt32? {
            (0x2400...0x241F).contains(c) ? c-0x2400 : c == 0x2421 ? 127 : c == 0xFF0F ? 47 : nil
        }
        var out = [UInt32](), i = 0
        while i < s.count {
            if s[i] == quote, i+1 < s.count, s[i+1] == quote || own(s[i+1]) != nil { out.append(s[i+1]); i += 2; continue }
            out.append(own(s[i]) ?? s[i]); i += 1
        }
        return out
    }

    public static func isPathSegment(_ s: String) -> Bool {
        let bytes = Array(s.utf8)
        guard !bytes.isEmpty, bytes.count <= 2048, bytes != [46], bytes != [46,46],
              !bytes.contains(47), !bytes.contains(92) else { return false }
        for c in s.unicodeScalars where c.properties.generalCategory == .control || c.properties.generalCategory == .format { return false }
        for i in bytes.indices where bytes[i] == 37 && i+2 < bytes.count {
            if let a = digit(UInt32(bytes[i+1])), let b = digit(UInt32(bytes[i+2])),
               [0, 0x2E, 0x2F, 0x5C, 0x25].contains(Int(a*16+b)) { return false }
        }
        return true
    }
}
