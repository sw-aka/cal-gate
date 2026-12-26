import Foundation

/// Makes text from agents and calendars show everything it contains. Without this, invisible characters, reversed
/// writing direction or a long run of spaces could hide part of a request from the person approving it.
public enum VisibleText {
    /// `lines` keeps line breaks and tabs (for notes); otherwise they are shown as marks too.
    public static func show(_ text: String, lines: Bool = false) -> String {
        var out = ""
        var blank = "" // the current run of spaces and line breaks
        func flush() {
            guard !blank.isEmpty else { return }
            let runs = blank.components(separatedBy: "\n").map { $0.unicodeScalars.count > 8 ? " ⟨\($0.unicodeScalars.count) spaces⟩ " : $0 }
            out += runs.count > 4 ? "\n⟨\(runs.count - 1) line breaks⟩\n" + runs[runs.count - 1] : runs.joined(separator: "\n")
            blank = ""
        }
        var mark = "" // the hidden character last seen, and how often in a row
        var repeats = 0
        func flushMark() {
            let name = "⟨\(mark)⟩"
            if repeats > 3 { out += names.values.contains(mark) ? "⟨\(repeats) \(mark)s⟩" : "⟨\(mark), \(repeats) times⟩" }
            else { out += String(repeating: name, count: repeats) }
            repeats = 0
        }
        var previous: Unicode.Scalar?
        var marks = 0
        let scalars = Array(text.replacingOccurrences(of: "\r\n", with: "\n").unicodeScalars)
        for (index, scalar) in scalars.enumerated() {
            defer { previous = scalar }
            if (lines && (scalar == "\n" || scalar == "\t")) || scalar.properties.generalCategory == .spaceSeparator {
                flushMark()
                blank.unicodeScalars.append(scalar)
                continue
            }
            flush()
            // A few accents belong to a letter; a pile of them covers the text around it.
            marks = [.nonspacingMark, .enclosingMark].contains(scalar.properties.generalCategory) ? marks + 1 : 0
            if marks > 4 || hidden(scalar, after: previous, before: index + 1 < scalars.count ? scalars[index + 1] : nil) {
                let name = names[scalar.value] ?? "U+" + String(format: "%04X", scalar.value)
                if name != mark { flushMark() }
                mark = name
                repeats += 1
            } else {
                flushMark()
                out.unicodeScalars.append(scalar)
            }
        }
        flushMark()
        flush()
        return out
    }

    /// `show` cut to a length that fits a line, with "…" where text is missing. One character can hold endless
    /// joined ones, so scalars count.
    public static func short(_ text: String, _ limit: Int = 80) -> String {
        let shown = show(text)
        guard shown.unicodeScalars.count > limit else { return shown }
        var out = "", length = 0
        for character in shown {
            length += character.unicodeScalars.count
            if length >= limit { break }
            out.append(character)
        }
        return out + "…"
    }

    /// True when `show` would display something other than the plain text.
    public static func hides(_ text: String, lines: Bool = false) -> Bool { show(text, lines: lines) != text.replacingOccurrences(of: "\r\n", with: "\n") }

    private static let names: [UInt32: String] = [0x0A: "line break", 0x0D: "line break", 0x09: "tab"]

    /// Arabic and the scripts of India and Sri Lanka.
    private static func joins(_ scalar: Unicode.Scalar?) -> Bool {
        scalar.map { (0x0620...0x0DFF).contains($0.value) && ($0.properties.isAlphabetic || $0.properties.generalCategory == .nonspacingMark) } ?? false
    }

    /// Digits, # and * count as emoji for Unicode, but only a keycap (U+20E3) makes them one.
    private static func emoji(_ scalar: Unicode.Scalar?) -> Bool { scalar.map { $0.properties.isEmoji && $0.value > 0x7F } ?? false }

    private static func hidden(_ scalar: Unicode.Scalar, after previous: Unicode.Scalar?, before next: Unicode.Scalar?) -> Bool {
        switch scalar.value {
        // Persian, Hindi, Sinhala and others spell with one joiner between two letters.
        case 0x200C where joins(previous) && joins(next), 0x200D where joins(previous) && joins(next): return false
        // Variants of Han characters, as in some Japanese names.
        case 0xE0100...0xE01EF: return !(previous.map { (0x3400...0x9FFF).contains($0.value) || (0xF900...0xFAFF).contains($0.value) || (0x20000...0x3FFFF).contains($0.value) } ?? false)
        // Emoji are built with joiners and variation selectors.
        case 0xFE0E, 0xFE0F: return !(emoji(previous) || (previous?.properties.isEmoji == true && next?.value == 0x20E3))
        case 0x200D: return !(previous.map { emoji($0) || $0.value == 0xFE0F || $0.properties.isEmojiModifier } ?? false)
        // Blank letters: Hangul fillers, the braille blank and the null notehead.
        case 0x115F, 0x1160, 0x3164, 0xFFA0, 0x2800, 0x1D159: return true
        default: break
        }
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .unassigned, .surrogate: return true
        default: return scalar.properties.isDefaultIgnorableCodePoint
        }
    }
}
