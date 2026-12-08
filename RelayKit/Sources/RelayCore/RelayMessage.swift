import CryptoKit
import Foundation

public enum MessageKind: String, Codable, Sendable, CaseIterable {
    case checkIn
    case sos
    case note
    /// A post meant for the public feed. Published by any phone that holds it and has signal.
    case post
}

/// One signed message. Immutable once signed: relays pass it on unchanged,
/// so anyone can check it still says what its author wrote.
public struct RelayMessage: Codable, Sendable, Identifiable, Equatable, Hashable {
    public let id: UUID
    public let kind: MessageKind
    public let body: String
    public let senderName: String
    /// Curve25519 signing public key, raw representation (32 bytes).
    public let senderKey: Data
    /// Milliseconds since 1970. An integer, so the signed bytes are the same on every device.
    public let createdAtMillis: Int64
    public let signature: Data

    public static let maxBodyBytes = 4_000
    public static let maxNameBytes = 64

    public var createdAt: Date { Date(timeIntervalSince1970: Double(createdAtMillis) / 1_000) }

    /// Short, stable label for the author's key, for display.
    public var senderKeyLabel: String {
        senderKey.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    /// The exact bytes that are signed. Length-prefixed fields, fixed order.
    static func signedBytes(
        id: UUID, kind: MessageKind, body: String, senderName: String, senderKey: Data, createdAtMillis: Int64
    ) -> Data {
        var data = Data("relay-message-v1".utf8)
        func append(_ field: Data) {
            var length = UInt32(field.count).bigEndian
            withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
            data.append(field)
        }
        append(withUnsafeBytes(of: id.uuid) { Data($0) })
        append(Data(kind.rawValue.utf8))
        append(Data(body.utf8))
        append(Data(senderName.utf8))
        append(senderKey)
        var millis = createdAtMillis.bigEndian
        append(withUnsafeBytes(of: &millis) { Data($0) })
        return data
    }

    /// True when the signature matches the content and the sender's key, and the sizes are sane.
    public func isValid() -> Bool {
        guard body.utf8.count <= Self.maxBodyBytes, senderName.utf8.count <= Self.maxNameBytes,
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: senderKey)
        else { return false }
        let bytes = Self.signedBytes(
            id: id, kind: kind, body: body, senderName: senderName, senderKey: senderKey,
            createdAtMillis: createdAtMillis)
        return key.isValidSignature(signature, for: bytes)
    }
}

/// A message on the move. `hops` is not signed: each relay adds one.
public struct Envelope: Codable, Sendable, Equatable {
    public var message: RelayMessage
    public var hops: Int

    public init(message: RelayMessage, hops: Int) {
        self.message = message
        self.hops = hops
    }
}

/// The device's signing identity. The private key never leaves the device.
public struct Identity: Sendable {
    public let name: String
    public let privateKeyData: Data
    public let publicKeyData: Data

    public init(name: String, privateKeyData: Data? = nil) throws {
        let key: Curve25519.Signing.PrivateKey
        if let privateKeyData {
            key = try Curve25519.Signing.PrivateKey(rawRepresentation: privateKeyData)
        } else {
            key = Curve25519.Signing.PrivateKey()
        }
        self.name = String(name.prefix(32))
        self.privateKeyData = key.rawRepresentation
        self.publicKeyData = key.publicKey.rawRepresentation
    }

    public func sign(kind: MessageKind, body: String, id: UUID = UUID(), at date: Date = Date()) throws -> RelayMessage {
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: privateKeyData)
        let millis = Int64((date.timeIntervalSince1970 * 1_000).rounded())
        let bytes = RelayMessage.signedBytes(
            id: id, kind: kind, body: body, senderName: name, senderKey: publicKeyData, createdAtMillis: millis)
        let signature = try key.signature(for: bytes)
        return RelayMessage(
            id: id, kind: kind, body: body, senderName: name, senderKey: publicKeyData,
            createdAtMillis: millis, signature: signature)
    }
}
