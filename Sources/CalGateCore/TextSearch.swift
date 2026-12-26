import Foundation

/// Looks for a text without regard to case. One huge note can take half a minute, so a long text is searched in parts, with
/// a look at the clock before each.
struct TextSearch {
    static let part = 64_000
    /// How much of a part the next one repeats, so that nothing is missed between them. Far more than the longest text to
    /// search for takes.
    static let overlap = 4_000

    let text: String

    /// Nil when the time is over before it is certain that none of `values` has the text.
    func isIn(_ values: [String?], within time: Duration) -> Bool? {
        let end = ContinuousClock.now + time
        for value in values.compactMap({ $0 }) {
            var rest = value[...]
            while true {
                guard .now < end else { return nil }
                guard rest.utf8.count > Self.part else {
                    if rest.localizedCaseInsensitiveContains(text) { return true }
                    break
                }
                if rest[..<Self.cut(rest, Self.part)].localizedCaseInsensitiveContains(text) { return true }
                rest = rest[Self.cut(rest, Self.part - Self.overlap)...]
            }
        }
        return false
    }

    /// The first place from `offset` on where no accent is separated from its letter and no emoji from its skin tone or from
    /// the next one it is joined with, nor a Korean letter from its syllable. Endless accents are cut all the same.
    private static func cut(_ value: Substring, _ offset: Int) -> String.Index {
        let bytes = value.utf8, scalars = value.unicodeScalars
        var at = bytes.index(bytes.startIndex, offsetBy: offset)
        while at < bytes.endIndex, bytes[at] & 0xC0 == 0x80 { bytes.formIndex(after: &at) }
        for _ in 0..<100 where at < scalars.endIndex {
            let next = scalars[at]
            guard next.properties.isGraphemeExtend || next.properties.isEmojiModifier || next == "\u{200D}" || next == "\n"
                || ("\u{1160}"..."\u{11FF}").contains(next)
                || at > scalars.startIndex && scalars[scalars.index(before: at)] == "\u{200D}" else { break }
            scalars.formIndex(after: &at)
        }
        return at
    }
}
