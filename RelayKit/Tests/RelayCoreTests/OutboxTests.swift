import Foundation
import Testing
@testable import RelayCore

@Suite struct OutboxTests {
    @Test func postWrittenOfflineIsPublishedOnceWhenSignalReturns() async throws {
        let server = FakeServer()
        let asha = try TestDevice("Asha", server: server, online: false)
        let post = try await asha.node.compose(kind: .post, body: "Filed from the field")

        await asha.outbox.flush()
        #expect(await server.posts.isEmpty)
        #expect(await asha.store.pendingPublish() == [post]) // still waiting

        asha.publisher.online = true
        await asha.outbox.flush()
        await asha.outbox.flush() // a second trigger (say, app opened) changes nothing
        #expect(await server.posts.keys.map { $0 } == [post.id])
        #expect(await server.requests == 1)
        #expect(await asha.store.pendingPublish().isEmpty)
        #expect(await asha.store.all().first?.isPublished == true)
    }

    @Test func overlappingFlushesSendEachPostOnce() async throws {
        let server = FakeServer()
        let asha = try TestDevice("Asha", server: server, online: true)
        for index in 0..<5 { try await asha.node.compose(kind: .post, body: "post \(index)") }
        async let first: Void = asha.outbox.flush()
        async let second: Void = asha.outbox.flush()
        async let third: Void = asha.outbox.flush()
        _ = await (first, second, third)
        #expect(await server.posts.count == 5)
        #expect(await server.requests == 5)
    }

    @Test func waitingPostSurvivesARestartAndPublishedPostIsNotSentAgain() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "outbox-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let server = FakeServer()
        let identity = try Identity(name: "Asha")

        let before = try TestDevice("Asha", server: server, online: false, storeURL: url, identity: identity)
        let post = try await before.node.compose(kind: .post, body: "written, then the app was killed")
        await before.outbox.flush()

        let relaunched = try TestDevice("Asha", server: server, online: true, storeURL: url, identity: identity)
        #expect(await relaunched.store.pendingPublish() == [post])
        await relaunched.outbox.flush()
        #expect(await server.requests == 1)

        let again = try TestDevice("Asha", server: server, online: true, storeURL: url, identity: identity)
        await again.outbox.flush()
        #expect(await server.requests == 1) // nothing left to send
    }

    @Test func phoneWithoutSignalHandsItsPostToANearbyPhoneThatPublishesIt() async throws {
        let server = FakeServer()
        let asha = try TestDevice("Asha", server: server, online: false) // no signal
        let ben = try TestDevice("Ben", server: server, online: true)     // has signal
        let post = try await asha.node.compose(kind: .post, body: "The network is down here")
        await asha.outbox.flush()

        let link = TestLink(asha.node, ben.node)
        await link.open()
        #expect(await eventually { await ben.store.count() == 1 })
        await ben.outbox.flush() // in the app this runs when a post arrives
        #expect(await server.posts[post.id]?.isValid() == true) // still Asha's signature

        // Asha's phone hears about it over Bluetooth, but keeps the post queued until it has checked itself.
        #expect(await eventually { await asha.store.all().first?.publishReportedBy == "Ben" })
        #expect(await asha.store.pendingPublish() == [post])

        asha.publisher.online = true
        await asha.outbox.flush()
        #expect(await asha.store.all().first?.isPublished == true)
        #expect(await server.posts.count == 1) // one copy on the feed, whoever sent it
        await link.close()
    }

    @Test func aFalseClaimOfPublishedDoesNotStopThePostGoingOut() async throws {
        let server = FakeServer()
        let asha = try TestDevice("Asha", server: server, online: false)
        let post = try await asha.node.compose(kind: .post, body: "They would rather this stayed unpublished")

        await asha.node.linkOpened(id: "hostile", maxChunkSize: 4_096) { _ in }
        let payload = try JSONEncoder().encode(WireMessage.published([post.id]))
        for chunk in Framing.chunks(for: payload, sequence: 0, maxChunkSize: 4_096) {
            await asha.node.linkReceived(id: "hostile", chunk: chunk)
        }
        #expect(await asha.store.all().first?.publishReportedBy != nil)

        asha.publisher.online = true
        await asha.outbox.flush()
        #expect(await server.posts[post.id] != nil)
    }
}
