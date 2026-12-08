import Foundation

/// Bluetooth LE carries small packets (often 180 to 500 bytes), so each wire message is cut into chunks.
/// Chunk layout: sequence (2 bytes), index (2 bytes), count (2 bytes), then payload. Big-endian.
public enum Framing {
    public static let headerSize = 6
    public static let maxChunksPerMessage = 2_048

    public static func chunks(for payload: Data, sequence: UInt16, maxChunkSize: Int) -> [Data] {
        let room = max(1, maxChunkSize - headerSize)
        let count = max(1, (payload.count + room - 1) / room)
        precondition(count <= maxChunksPerMessage, "wire message too large")
        var result: [Data] = []
        result.reserveCapacity(count)
        for index in 0..<count {
            let start = index * room
            let end = min(payload.count, start + room)
            var chunk = Data(capacity: headerSize + (end - start))
            for value in [sequence, UInt16(index), UInt16(count)] {
                chunk.append(UInt8(value >> 8))
                chunk.append(UInt8(value & 0xff))
            }
            if start < end { chunk.append(payload.subdata(in: start..<end)) }
            result.append(chunk)
        }
        return result
    }
}

/// Puts chunks back together. Tolerates repeats and chunks out of order, and bounds memory use,
/// because the other side is not trusted.
public struct Reassembler: Sendable {
    private struct Partial: Sendable {
        var count: Int
        var parts: [Int: Data] = [:]
        var bytes = 0
    }

    private var partials: [UInt16: Partial] = [:]
    private var order: [UInt16] = []
    private let maxPartials: Int
    private let maxMessageBytes: Int

    public init(maxPartials: Int = 8, maxMessageBytes: Int = 256 * 1_024) {
        self.maxPartials = maxPartials
        self.maxMessageBytes = maxMessageBytes
    }

    /// Returns a complete wire message when its last missing chunk arrives.
    public mutating func add(_ chunk: Data) -> Data? {
        guard chunk.count >= Framing.headerSize else { return nil }
        let bytes = [UInt8](chunk.prefix(Framing.headerSize))
        let sequence = UInt16(bytes[0]) << 8 | UInt16(bytes[1])
        let index = Int(UInt16(bytes[2]) << 8 | UInt16(bytes[3]))
        let count = Int(UInt16(bytes[4]) << 8 | UInt16(bytes[5]))
        guard count >= 1, count <= Framing.maxChunksPerMessage, index < count else { return nil }
        let payload = chunk.dropFirst(Framing.headerSize)

        var partial = partials[sequence] ?? Partial(count: count)
        guard partial.count == count else {
            // Same sequence number, different shape: drop the stale one and start again.
            partials[sequence] = nil
            order.removeAll { $0 == sequence }
            return add(chunk)
        }
        if partials[sequence] == nil {
            order.append(sequence)
            if order.count > maxPartials, let oldest = order.first {
                order.removeFirst()
                partials[oldest] = nil
            }
        }
        if partial.parts[index] == nil {
            partial.parts[index] = Data(payload)
            partial.bytes += payload.count
        }
        guard partial.bytes <= maxMessageBytes else {
            partials[sequence] = nil
            order.removeAll { $0 == sequence }
            return nil
        }
        guard partial.parts.count == count else {
            partials[sequence] = partial
            return nil
        }
        partials[sequence] = nil
        order.removeAll { $0 == sequence }
        var whole = Data(capacity: partial.bytes)
        for part in 0..<count { whole.append(partial.parts[part]!) }
        return whole
    }
}
