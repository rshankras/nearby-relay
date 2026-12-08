import Foundation

/// What two devices say to each other. Every message is safe to repeat:
/// the protocol never relies on something arriving only once.
public enum WireMessage: Codable, Sendable, Equatable {
    case hello(key: Data, name: String, version: Int)
    /// "I hold these message IDs."
    case have([UUID])
    /// "Send me these."
    case want([UUID])
    case deliver([Envelope])
    /// "I now hold these" (newly stored, or already held).
    case ack([UUID])
    /// "The feed server holds these posts." Informational: the receiver still checks for itself.
    case published([UUID])
}

public enum RelayEvent: Sendable, Equatable {
    case peerJoined(linkID: String, name: String, keyLabel: String)
    case peerLeft(linkID: String)
    /// A message this device had not seen before. Fires once per message, whatever route it took.
    case received(RelayMessage, hops: Int)
    /// A peer confirmed it holds these messages.
    case delivered(ids: [UUID], peerName: String)
    /// A peer says these posts reached the feed server.
    case publishReported(ids: [UUID], peerName: String)
    case rejected(reason: String)
}

/// One device's side of the exchange. It knows nothing about Bluetooth: a transport hands it
/// chunks and a way to send chunks back, so the same code runs in tests and on a phone.
public actor RelayNode {
    public static let protocolVersion = 1
    private static let deliverBatch = 4

    private struct Link {
        var send: @Sendable (Data) -> Void
        var maxChunkSize: Int
        var reassembler = Reassembler()
        var nextSequence: UInt16 = 0
        var peerKeyHex: String?
        var peerName: String?
    }

    public let identity: Identity
    public let store: MessageStore
    private var links: [String: Link] = [:]
    private let onEvent: @Sendable (RelayEvent) -> Void

    public init(identity: Identity, store: MessageStore, onEvent: @escaping @Sendable (RelayEvent) -> Void = { _ in }) {
        self.identity = identity
        self.store = store
        self.onEvent = onEvent
    }

    // MARK: Writing a message

    /// Sign and store a message, then offer it to every peer in range. With nobody in range it
    /// simply waits in the store and is offered when a link opens.
    @discardableResult
    public func compose(kind: MessageKind, body: String) async throws -> RelayMessage {
        let message = try identity.sign(kind: kind, body: body)
        await store.insertLocal(message)
        for linkID in links.keys { send(.have([message.id]), on: linkID) }
        return message
    }

    // MARK: Transport calls

    public func linkOpened(id: String, maxChunkSize: Int, send: @escaping @Sendable (Data) -> Void) async {
        links[id] = Link(send: send, maxChunkSize: maxChunkSize)
        self.send(.hello(key: identity.publicKeyData, name: identity.name, version: Self.protocolVersion), on: id)
        let ids = await store.offerableIDs()
        if !ids.isEmpty { self.send(.have(ids), on: id) }
        let published = await store.publishedIDs()
        if !published.isEmpty { self.send(.published(published), on: id) }
    }

    /// Tell every phone in range that the feed server now holds these posts.
    public func announcePublished(_ ids: [UUID]) {
        guard !ids.isEmpty else { return }
        for linkID in links.keys { send(.published(ids), on: linkID) }
    }

    public func linkReceived(id: String, chunk: Data) async {
        guard var link = links[id] else { return }
        let whole = link.reassembler.add(chunk)
        links[id] = link
        guard let whole else { return }
        guard let wire = try? JSONDecoder().decode(WireMessage.self, from: whole) else {
            onEvent(.rejected(reason: "unreadable wire message"))
            return
        }
        await handle(wire, on: id)
    }

    public func linkClosed(id: String) {
        guard links.removeValue(forKey: id) != nil else { return }
        onEvent(.peerLeft(linkID: id))
    }

    public func openLinkCount() -> Int { links.count }

    // MARK: Protocol

    private func handle(_ wire: WireMessage, on linkID: String) async {
        switch wire {
        case let .hello(key, name, version):
            guard version == Self.protocolVersion, key.count == 32 else {
                onEvent(.rejected(reason: "unsupported peer"))
                return
            }
            let cleanName = String(name.prefix(32))
            links[linkID]?.peerKeyHex = Self.hex(key)
            links[linkID]?.peerName = cleanName
            onEvent(.peerJoined(linkID: linkID, name: cleanName, keyLabel: Self.hex(key.prefix(4))))

        case let .have(ids):
            let wanted = await store.missing(from: Array(ids.prefix(1_000)))
            if !wanted.isEmpty { send(.want(wanted), on: linkID) }

        case let .want(ids):
            let envelopes = await store.envelopes(for: Array(ids.prefix(1_000)))
            var start = 0
            while start < envelopes.count {
                let end = min(envelopes.count, start + Self.deliverBatch)
                send(.deliver(Array(envelopes[start..<end])), on: linkID)
                start = end
            }

        case let .deliver(envelopes):
            var held: [UUID] = []
            var fresh: [UUID] = []
            for envelope in envelopes.prefix(64) {
                switch await store.ingest(envelope) {
                case .stored:
                    held.append(envelope.message.id)
                    fresh.append(envelope.message.id)
                    onEvent(.received(envelope.message, hops: envelope.hops + 1))
                case .duplicate:
                    held.append(envelope.message.id)
                case let .rejected(reason):
                    onEvent(.rejected(reason: reason))
                }
            }
            if !held.isEmpty { send(.ack(held), on: linkID) }
            // Pass new messages on to everyone else in range.
            if !fresh.isEmpty {
                for other in links.keys where other != linkID { send(.have(fresh), on: other) }
            }

        case let .ack(ids):
            guard let peerKeyHex = links[linkID]?.peerKeyHex else { return }
            await store.markDelivered(ids, to: peerKeyHex)
            onEvent(.delivered(ids: ids, peerName: links[linkID]?.peerName ?? "peer"))

        case let .published(ids):
            let peerName = links[linkID]?.peerName ?? "a nearby phone"
            let news = await store.markPublishReported(Array(ids.prefix(1_000)), by: peerName)
            if !news.isEmpty { onEvent(.publishReported(ids: news, peerName: peerName)) }
        }
    }

    private func send(_ wire: WireMessage, on linkID: String) {
        guard var link = links[linkID], let payload = try? JSONEncoder().encode(wire) else { return }
        let sequence = link.nextSequence
        link.nextSequence &+= 1
        links[linkID] = link
        for chunk in Framing.chunks(for: payload, sequence: sequence, maxChunkSize: link.maxChunkSize) {
            link.send(chunk)
        }
    }

    public static func hex(_ data: some Sequence<UInt8>) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }
}
