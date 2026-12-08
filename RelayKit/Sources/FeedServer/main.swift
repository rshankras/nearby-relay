// A small feed server for the demo. Run it on the Mac:  swift run FeedServer [port]
// Phones on the same Wi-Fi send posts to it; open the printed address in a browser to watch them land.
// It stores a post once per ID and checks the signature, so repeats and forgeries change nothing.
import Foundation
import Network
import RelayCore

actor Feed {
    struct Entry: Codable, Sendable {
        var message: RelayMessage
        var arrivedAtMillis: Int64
    }

    private var entries: [UUID: Entry] = [:]
    private let fileURL: URL

    init(fileURL: URL) {
        self.fileURL = fileURL
        if let data = try? Data(contentsOf: fileURL), let saved = try? JSONDecoder().decode([Entry].self, from: data) {
            for entry in saved { entries[entry.message.id] = entry }
        }
    }

    /// True when the post is new.
    func add(_ message: RelayMessage) -> Bool {
        guard entries[message.id] == nil else { return false }
        entries[message.id] = Entry(message: message, arrivedAtMillis: Int64(Date().timeIntervalSince1970 * 1_000))
        if let data = try? JSONEncoder().encode(Array(entries.values)) { try? data.write(to: fileURL, options: .atomic) }
        return true
    }

    func all() -> [Entry] { entries.values.sorted { $0.arrivedAtMillis > $1.arrivedAtMillis } }
}

struct Request {
    var method: String
    var path: String
    var body: Data
}

struct Response {
    var status: String
    var contentType = "text/plain; charset=utf-8"
    var body: Data

    init(_ status: String, _ text: String, contentType: String = "text/plain; charset=utf-8") {
        self.status = status
        self.contentType = contentType
        self.body = Data(text.utf8)
    }

    var data: Data {
        var head = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\n"
        head += "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
        return Data(head.utf8) + body
    }
}

/// Unbuffered, so lines show at once even when the output is piped to a file.
func say(_ line: String) { FileHandle.standardError.write(Data((line + "\n").utf8)) }

func escape(_ text: String) -> String {
    text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
}

func page(_ entries: [Feed.Entry]) -> String {
    let time = DateFormatter()
    time.dateFormat = "HH:mm:ss"
    let rows = entries.map { entry -> String in
        let message = entry.message
        let arrived = Date(timeIntervalSince1970: Double(entry.arrivedAtMillis) / 1_000)
        let waited = max(0, Int(arrived.timeIntervalSince(message.createdAt).rounded()))
        return """
        <article><p class="body">\(escape(message.body))</p>
        <p class="meta">\(escape(message.senderName)) (\(message.senderKeyLabel)) · written \(time.string(from: message.createdAt)) \
        · landed \(time.string(from: arrived)) · waited \(waited)s · signature valid</p></article>
        """
    }.joined(separator: "\n")
    return """
    <!doctype html><html lang="en"><head><meta charset="utf-8"><meta http-equiv="refresh" content="2">
    <meta name="viewport" content="width=device-width, initial-scale=1"><title>Feed</title>
    <style>body{font:17px/1.5 -apple-system,system-ui,sans-serif;max-width:640px;margin:40px auto;padding:0 20px;color:#1c1c1e}
    article{border-bottom:1px solid #ddd;padding:14px 0}.body{margin:0 0 4px;white-space:pre-wrap}.meta{margin:0;color:#6b6b70;font-size:13px}
    h1{font-size:22px}@media(prefers-color-scheme:dark){body{background:#111;color:#eee}article{border-color:#333}.meta{color:#999}}</style>
    </head><body><h1>Feed · \(entries.count) post\(entries.count == 1 ? "" : "s")</h1>
    \(rows.isEmpty ? "<p class=\"meta\">Nothing has landed yet.</p>" : rows)
    </body></html>
    """
}

func handle(_ request: Request, feed: Feed) async -> Response {
    switch (request.method, request.path) {
    case ("GET", "/"):
        return Response("200 OK", page(await feed.all()), contentType: "text/html; charset=utf-8")
    case ("GET", "/posts.json"):
        let data = (try? JSONEncoder().encode(await feed.all())) ?? Data("[]".utf8)
        return Response("200 OK", String(decoding: data, as: UTF8.self), contentType: "application/json")
    case ("PUT", let path) where path.hasPrefix("/posts/"):
        guard let id = UUID(uuidString: String(path.dropFirst("/posts/".count))),
              let message = try? JSONDecoder().decode(RelayMessage.self, from: request.body),
              message.id == id, message.kind == .post, message.isValid()
        else { return Response("400 Bad Request", "rejected: not a validly signed post\n") }
        let isNew = await feed.add(message)
        say(isNew ? "stored   \(id) from \(message.senderName)" : "repeat   \(id) (already stored)")
        return isNew ? Response("201 Created", "stored\n") : Response("200 OK", "already stored\n")
    default:
        return Response("404 Not Found", "not found\n")
    }
}

final class HTTPConnection: @unchecked Sendable {
    private let connection: NWConnection
    private let feed: Feed
    private var buffer = Data()
    private static let queue = DispatchQueue(label: "feed.http")

    init(_ connection: NWConnection, feed: Feed) {
        self.connection = connection
        self.feed = feed
    }

    func start() {
        connection.start(queue: Self.queue)
        read()
    }

    private func read() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, isComplete, error in
            if let data { buffer.append(data) }
            if let request = parse() {
                Task {
                    let response = await handle(request, feed: feed)
                    connection.send(content: response.data, completion: .contentProcessed { _ in self.connection.cancel() })
                }
                return
            }
            if isComplete || error != nil || buffer.count > 1_000_000 {
                connection.cancel()
                return
            }
            read()
        }
    }

    /// Returns the request once the headers and the whole body have arrived.
    private func parse() -> Request? {
        guard let headEnd = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let lines = String(decoding: buffer[..<headEnd.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let parts = lines[0].split(separator: " ")
        guard parts.count >= 2 else { return Request(method: "", path: "", body: Data()) }
        var length = 0
        for line in lines.dropFirst() {
            let pair = line.split(separator: ":", maxSplits: 1)
            if pair.count == 2, pair[0].lowercased() == "content-length" {
                length = Int(pair[1].trimmingCharacters(in: .whitespaces)) ?? 0
            }
        }
        let bodyStart = headEnd.upperBound
        guard buffer.count - bodyStart >= length else { return nil }
        let path = String(parts[1].split(separator: "?", maxSplits: 1).first ?? "/")
        return Request(method: String(parts[0]), path: path, body: buffer.subdata(in: bodyStart..<(bodyStart + length)))
    }
}

let arguments = CommandLine.arguments.dropFirst()
if arguments.first == "sample" {
    // Prints one signed post as JSON, for trying the server with curl.
    let message = try Identity(name: "Sample").sign(kind: .post, body: "Hello from the command line")
    print(String(decoding: try JSONEncoder().encode(message), as: UTF8.self))
    exit(0)
}
let portNumber = arguments.first.flatMap { UInt16($0) } ?? 8080
let feed = Feed(fileURL: URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appending(path: "feed-data.json"))
let listener = try NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: portNumber)!)
listener.newConnectionHandler = { connection in HTTPConnection(connection, feed: feed).start() }
listener.start(queue: .main)
say("Feed server running. Watch the feed:  http://localhost:\(portNumber)/")
say("Address to enter on the phones:      \(ProcessInfo.processInfo.hostName):\(portNumber)")
say("Posts are kept in feed-data.json in this folder; delete it to start again. Ctrl-C to stop.")
dispatchMain()
