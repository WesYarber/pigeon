import CryptoKit
import Foundation

/// The receiver's long-term key. Prefers the Secure Enclave (the private key
/// can never leave the chip); falls back to a software key stored in Keychain.
final class ReceiverKey {
    private enum Backing {
        case enclave(SecureEnclave.P256.KeyAgreement.PrivateKey)
        case software(P256.KeyAgreement.PrivateKey)
    }
    private let backing: Backing

    private init(_ b: Backing) { backing = b }

    static func generate(preferEnclave: Bool = true) -> ReceiverKey {
        if preferEnclave, SecureEnclave.isAvailable,
           let k = try? SecureEnclave.P256.KeyAgreement.PrivateKey() {
            return ReceiverKey(.enclave(k))
        }
        return ReceiverKey(.software(P256.KeyAgreement.PrivateKey()))
    }

    /// Serialized form for Keychain. For enclave keys this is an opaque blob
    /// that only this Mac's Secure Enclave can use.
    var serialized: Data {
        switch backing {
        case .enclave(let k): return Data([1]) + k.dataRepresentation
        case .software(let k): return Data([0]) + k.rawRepresentation
        }
    }

    convenience init?(serialized d: Data) {
        guard let tag = d.first else { return nil }
        let rest = Data(d.dropFirst())
        if tag == 1, let k = try? SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: rest) {
            self.init(.enclave(k))
        } else if tag == 0, let k = try? P256.KeyAgreement.PrivateKey(rawRepresentation: rest) {
            self.init(.software(k))
        } else {
            return nil
        }
    }

    var isHardwareBacked: Bool {
        if case .enclave = backing { return true }
        return false
    }

    /// 65-byte uncompressed P-256 point (what WebCrypto's "raw" export uses).
    var publicKey: Data {
        switch backing {
        case .enclave(let k): return k.publicKey.x963Representation
        case .software(let k): return k.publicKey.x963Representation
        }
    }

    func sharedSecret(with pub: P256.KeyAgreement.PublicKey) throws -> SharedSecret {
        switch backing {
        case .enclave(let k): return try k.sharedSecretFromKeyAgreement(with: pub)
        case .software(let k): return try k.sharedSecretFromKeyAgreement(with: pub)
        }
    }

    /// Short human-comparable fingerprint, matches the web page's. With a
    /// post-quantum key it covers both keys (SHA-384 of the P-256 key and the
    /// ML-KEM key's hash); classical-only pairings keep the old SHA-256 form.
    func fingerprint(pq: PQKey?) -> String { Self.fingerprint(of: publicKey, kemHash: pq?.hash) }

    static func fingerprint(of pub: Data, kemHash: Data? = nil) -> String {
        let digest = kemHash.map { Data(SHA384.hash(data: pub + $0)) } ?? Data(SHA256.hash(data: pub))
        let hex = digest.prefix(8).map { String(format: "%02X", $0) }.joined()
        return stride(from: 0, to: hex.count, by: 4).map {
            let s = hex.index(hex.startIndex, offsetBy: $0)
            return String(hex[s..<hex.index(s, offsetBy: 4)])
        }.joined(separator: "-")
    }
}

/// The post-quantum half of a receiver's key: ML-KEM-1024 (FIPS 203), in the
/// Secure Enclave when there is one. Needs macOS / iOS 26 or later; on older
/// systems receivers keep only the P-256 key and senders use the classical format.
final class PQKey {
    private let impl: Any
    /// The 1568-byte ML-KEM-1024 public (encapsulation) key; senders fetch it from the relay.
    let publicKey: Data
    let serialized: Data
    let isHardwareBacked: Bool

    private init(impl: Any, publicKey: Data, serialized: Data, hardware: Bool) {
        self.impl = impl; self.publicKey = publicKey; self.serialized = serialized; isHardwareBacked = hardware
    }

    static var isSupported: Bool {
        if #available(macOS 26, iOS 26, *) { return true }
        return false
    }

    /// SHA-384 of the public key: what pairing links carry, so a relay can't swap the key.
    var hash: Data { Data(SHA384.hash(data: publicKey)) }

    static func generate() -> PQKey? {
        guard #available(macOS 26, iOS 26, *) else { return nil }
        if SecureEnclave.isAvailable, let k = try? SecureEnclave.MLKEM1024.PrivateKey() {
            return PQKey(impl: k, publicKey: k.publicKey.rawRepresentation,
                         serialized: Data([1]) + k.dataRepresentation, hardware: true)
        }
        guard let k = try? MLKEM1024.PrivateKey() else { return nil }
        return PQKey(impl: k, publicKey: k.publicKey.rawRepresentation,
                     serialized: Data([0]) + k.integrityCheckedRepresentation, hardware: false)
    }

    convenience init?(serialized d: Data) {
        guard #available(macOS 26, iOS 26, *), let tag = d.first else { return nil }
        let rest = Data(d.dropFirst())
        if tag == 1, let k = try? SecureEnclave.MLKEM1024.PrivateKey(dataRepresentation: rest) {
            self.init(impl: k, publicKey: k.publicKey.rawRepresentation, serialized: d, hardware: true)
        } else if tag == 0, let k = try? MLKEM1024.PrivateKey(integrityCheckedRepresentation: rest) {
            self.init(impl: k, publicKey: k.publicKey.rawRepresentation, serialized: d, hardware: false)
        } else {
            return nil
        }
    }

    func decapsulate(_ ciphertext: Data) throws -> SymmetricKey {
        if #available(macOS 26, iOS 26, *) {
            if let k = impl as? SecureEnclave.MLKEM1024.PrivateKey { return try k.decapsulate(ciphertext) }
            if let k = impl as? MLKEM1024.PrivateKey { return try k.decapsulate(ciphertext) }
        }
        throw EnvelopeError.needsPostQuantumKey
    }
}

/// Where senders get a receiver's ML-KEM key: the relay keeps it next to the
/// inbox. The pairing link carries its SHA-384, so a relay can't substitute one.
enum KeyDirectory {
    private static func url(_ server: URL, _ inbox: String) -> URL {
        var base = server.absoluteString
        if !base.hasSuffix("/") { base += "/" }
        return URL(string: base + "api/inboxes/\(inbox)/key")!
    }

    static func publish(_ key: PQKey, server: URL, inbox: String, recvToken: String) async throws {
        var req = URLRequest(url: url(server, inbox), timeoutInterval: 30)
        req.httpMethod = "PUT"
        req.setValue(recvToken, forHTTPHeaderField: "X-Recv-Token")
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let (_, resp) = try await URLSession.shared.upload(for: req, from: key.publicKey)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            throw NSError(domain: "Pigeon", code: code, userInfo: [NSLocalizedDescriptionKey:
                code == 404 || code == 405 ? "the relay needs updating for post-quantum keys" : "relay said \(code)"])
        }
    }

    private static let cache = NSCache<NSString, NSData>()

    /// The receiver's ML-KEM key, checked against the hash from its pairing link.
    static func fetch(server: URL, inbox: String, sendToken: String, expectedHash: Data) async throws -> Data {
        let cacheKey = (inbox + "." + expectedHash.base64URL) as NSString
        if let hit = cache.object(forKey: cacheKey) { return hit as Data }
        var req = URLRequest(url: url(server, inbox), timeoutInterval: 30)
        req.setValue(sendToken, forHTTPHeaderField: "X-Send-Token")
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw NSError(domain: "Pigeon", code: 0, userInfo: [NSLocalizedDescriptionKey: "couldn't get the receiver's post-quantum key"])
        }
        guard Data(SHA384.hash(data: data)) == expectedHash else {
            throw NSError(domain: "Pigeon", code: 0, userInfo: [NSLocalizedDescriptionKey:
                "the receiver's post-quantum key doesn't match its pairing link. Pair again."])
        }
        cache.setObject(data as NSData, forKey: cacheKey)
        return data
    }
}

/// A decrypted item as sent by the web page.
struct Payload {
    /// `pair` carries the sender's own pairing link, so the receiver can send back (two-way).
    enum Kind: String { case text, file, pair }
    let kind: Kind
    let from: String
    let sentAt: Date
    let name: String?
    let mimeType: String?
    /// For pairing requests: what's asking ("iphone", "ipad"; nil for a Mac).
    var device: String? = nil
    let body: Data
}

enum EnvelopeError: Error { case malformed, badHeader, needsPostQuantumKey }

/// What a sender encrypts to: the receiver's P-256 key and, for post-quantum
/// pairings, its ML-KEM-1024 key (already checked against the pairing link).
struct Recipient {
    var p256: Data
    var kem: Data? = nil
}

/// Two formats; receivers open both, senders use WD2 whenever they can.
///
/// WD1 (classical):
///   Envelope:  "WD1" | ephemeralPub(65) | iv(12) | ciphertext | tag(16)
///   Key:       HKDF-SHA256(ECDH(receiverPriv, ephemeralPub), salt: ephemeralPub||receiverPub, info: "pigeon v1")
///   AAD:       "WD1" | ephemeralPub
///
/// WD2 (hybrid post-quantum: safe while either ML-KEM-1024 or P-256 holds):
///   Envelope:  "WD2" | ephemeralPub(65) | mlkemCiphertext(1568) | iv(12) | ciphertext | tag(16)
///   Key:       HKDF-SHA384(ikm: mlkemSecret || ecdhSecret,
///                          salt: SHA-384("WD2" | ephemeralPub | mlkemCiphertext | receiverPub | SHA-384(receiverKemPub)),
///                          info: "pigeon v2") -> 32 bytes for AES-256-GCM
///   AAD:       "WD2" | ephemeralPub | mlkemCiphertext
///
/// Plaintext (both): u32be(headerLen) | header JSON | body
enum Envelope {
    static let magic = Data("WD1".utf8)
    static let info = Data("pigeon v1".utf8)
    static let magic2 = Data("WD2".utf8)
    static let info2 = Data("pigeon v2".utf8)
    static let kemCiphertextSize = 1568

    static func open(_ env: Data, with key: ReceiverKey, pq: PQKey? = nil) throws -> Payload {
        let d = Data(env) // rebase indices to 0
        if d.prefix(3) == magic2 {
            guard let pq else { throw EnvelopeError.needsPostQuantumKey }
            let head = 3 + 65 + kemCiphertextSize
            guard d.count >= head + 12 + 16 else { throw EnvelopeError.malformed }
            let eph = d.subdata(in: 3..<68)
            let kemCT = d.subdata(in: 68..<head)
            let iv = d.subdata(in: head..<(head + 12))
            let ct = d.subdata(in: (head + 12)..<(d.count - 16))
            let tag = d.subdata(in: (d.count - 16)..<d.count)
            let ecdh = try key.sharedSecret(with: try P256.KeyAgreement.PublicKey(x963Representation: eph))
            let sym = hybridKey(kem: try pq.decapsulate(kemCT), ecdh: ecdh, eph: eph, kemCT: kemCT,
                                recipient: key.publicKey, kemHash: pq.hash)
            let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: iv), ciphertext: ct, tag: tag)
            return try parse(try AES.GCM.open(box, using: sym, authenticating: magic2 + eph + kemCT))
        }
        guard d.count >= 3 + 65 + 12 + 16, d.prefix(3) == magic else { throw EnvelopeError.malformed }
        let eph = d.subdata(in: 3..<68)
        let iv = d.subdata(in: 68..<80)
        let ct = d.subdata(in: 80..<(d.count - 16))
        let tag = d.subdata(in: (d.count - 16)..<d.count)

        let ephPub = try P256.KeyAgreement.PublicKey(x963Representation: eph)
        let secret = try key.sharedSecret(with: ephPub)
        let sym = secret.hkdfDerivedSymmetricKey(
            using: SHA256.self, salt: eph + key.publicKey, sharedInfo: info, outputByteCount: 32)
        let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: iv), ciphertext: ct, tag: tag)
        let pt = try AES.GCM.open(box, using: sym, authenticating: magic + eph)
        return try parse(pt)
    }

    static func hybridKey(kem: SymmetricKey, ecdh: SharedSecret, eph: Data, kemCT: Data,
                          recipient: Data, kemHash: Data) -> SymmetricKey {
        var ikm = kem.withUnsafeBytes { Data($0) }
        ikm += ecdh.withUnsafeBytes { Data($0) }
        let salt = Data(SHA384.hash(data: magic2 + eph + kemCT + recipient + kemHash))
        return HKDF<SHA384>.deriveKey(inputKeyMaterial: SymmetricKey(data: ikm), salt: salt,
                                      info: info2, outputByteCount: 32)
    }

    /// Encrypts in pieces, so callers can write them to a file or join them:
    /// the envelope is `prefix + box.ciphertext + box.tag`. Uses WD2 when the
    /// recipient has a post-quantum key and this OS has ML-KEM, else WD1.
    static func sealParts(header: [String: Any], body: Data, to r: Recipient) throws -> (prefix: Data, box: AES.GCM.SealedBox) {
        let recipient = try P256.KeyAgreement.PublicKey(x963Representation: r.p256)
        let eph = P256.KeyAgreement.PrivateKey()
        let ephPub = eph.publicKey.x963Representation
        let ecdh = try eph.sharedSecretFromKeyAgreement(with: recipient)
        let h = try JSONSerialization.data(withJSONObject: header)
        let len = Data([UInt8(h.count >> 24 & 0xff), UInt8(h.count >> 16 & 0xff), UInt8(h.count >> 8 & 0xff), UInt8(h.count & 0xff)])
        let nonce = AES.GCM.Nonce()
        let nonceData = nonce.withUnsafeBytes { Data($0) }
        if let kemPub = r.kem, #available(macOS 26, iOS 26, *) {
            let enc = try MLKEM1024.PublicKey(rawRepresentation: kemPub).encapsulate()
            let sym = hybridKey(kem: enc.sharedSecret, ecdh: ecdh, eph: ephPub, kemCT: enc.encapsulated,
                                recipient: r.p256, kemHash: Data(SHA384.hash(data: kemPub)))
            let box = try AES.GCM.seal(len + h + body, using: sym, nonce: nonce, authenticating: magic2 + ephPub + enc.encapsulated)
            return (magic2 + ephPub + enc.encapsulated + nonceData, box)
        }
        let sym = ecdh.hkdfDerivedSymmetricKey(using: SHA256.self, salt: ephPub + r.p256, sharedInfo: info, outputByteCount: 32)
        let box = try AES.GCM.seal(len + h + body, using: sym, nonce: nonce, authenticating: magic + ephPub)
        return (magic + ephPub + nonceData, box)
    }

    /// Encrypt to a recipient (same formats the web page produces).
    static func seal(header: [String: Any], body: Data, to r: Recipient) throws -> Data {
        let (prefix, box) = try sealParts(header: header, body: body, to: r)
        return prefix + box.ciphertext + box.tag
    }

    private static func parse(_ pt: Data) throws -> Payload {
        guard pt.count >= 4 else { throw EnvelopeError.badHeader }
        let hlen = Int(pt[0]) << 24 | Int(pt[1]) << 16 | Int(pt[2]) << 8 | Int(pt[3])
        guard hlen > 0, hlen <= 16_384, pt.count >= 4 + hlen else { throw EnvelopeError.badHeader }
        let headerData = pt.subdata(in: 4..<(4 + hlen))
        guard let h = try JSONSerialization.jsonObject(with: headerData) as? [String: Any],
              let kind = Payload.Kind(rawValue: h["kind"] as? String ?? "") else { throw EnvelopeError.badHeader }
        let ts = (h["ts"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) } ?? Date()
        let from = String((h["from"] as? String ?? "Unknown").prefix(40))
        return Payload(kind: kind, from: from, sentAt: ts,
                       name: h["name"] as? String, mimeType: h["type"] as? String,
                       device: (h["device"] as? String).map { String($0.prefix(20)) },
                       body: pt.subdata(in: (4 + hlen)..<pt.count))
    }
}

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func random(_ n: Int) -> Data {
        var d = Data(count: n)
        let ok = d.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, n, $0.baseAddress!) }
        precondition(ok == errSecSuccess)
        return d
    }
}
