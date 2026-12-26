import Foundation

/// Splits a stream into lines. Each byte is looked at once, however small the pieces are in which a long line arrives.
public struct LineBuffer {
    /// The start of a line whose end has not arrived.
    public private(set) var rest = Data()

    public init() {}

    /// The lines that `chunk` completes, without their line breaks.
    public mutating func add(_ chunk: Data) -> [Data] {
        var lines: [Data] = []
        var start = chunk.startIndex
        while let end = chunk[start...].firstIndex(of: 0x0A) {
            rest.append(chunk[start..<end])
            lines.append(rest)
            rest = Data()
            start = end + 1
        }
        rest.append(chunk[start...])
        return lines
    }
}
