// Ed25519 signatures for Sparkle updates, without third-party code.
//
//   swift scripts/update-signature.swift create PRIVATE_FILE      new key; prints the public key
//   swift scripts/update-signature.swift sign FILE                key in $SPARKLE_PRIVATE_KEY; prints the signature
//   swift scripts/update-signature.swift verify PUBLIC SIGNATURE FILE
//   swift scripts/update-signature.swift sign-feed FILE           adds the signature to the end of an update feed
//   swift scripts/update-signature.swift verify-feed PUBLIC FILE
import CryptoKit
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}
func read(_ path: String) -> Data {
    guard let data = FileManager.default.contents(atPath: path) else { fail("Cannot read \(path)") }
    return data
}

func privateKey() -> Curve25519.Signing.PrivateKey {
    let text = (ProcessInfo.processInfo.environment["SPARKLE_PRIVATE_KEY"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    guard let seed = Data(base64Encoded: text), let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed) else {
        fail("SPARKLE_PRIVATE_KEY is not a valid key")
    }
    return key
}
func publicKey(_ text: String) -> Curve25519.Signing.PublicKey {
    guard let raw = Data(base64Encoded: text), let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw) else { fail("Not a valid public key") }
    return key
}

// Sparkle reads a feed's signature from a comment at its end. It covers every byte before that comment.
let feedMark = Data("<!-- sparkle-signatures:\n".utf8)
func feedBlock(_ signature: String, length: Int) -> Data {
    feedMark + Data("edSignature: \(signature)\nlength: \(length)\n-->\n".utf8)
}

let arguments = Array(CommandLine.arguments.dropFirst())
switch (arguments.first, arguments.count) {
case ("create"?, 2):
    let path = arguments[1]
    guard !FileManager.default.fileExists(atPath: path) else { fail("\(path) already exists") }
    let key = Curve25519.Signing.PrivateKey()
    guard FileManager.default.createFile(atPath: path, contents: Data(key.rawRepresentation.base64EncodedString().utf8),
                                         attributes: [.posixPermissions: 0o600]) else { fail("Cannot write \(path)") }
    print(key.publicKey.rawRepresentation.base64EncodedString())
case ("sign"?, 2):
    guard let signature = try? privateKey().signature(for: read(arguments[1])) else { fail("Cannot sign \(arguments[1])") }
    print(signature.base64EncodedString())
case ("verify"?, 4):
    guard let signature = Data(base64Encoded: arguments[2]) else { fail("Not a valid signature") }
    guard publicKey(arguments[1]).isValidSignature(signature, for: read(arguments[3])) else { fail("The update signature does not match the public key") }
    print("The update signature matches the public key.")
case ("sign-feed"?, 2):
    let feed = read(arguments[1])
    guard feed.range(of: feedMark) == nil else { fail("The update feed is already signed") }
    guard let signature = try? privateKey().signature(for: feed) else { fail("Cannot sign \(arguments[1])") }
    do { try (feed + feedBlock(signature.base64EncodedString(), length: feed.count)).write(to: URL(fileURLWithPath: arguments[1]), options: .atomic) }
    catch { fail("Cannot write \(arguments[1])") }
case ("verify-feed"?, 3):
    let signed = read(arguments[2])
    guard let mark = signed.range(of: feedMark, options: .backwards) else { fail("The update feed is not signed") }
    let feed = Data(signed[..<mark.lowerBound])
    let line = String(decoding: signed[mark.upperBound...].prefix { $0 != 10 }, as: UTF8.self)
    let text = line.replacingOccurrences(of: "edSignature: ", with: "")
    // Stricter than Sparkle: nothing may differ from what sign-feed writes, and nothing may follow it.
    guard let signature = Data(base64Encoded: text), signed == feed + feedBlock(text, length: feed.count) else { fail("The signature of the update feed is malformed") }
    guard publicKey(arguments[1]).isValidSignature(signature, for: feed) else { fail("The signature of the update feed does not match the public key") }
    print("The signature of the update feed matches the public key.")
default:
    fail("usage: update-signature.swift create PRIVATE_FILE | sign FILE | verify PUBLIC SIGNATURE FILE | sign-feed FILE | verify-feed PUBLIC FILE")
}
