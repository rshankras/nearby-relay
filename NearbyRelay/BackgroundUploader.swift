import Foundation
import RelayCore

/// Sends posts to the feed server with a background URLSession.
///
/// Why a background session: once a task is handed over, iOS owns it. It waits for a connection,
/// sends when there is one, and carries on if the app is suspended or iOS ends it to free memory.
/// When the upload finishes, iOS relaunches the app in the background to be told.
/// (If the user force-quits the app from the app switcher, iOS cancels the task; the post stays
/// in the store and is sent the next time the app is opened.)
final class BackgroundUploader: NSObject, PostPublisher, URLSessionTaskDelegate, @unchecked Sendable {
    static let shared = BackgroundUploader()
    static let serverAddressKey = "serverAddress"

    enum UploadError: Error { case noServer, alreadyUploading, refused(Int) }

    private struct Handler: @unchecked Sendable { let call: () -> Void }

    private let lock = NSLock()
    /// Callers waiting for a result, by task identifier. Not by post: a cancelled upload of the
    /// same post must not answer for the upload that replaced it.
    private var continuations: [Int: CheckedContinuation<PublishOutcome, Error>] = [:]
    private var orphanHandler: (@Sendable (UUID, PublishOutcome) -> Void)?
    private var backgroundCompletion: Handler?

    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.background(withIdentifier: "relay.publish")
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()

    /// Reconnect to the session so uploads that finished while the app was not running are reported.
    func activate(onFinishedWithoutCaller: @escaping @Sendable (UUID, PublishOutcome) -> Void) {
        lock.lock(); orphanHandler = onFinishedWithoutCaller; lock.unlock()
        _ = session
    }

    func setBackgroundCompletion(_ handler: @escaping () -> Void) {
        let wrapped = Handler(call: handler)
        lock.lock(); backgroundCompletion = wrapped; lock.unlock()
    }

    static func serverURL() -> URL? {
        var text = (UserDefaults.standard.string(forKey: serverAddressKey) ?? "").trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        if !text.contains("://") { text = "http://" + text }
        return URL(string: text)
    }

    private static func target(for name: String, on base: URL) -> URL {
        base.appending(path: "posts").appending(path: name)
    }

    /// Cancel uploads still with iOS that are going somewhere other than the current server address.
    /// They were queued before the address was changed; they may never finish, and until they do
    /// the same post cannot be sent to the right place.
    func cancelStaleUploads() async {
        let base = Self.serverURL()
        for task in await session.allTasks {
            guard let name = task.taskDescription else { continue }
            if let base, task.originalRequest?.url == Self.target(for: name, on: base) { continue }
            task.cancel()
        }
    }

    func publish(_ message: RelayMessage) async throws -> PublishOutcome {
        guard let base = Self.serverURL() else { throw UploadError.noServer }
        let name = message.id.uuidString
        let target = Self.target(for: name, on: base)
        // An upload from before a relaunch may still be with iOS. If it is going to this server,
        // leave it; its result arrives by itself. If it is going to an old address, replace it.
        let earlier = await session.allTasks.filter { $0.taskDescription == name && $0.state != .canceling }
        if earlier.contains(where: { $0.originalRequest?.url == target }) { throw UploadError.alreadyUploading }
        earlier.forEach { $0.cancel() }

        let file = FileManager.default.temporaryDirectory.appending(path: "upload-\(name).json")
        try JSONEncoder().encode(message).write(to: file, options: .atomic)
        var request = URLRequest(url: target)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        return try await withCheckedThrowingContinuation { continuation in
            let task = session.uploadTask(with: request, fromFile: file)
            task.taskDescription = name
            lock.lock(); continuations[task.taskIdentifier] = continuation; lock.unlock()
            task.resume()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let name = task.taskDescription, let id = UUID(uuidString: name) else { return }
        // A cancelled upload leaves the file alone: its replacement may already be using it.
        if (error as? URLError)?.code != .cancelled {
            try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appending(path: "upload-\(name).json"))
        }

        let result: Result<PublishOutcome, Error>
        if let error {
            result = .failure(error)
        } else {
            switch (task.response as? HTTPURLResponse)?.statusCode {
            case 201: result = .success(.published)
            case 200: result = .success(.alreadyPublished)
            case let code: result = .failure(UploadError.refused(code ?? 0))
            }
        }

        lock.lock()
        let continuation = continuations.removeValue(forKey: task.taskIdentifier)
        let orphanHandler = orphanHandler
        lock.unlock()
        if let continuation {
            continuation.resume(with: result)
        } else if case let .success(outcome) = result {
            orphanHandler?(id, outcome)
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        lock.lock()
        let handler = backgroundCompletion
        backgroundCompletion = nil
        lock.unlock()
        if let handler { DispatchQueue.main.async { handler.call() } }
    }
}
