import Foundation
@testable import RelayCore

/// Collects events from a node so tests can count them.
actor EventLog {
    private(set) var events: [RelayEvent] = []
    func add(_ event: RelayEvent) { events.append(event) }

    var received: [RelayMessage] {
        events.compactMap { if case let .received(message, _) = $0 { message } else { nil } }
    }
    var rejections: Int { events.filter { if case .rejected = $0 { true } else { false } }.count }
}

/// Stands in for the feed server: stores a post once per ID, and counts what it was sent.
actor FakeServer {
    private(set) var posts: [UUID: RelayMessage] = [:]
    private(set) var requests = 0

    func put(_ message: RelayMessage) async -> PublishOutcome {
        requests += 1
        try? await Task.sleep(for: .milliseconds(20)) // long enough for a second flush to overlap
        if posts[message.id] != nil { return .alreadyPublished }
        posts[message.id] = message
        return .published
    }
}

/// One phone's connection to the server. `online = false` is a phone with no signal.
final class DevicePublisher: PostPublisher, @unchecked Sendable {
    private let lock = NSLock()
    private var isOnline: Bool
    let server: FakeServer

    init(server: FakeServer, online: Bool) {
        self.server = server
        self.isOnline = online
    }

    var online: Bool {
        get { lock.lock(); defer { lock.unlock() }; return isOnline }
        set { lock.lock(); isOnline = newValue; lock.unlock() }
    }

    func publish(_ message: RelayMessage) async throws -> PublishOutcome {
        guard online else { throw URLError(.notConnectedToInternet) }
        return await server.put(message)
    }
}

struct TestDevice {
    let node: RelayNode
    let store: MessageStore
    let log: EventLog
    let publisher: DevicePublisher
    let outbox: Outbox

    init(
        _ name: String, limits: MessageStore.Limits = .init(), server: FakeServer = FakeServer(),
        online: Bool = false, storeURL: URL? = nil, identity: Identity? = nil
    ) throws {
        let log = EventLog()
        let store = MessageStore(fileURL: storeURL, limits: limits)
        let node = RelayNode(identity: try identity ?? Identity(name: name), store: store) { event in
            Task { await log.add(event) }
        }
        let publisher = DevicePublisher(server: server, online: online)
        self.log = log
        self.store = store
        self.node = node
        self.publisher = publisher
        // As in the app: once a post is published, tell the phones in range.
        self.outbox = Outbox(store: store, publisher: publisher) { message, _ in
            await node.announcePublished([message.id])
        }
    }
}

/// An in-memory stand-in for a Bluetooth link: ordered, chunked, and it can be cut part-way.
final class TestLink: @unchecked Sendable {
    let id = UUID().uuidString
    private let a: RelayNode
    private let b: RelayNode
    private var continuations: [AsyncStream<Data>.Continuation] = []
    private var pumps: [Task<Void, Never>] = []
    private let lock = NSLock()
    private var budget: Int?

    /// `cutAfterChunks`: the link silently drops everything after that many chunks (both directions).
    init(_ a: RelayNode, _ b: RelayNode, cutAfterChunks: Int? = nil) {
        self.a = a
        self.b = b
        self.budget = cutAfterChunks
    }

    private func allow() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let remaining = budget else { return true }
        guard remaining > 0 else { return false }
        budget = remaining - 1
        return true
    }

    func open(maxChunkSize: Int = 64) async {
        let (toB, toBContinuation) = AsyncStream<Data>.makeStream()
        let (toA, toAContinuation) = AsyncStream<Data>.makeStream()
        continuations = [toBContinuation, toAContinuation]
        let id = id, a = a, b = b
        await a.linkOpened(id: id, maxChunkSize: maxChunkSize) { [weak self] chunk in
            if self?.allow() == true { toBContinuation.yield(chunk) }
        }
        await b.linkOpened(id: id, maxChunkSize: maxChunkSize) { [weak self] chunk in
            if self?.allow() == true { toAContinuation.yield(chunk) }
        }
        // Start carrying chunks only once both ends know the link, as on a real connection.
        pumps = [
            Task { for await chunk in toB { await b.linkReceived(id: id, chunk: chunk) } },
            Task { for await chunk in toA { await a.linkReceived(id: id, chunk: chunk) } },
        ]
    }

    func close() async {
        continuations.forEach { $0.finish() }
        for pump in pumps { await pump.value }
        await a.linkClosed(id: id)
        await b.linkClosed(id: id)
    }
}

/// Waits (up to two seconds) for something that happens asynchronously.
func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<200 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

/// Gives in-flight work time to finish, for tests that assert something did NOT happen.
func settle() async { try? await Task.sleep(for: .milliseconds(150)) }
