import Foundation

public enum PublishOutcome: Sendable, Equatable {
    /// The server stored the post now.
    case published
    /// The server already had it (this phone or another one sent it earlier).
    case alreadyPublished
}

/// Sends one post to the feed server. Throws when it could not be sent; the post then stays queued.
public protocol PostPublisher: Sendable {
    func publish(_ message: RelayMessage) async throws -> PublishOutcome
}

/// The send queue. The queue itself is the store on disk: a post is "waiting" until the server
/// confirms it, so nothing is lost if the app is killed between writing and sending.
///
/// "Exactly once" rests on two things: the server keys posts by ID and ignores repeats, and this
/// queue never runs two sends of the same post at the same time.
public actor Outbox {
    private let store: MessageStore
    private let publisher: any PostPublisher
    private let onPublished: @Sendable (RelayMessage, PublishOutcome) async -> Void
    private let onFailed: @Sendable (RelayMessage, Error) async -> Void
    private var inFlight: Set<UUID> = []

    public init(
        store: MessageStore, publisher: any PostPublisher,
        onPublished: @escaping @Sendable (RelayMessage, PublishOutcome) async -> Void = { _, _ in },
        onFailed: @escaping @Sendable (RelayMessage, Error) async -> Void = { _, _ in }
    ) {
        self.store = store
        self.publisher = publisher
        self.onFailed = onFailed
        self.onPublished = onPublished
    }

    /// Try to send everything that is waiting. Safe to call as often as you like
    /// (new post, app opened, signal back, a post arrived from a nearby phone).
    public func flush() async {
        let pending = await store.pendingPublish().filter { !inFlight.contains($0.id) }
        for message in pending { inFlight.insert(message.id) }
        await withTaskGroup(of: Void.self) { group in
            for message in pending {
                group.addTask { await self.attempt(message) }
            }
        }
    }

    private func attempt(_ message: RelayMessage) async {
        do {
            let outcome = try await publisher.publish(message)
            inFlight.remove(message.id)
            await recordPublished(id: message.id, outcome: outcome)
        } catch {
            // The post stays in the store and is tried again on the next flush.
            inFlight.remove(message.id)
            await onFailed(message, error)
        }
    }

    /// Also called directly when the system finishes an upload after relaunching the app.
    public func recordPublished(id: UUID, outcome: PublishOutcome) async {
        guard let message = await store.markPublished(id) else { return }
        await onPublished(message, outcome)
    }
}
