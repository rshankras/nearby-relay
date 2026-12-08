import Foundation
import Testing
@testable import RelayCore

@Suite struct SigningTests {
    @Test func signedMessageVerifies() throws {
        let message = try Identity(name: "Asha").sign(kind: .checkIn, body: "I'm safe")
        #expect(message.isValid())
    }

    @Test func changedBodyFailsVerification() throws {
        let original = try Identity(name: "Asha").sign(kind: .checkIn, body: "I'm safe")
        let forged = RelayMessage(
            id: original.id, kind: original.kind, body: "Send money", senderName: original.senderName,
            senderKey: original.senderKey, createdAtMillis: original.createdAtMillis, signature: original.signature)
        #expect(!forged.isValid())
    }

    @Test func someoneElsesKeyFailsVerification() throws {
        let original = try Identity(name: "Asha").sign(kind: .sos, body: "Help")
        let impostor = try Identity(name: "Asha")
        let forged = RelayMessage(
            id: original.id, kind: original.kind, body: original.body, senderName: original.senderName,
            senderKey: impostor.publicKeyData, createdAtMillis: original.createdAtMillis, signature: original.signature)
        #expect(!forged.isValid())
    }

    @Test func identityRestoredFromSavedKeySignsAsTheSameSender() throws {
        let first = try Identity(name: "Asha")
        let restored = try Identity(name: "Asha", privateKeyData: first.privateKeyData)
        #expect(restored.publicKeyData == first.publicKeyData)
    }
}

@Suite struct FramingTests {
    @Test(arguments: [0, 1, 13, 14, 15, 500, 5_000])
    func roundTrip(size: Int) {
        let payload = Data((0..<size).map { UInt8($0 % 251) })
        var reassembler = Reassembler()
        var result: Data?
        for chunk in Framing.chunks(for: payload, sequence: 7, maxChunkSize: 20) {
            #expect(chunk.count <= 20)
            if let whole = reassembler.add(chunk) { result = whole }
        }
        #expect(result == payload)
    }

    @Test func outOfOrderAndRepeatedChunksStillGiveOneMessage() {
        let payload = Data((0..<300).map { UInt8($0 % 200) })
        var chunks = Framing.chunks(for: payload, sequence: 1, maxChunkSize: 32)
        chunks.reverse()
        chunks.insert(chunks[2], at: 0)
        var reassembler = Reassembler()
        let results = chunks.compactMap { reassembler.add($0) }
        #expect(results == [payload])
    }

    @Test func interleavedMessagesAreKeptApart() {
        let one = Data(repeating: 1, count: 100), two = Data(repeating: 2, count: 100)
        let a = Framing.chunks(for: one, sequence: 1, maxChunkSize: 30)
        let b = Framing.chunks(for: two, sequence: 2, maxChunkSize: 30)
        var reassembler = Reassembler()
        var results: [Data] = []
        for index in 0..<max(a.count, b.count) {
            if index < a.count, let whole = reassembler.add(a[index]) { results.append(whole) }
            if index < b.count, let whole = reassembler.add(b[index]) { results.append(whole) }
        }
        #expect(Set(results) == [one, two])
    }

    @Test func oversizedAndMalformedChunksAreDropped() {
        var reassembler = Reassembler(maxMessageBytes: 100)
        let chunks = Framing.chunks(for: Data(repeating: 9, count: 400), sequence: 3, maxChunkSize: 60)
        #expect(chunks.compactMap { reassembler.add($0) }.isEmpty)
        #expect(reassembler.add(Data([1, 2, 3])) == nil)
        #expect(reassembler.add(Data([0, 1, 0, 9, 0, 2, 42])) == nil) // index beyond count
    }
}

@Suite struct StoreTests {
    @Test func sameMessageIsStoredOnce() async throws {
        let store = MessageStore(fileURL: nil)
        let envelope = Envelope(message: try Identity(name: "Asha").sign(kind: .note, body: "hi"), hops: 0)
        #expect(await store.ingest(envelope) == .stored)
        #expect(await store.ingest(envelope) == .duplicate)
        #expect(await store.count() == 1)
    }

    @Test func forgedMessageIsRejectedAndNotStored() async throws {
        let original = try Identity(name: "Asha").sign(kind: .note, body: "hi")
        let forged = RelayMessage(
            id: original.id, kind: .sos, body: "changed", senderName: original.senderName,
            senderKey: original.senderKey, createdAtMillis: original.createdAtMillis, signature: original.signature)
        let store = MessageStore(fileURL: nil)
        #expect(await store.ingest(Envelope(message: forged, hops: 0)) == .rejected("bad signature or size"))
        #expect(await store.count() == 0)
    }

    @Test func messagesSurviveARestart() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "relay-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let envelope = Envelope(message: try Identity(name: "Asha").sign(kind: .checkIn, body: "ok"), hops: 0)

        let first = MessageStore(fileURL: url)
        #expect(await first.ingest(envelope) == .stored)
        await first.markDelivered([envelope.message.id], to: "abcd")

        let second = MessageStore(fileURL: url) // as after the app was killed
        #expect(await second.ingest(envelope) == .duplicate)
        #expect(await second.all().first?.deliveredTo == ["abcd"])
    }

    @Test func oldMessagesAreKeptButNoLongerOffered() async throws {
        let clock = Clock()
        let store = MessageStore(fileURL: nil, now: { clock.now })
        let message = try Identity(name: "Asha").sign(kind: .note, body: "old", at: clock.now)
        await store.insertLocal(message)
        #expect(await store.offerableIDs() == [message.id])
        clock.advance(by: 25 * 60 * 60)
        #expect(await store.offerableIDs().isEmpty)
        #expect(await store.count() == 1)
    }
}

final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { lock.lock(); defer { lock.unlock() }; return value }
    func advance(by seconds: TimeInterval) { lock.lock(); value += seconds; lock.unlock() }
}

@Suite struct SyncTests {
    @Test func messageWrittenWithNobodyAroundArrivesWhenAPeerAppears() async throws {
        let asha = try TestDevice("Asha"), ben = try TestDevice("Ben")
        let message = try await asha.node.compose(kind: .checkIn, body: "I'm safe")
        #expect(await ben.store.count() == 0)

        let link = TestLink(asha.node, ben.node)
        await link.open()
        #expect(await eventually { await ben.log.received == [message] })
        // Asha learns that Ben holds it.
        #expect(await eventually { await asha.store.all().first?.deliveredTo.count == 1 })
        await link.close()
    }

    @Test func messageWrittenWhileConnectedIsSentStraightAway() async throws {
        let asha = try TestDevice("Asha"), ben = try TestDevice("Ben")
        let link = TestLink(asha.node, ben.node)
        await link.open()
        let message = try await ben.node.compose(kind: .note, body: "on my way")
        #expect(await eventually { await asha.log.received == [message] })
        await link.close()
    }

    @Test func twoLinksBetweenTheSamePhonesStillDeliverOnce() async throws {
        // On real phones each side is both central and peripheral, so two links can exist at once.
        let asha = try TestDevice("Asha"), ben = try TestDevice("Ben")
        for index in 0..<5 { try await asha.node.compose(kind: .note, body: "message \(index)") }
        let first = TestLink(asha.node, ben.node), second = TestLink(asha.node, ben.node)
        await first.open()
        await second.open()
        #expect(await eventually { await ben.store.count() == 5 })
        await settle()
        #expect(await ben.log.received.count == 5)
        #expect(await ben.store.count() == 5)
        await first.close(); await second.close()
    }

    @Test func reconnectingDoesNotDeliverAgain() async throws {
        let asha = try TestDevice("Asha"), ben = try TestDevice("Ben")
        try await asha.node.compose(kind: .sos, body: "need help")
        for _ in 0..<3 {
            let link = TestLink(asha.node, ben.node)
            await link.open()
            #expect(await eventually { await ben.store.count() == 1 })
            await settle()
            await link.close()
        }
        #expect(await ben.log.received.count == 1)
    }

    @Test func linkCutPartWayThenReconnectedDeliversEverythingOnce() async throws {
        let asha = try TestDevice("Asha"), ben = try TestDevice("Ben")
        var sent: Set<UUID> = []
        for index in 0..<12 {
            sent.insert(try await asha.node.compose(kind: .note, body: String(repeating: "x", count: 200) + "\(index)").id)
        }
        let flaky = TestLink(asha.node, ben.node, cutAfterChunks: 60)
        await flaky.open()
        await settle()
        let partial = await ben.store.count()
        #expect(partial < 12) // the cut really did interrupt the transfer
        await flaky.close()

        let good = TestLink(asha.node, ben.node)
        await good.open()
        #expect(await eventually { await ben.store.count() == 12 })
        await settle()
        #expect(Set(await ben.log.received.map(\.id)) == sent)
        #expect(await ben.log.received.count == 12)
        await good.close()
    }

    @Test func messageIsCarriedByAThirdPhone() async throws {
        // Asha and Chitra are never in range of each other. Ben walks between them.
        let asha = try TestDevice("Asha"), ben = try TestDevice("Ben"), chitra = try TestDevice("Chitra")
        let message = try await asha.node.compose(kind: .checkIn, body: "I'm safe")

        let first = TestLink(asha.node, ben.node)
        await first.open()
        #expect(await eventually { await ben.store.count() == 1 })
        await first.close()

        let second = TestLink(ben.node, chitra.node)
        await second.open()
        #expect(await eventually { await chitra.log.received == [message] })
        let stored = await chitra.store.all().first
        #expect(stored?.hops == 2)
        #expect(stored?.message.isValid() == true) // still Asha's signature after the relay
        await second.close()
    }

    @Test func messageSpreadsAcrossThreePhonesInRangeAtOnce() async throws {
        let asha = try TestDevice("Asha"), ben = try TestDevice("Ben"), chitra = try TestDevice("Chitra")
        let ab = TestLink(asha.node, ben.node), bc = TestLink(ben.node, chitra.node)
        await ab.open(); await bc.open()
        let message = try await asha.node.compose(kind: .sos, body: "need help")
        #expect(await eventually { await chitra.log.received == [message] })
        await ab.close(); await bc.close()
    }

    @Test func messageStopsBeingPassedOnAtTheHopLimit() async throws {
        var limits = MessageStore.Limits()
        limits.maxHops = 1
        let asha = try TestDevice("Asha", limits: limits), ben = try TestDevice("Ben", limits: limits)
        let chitra = try TestDevice("Chitra", limits: limits)
        try await asha.node.compose(kind: .note, body: "local only")
        let ab = TestLink(asha.node, ben.node)
        await ab.open()
        #expect(await eventually { await ben.store.count() == 1 })
        let bc = TestLink(ben.node, chitra.node)
        await bc.open()
        await settle()
        #expect(await chitra.store.count() == 0)
        await ab.close(); await bc.close()
    }

    @Test func forgedDeliveryIsRejectedAndTheRealOneStillArrives() async throws {
        let asha = try TestDevice("Asha"), ben = try TestDevice("Ben")
        let real = try await asha.node.compose(kind: .checkIn, body: "I'm safe")
        let forged = RelayMessage(
            id: real.id, kind: .sos, body: "I'm in danger", senderName: real.senderName, senderKey: real.senderKey,
            createdAtMillis: real.createdAtMillis, signature: real.signature)

        // A hostile peer pushes the forged copy first.
        await ben.node.linkOpened(id: "hostile", maxChunkSize: 4_096) { _ in }
        let payload = try JSONEncoder().encode(WireMessage.deliver([Envelope(message: forged, hops: 0)]))
        for chunk in Framing.chunks(for: payload, sequence: 0, maxChunkSize: 4_096) {
            await ben.node.linkReceived(id: "hostile", chunk: chunk)
        }
        #expect(await eventually { await ben.log.rejections == 1 })
        #expect(await ben.store.count() == 0)

        let link = TestLink(asha.node, ben.node)
        await link.open()
        #expect(await eventually { await ben.log.received == [real] })
        await link.close()
    }
}
