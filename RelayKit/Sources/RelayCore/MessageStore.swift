import Foundation

/// What the device knows about one message.
public struct StoredMessage: Codable, Sendable, Identifiable, Equatable {
    public enum Origin: String, Codable, Sendable { case local, remote }

    public var message: RelayMessage
    public var origin: Origin
    /// Hops the message had taken when it reached this device (0 for our own).
    public var hops: Int
    public var storedAtMillis: Int64
    /// Keys (hex) of the peers that confirmed they hold this message.
    public var deliveredTo: Set<String>
    /// When the feed server confirmed it holds this post. Nil while it is still waiting.
    public var publishedAtMillis: Int64?
    /// Name of a nearby phone that said it published this post. Shown to the user, never trusted:
    /// this phone still confirms with the server itself.
    public var publishReportedBy: String?

    public var isPublished: Bool { publishedAtMillis != nil }

    public var id: UUID { message.id }
}

public enum IngestResult: Sendable, Equatable {
    case stored
    case duplicate
    case rejected(String)
}

/// On-device store. Every change is written to disk before the call returns,
/// so a message that was accepted survives the app being killed.
public actor MessageStore {
    public struct Limits: Sendable {
        /// A message is passed on for this long after it was written.
        public var relayWindow: TimeInterval = 24 * 60 * 60
        /// A message is not passed on once it has taken this many hops.
        public var maxHops = 5
        public var maxMessages = 2_000
        public init() {}
    }

    private var records: [UUID: StoredMessage] = [:]
    private let fileURL: URL?
    private let limits: Limits
    private let now: @Sendable () -> Date

    /// `fileURL == nil` keeps everything in memory (tests).
    public init(fileURL: URL?, limits: Limits = Limits(), now: @escaping @Sendable () -> Date = { Date() }) {
        self.fileURL = fileURL
        self.limits = limits
        self.now = now
        if let fileURL, let data = try? Data(contentsOf: fileURL),
           let saved = try? JSONDecoder().decode([StoredMessage].self, from: data) {
            for record in saved { records[record.id] = record }
        }
    }

    private func nowMillis() -> Int64 { Int64((now().timeIntervalSince1970 * 1_000).rounded()) }

    private func save() {
        guard let fileURL else { return }
        let sorted = records.values.sorted { $0.storedAtMillis < $1.storedAtMillis }
        guard let data = try? JSONEncoder().encode(sorted) else { return }
        try? FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: [.atomic])
    }

    /// Store a message written on this device.
    public func insertLocal(_ message: RelayMessage) {
        guard records[message.id] == nil else { return }
        records[message.id] = StoredMessage(
            message: message, origin: .local, hops: 0, storedAtMillis: nowMillis(), deliveredTo: [])
        save()
    }

    /// Accept a message from a peer. The same message arriving again, by any route, is stored once.
    public func ingest(_ envelope: Envelope) -> IngestResult {
        let message = envelope.message
        if records[message.id] != nil { return .duplicate }
        guard message.isValid() else { return .rejected("bad signature or size") }
        guard envelope.hops >= 0, envelope.hops < limits.maxHops else { return .rejected("too many hops") }
        guard records.count < limits.maxMessages else { return .rejected("store full") }
        records[message.id] = StoredMessage(
            message: message, origin: .remote, hops: envelope.hops + 1, storedAtMillis: nowMillis(),
            deliveredTo: [])
        save()
        return .stored
    }

    private func isRelayable(_ record: StoredMessage) -> Bool {
        let age = now().timeIntervalSince(record.message.createdAt)
        return age < limits.relayWindow && record.hops < limits.maxHops
    }

    /// IDs this device can offer to a peer.
    public func offerableIDs() -> [UUID] {
        records.values.filter(isRelayable).map(\.id)
    }

    /// Of the IDs a peer offers, the ones this device does not hold yet.
    public func missing(from offered: [UUID]) -> [UUID] {
        offered.filter { records[$0] == nil }
    }

    public func envelopes(for ids: [UUID]) -> [Envelope] {
        ids.compactMap { records[$0] }.filter(isRelayable).map { Envelope(message: $0.message, hops: $0.hops) }
    }

    public func markDelivered(_ ids: [UUID], to peerKeyHex: String) {
        var changed = false
        for id in ids where records[id] != nil {
            if records[id]!.deliveredTo.insert(peerKeyHex).inserted { changed = true }
        }
        if changed { save() }
    }

    // MARK: Publishing

    /// Posts still to be sent to the feed server, oldest first. Includes posts carried for other people.
    public func pendingPublish() -> [RelayMessage] {
        records.values
            .filter { $0.message.kind == .post && !$0.isPublished }
            .map(\.message)
            .sorted { $0.createdAtMillis < $1.createdAtMillis }
    }

    /// Records that the server holds the post. Returns the message only the first time.
    public func markPublished(_ id: UUID) -> RelayMessage? {
        guard var record = records[id], !record.isPublished else { return nil }
        record.publishedAtMillis = nowMillis()
        records[id] = record
        save()
        return record.message
    }

    /// Published posts recent enough to tell peers about.
    public func publishedIDs() -> [UUID] {
        records.values.filter { $0.isPublished && isRelayable($0) }.map(\.id)
    }

    /// Notes that a peer says these posts are published. Returns the ones that were news.
    public func markPublishReported(_ ids: [UUID], by peerName: String) -> [UUID] {
        var changed: [UUID] = []
        for id in ids {
            guard var record = records[id], !record.isPublished, record.publishReportedBy == nil else { continue }
            record.publishReportedBy = peerName
            records[id] = record
            changed.append(id)
        }
        if !changed.isEmpty { save() }
        return changed
    }

    public func all() -> [StoredMessage] {
        records.values.sorted { $0.message.createdAtMillis > $1.message.createdAtMillis }
    }

    public func count() -> Int { records.count }
}
