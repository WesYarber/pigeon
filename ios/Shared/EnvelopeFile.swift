import CryptoKit
import Foundation

extension Envelope {
    /// Same formats as `seal(header:body:to:)` (see mac/Sources/Crypto.swift), but
    /// writes the envelope straight to a file instead of assembling one more
    /// full-size copy in memory, which matters inside the Share extension.
    static func seal(header: [String: Any], body: Data, to recipient: Recipient, into file: URL) throws {
        let (prefix, box) = try sealParts(header: header, body: body, to: recipient)
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let out = try FileHandle(forWritingTo: file)
        defer { try? out.close() }
        try out.write(contentsOf: prefix)
        try out.write(contentsOf: box.ciphertext)
        try out.write(contentsOf: box.tag)
    }
}
