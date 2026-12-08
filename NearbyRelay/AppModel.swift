import Foundation
import Network
import Observation
import RelayBLE
import RelayCore
import UIKit
import UserNotifications

@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    private(set) var messages: [StoredMessage] = []
    private(set) var peers: [String: String] = [:]   // link ID -> name
    private(set) var logLines: [String] = []
    private(set) var started = false
    private(set) var hasSignal = false
    private(set) var myKeyHex = ""
    var name: String = UserDefaults.standard.string(forKey: "displayName") ?? ""
    var serverAddress: String = UserDefaults.standard.string(forKey: BackgroundUploader.serverAddressKey) ?? "" {
        didSet { UserDefaults.standard.set(serverAddress, forKey: BackgroundUploader.serverAddressKey) }
    }

    private var node: RelayNode?
    private var outbox: Outbox?
    private var transport: BLETransport?
    private let pathMonitor = NWPathMonitor()

    /// Distinct people in range (two links to the same phone count once).
    var peopleInRange: [String] { Array(Set(peers.values)).sorted() }
    /// Posts not yet on the feed as far as this phone knows. One that a nearby phone reports as published is not counted.
    var waitingCount: Int {
        messages.filter {
            $0.message.kind == .post && !$0.isPublished && $0.publishReportedBy == nil
        }.count
    }

    func startIfReady() async {
        guard !started, !name.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        await start()
    }

    func start() async {
        guard !started else { return }
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        UserDefaults.standard.set(trimmed, forKey: "displayName")

        do {
            let identity = try Identity(name: trimmed, privateKeyData: KeychainKey.load())
            KeychainKey.save(identity.privateKeyData)
            myKeyHex = RelayNode.hex(identity.publicKeyData)

            let folder = try FileManager.default.url(
                for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            let store = MessageStore(fileURL: folder.appending(path: "messages.json"))
            let node = RelayNode(identity: identity, store: store) { [weak self] event in
                Task { @MainActor in await self?.handle(event) }
            }
            let outbox = Outbox(
                store: store, publisher: BackgroundUploader.shared,
                onPublished: { [weak self] message, outcome in
                    await node.announcePublished([message.id])
                    await self?.didPublish(message, outcome)
                },
                onFailed: { [weak self] message, error in
                    await self?.didFail(message, error)
                })
            BackgroundUploader.shared.activate { id, outcome in
                Task { await outbox.recordPublished(id: id, outcome: outcome) }
            }
            let transport = BLETransport(node: node) { [weak self] line in
                Task { @MainActor in self?.log(line) }
            }
            self.node = node
            self.outbox = outbox
            self.transport = transport
            started = true
            await refresh()

            pathMonitor.pathUpdateHandler = { [weak self] path in
                let satisfied = path.status == .satisfied
                Task { @MainActor in self?.signalChanged(satisfied) }
            }
            pathMonitor.start(queue: DispatchQueue(label: "relay.path"))

            // Not awaited: sending must not wait for the user to answer the permission prompt.
            Task { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) }
            transport.start()
            log("Started as \(trimmed) (key \(myKeyHex.prefix(8)))")
            await flush()
            #if DEBUG
            // For checking the send path from the command line:
            //   xcrun simctl launch booted <bundle id> -displayName Asha -serverAddress localhost:8080 -debugPost "hello"
            if let text = UserDefaults.standard.string(forKey: "debugPost") { await post(text) }
            #endif
        } catch {
            log("Could not start: \(error.localizedDescription)")
        }
    }

    /// Write a post. It is signed and saved first; sending is a separate step that may happen much later.
    func post(_ body: String) async {
        guard let node else { return }
        do {
            try await node.compose(kind: .post, body: body)
            log(hasSignal ? "Post saved; sending" : "Post saved; no signal, so it waits")
            await refresh()
            await flush()
        } catch {
            log("Could not sign the post: \(error.localizedDescription)")
        }
    }

    /// Try to send whatever is waiting. Called on launch, on a new post, when signal returns,
    /// when the app comes to the front, and when a nearby phone hands over a post.
    func flush() async {
        guard let outbox else { return }
        // Not awaited: with no signal an upload sits with iOS until there is one.
        Task { await outbox.flush() }
    }

    /// Called when Settings closes. Uploads queued for an address that has since been changed are
    /// cancelled, so their posts can go to the new one.
    func serverAddressEdited() async {
        await BackgroundUploader.shared.cancelStaleUploads()
        await flush()
    }

    private func signalChanged(_ satisfied: Bool) {
        guard satisfied != hasSignal else { return }
        hasSignal = satisfied
        log(satisfied ? "Signal is back" : "No signal")
        if satisfied { Task { await flush() } }
    }

    private func didPublish(_ message: RelayMessage, _ outcome: PublishOutcome) async {
        let mine = RelayNode.hex(message.senderKey) == myKeyHex
        switch (mine, outcome) {
        case (true, .published): log("Your post landed on the feed")
        case (true, .alreadyPublished): log("Your post was already on the feed (a nearby phone sent it)")
        case (false, .published): log("Published a post carried for \(message.senderName)")
        case (false, .alreadyPublished): log("\(message.senderName)'s post was already on the feed")
        }
        if mine { notify(title: "Your post is published", body: message.body, id: "published-\(message.id)") }
        await refresh()
    }

    /// A send that did not go through. The post is still in the store and is tried again on the next flush.
    private func didFail(_ message: RelayMessage, _ error: Error) {
        let who = RelayNode.hex(message.senderKey) == myKeyHex ? "your post" : "\(message.senderName)'s post"
        switch error {
        case let error as URLError where error.code == .cancelled:
            log("Cancelled an upload of \(who) to the old server address; sending it to the new one")
            Task { await flush() }
        case BackgroundUploader.UploadError.alreadyUploading:
            log("An earlier upload of \(who) is still with iOS; waiting for it")
        case BackgroundUploader.UploadError.noServer:
            log("Could not send \(who): no server address set")
        case let BackgroundUploader.UploadError.refused(code):
            log("Could not send \(who): the server answered \(code). It stays waiting")
        default:
            log("Could not send \(who): \(error.localizedDescription). It stays waiting")
        }
    }

    private func handle(_ event: RelayEvent) async {
        switch event {
        case let .peerJoined(linkID, name, _):
            peers[linkID] = name
            log("\(name) is in range")
        case let .peerLeft(linkID):
            if let who = peers.removeValue(forKey: linkID) { log("Link to \(who) closed") }
        case let .received(message, hops):
            log("Now carrying a post from \(message.senderName) (\(hops) hop(s), signature checked)")
            await flush()
        case let .delivered(ids, peerName):
            log("\(peerName) now carries \(ids.count) of the posts on this phone")
        case let .publishReported(ids, peerName):
            log("\(peerName) says \(ids.count) post(s) reached the feed; will confirm when there is signal")
        case let .rejected(reason):
            log("Rejected a message: \(reason)")
        }
        await refresh()
    }

    private func refresh() async {
        guard let node else { return }
        messages = await node.store.all()
    }

    private func log(_ line: String) {
        let time = Date().formatted(date: .omitted, time: .standard)
        logLines.insert("\(time)  \(line)", at: 0)
        if logLines.count > 300 { logLines.removeLast(logLines.count - 300) }
    }

    private func notify(title: String, body: String, id: String) {
        guard UIApplication.shared.applicationState != .active else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }
}
