// Checks Sparkle signatures against the public key Porto 1.0 shipped with, so
// a release never goes out signed by the wrong Keychain key. Only copies of
// 1.0 read these signatures; see scripts/legacy-appcast.sh.
//
//   swift scripts/verify-update-signature.swift <public key> <archive> <sign_update output>
//   swift scripts/verify-update-signature.swift --feed <public key> <appcast.xml>
import CryptoKit
import Foundation

func fail(_ message: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

func publicKey(_ text: String) -> Curve25519.Signing.PublicKey {
    guard let data = Data(base64Encoded: text), let key = try? Curve25519.Signing.PublicKey(rawRepresentation: data) else {
        fail("The public key isn't a base64 Ed25519 key.")
    }
    return key
}

let arguments = CommandLine.arguments
if arguments.count == 4, arguments[1] == "--feed" {
    // A signed feed ends in a comment that names the signature and how many
    // of the file's first bytes it covers.
    let key = publicKey(arguments[2])
    guard let feed = FileManager.default.contents(atPath: arguments[3]) else { fail("Can't read \(arguments[3]).") }
    let text = String(decoding: feed, as: UTF8.self)
    guard let comment = text.range(of: "<!-- sparkle-signatures:", options: .backwards) else { fail("The feed isn't signed.") }
    let fields = text[comment.upperBound...]
    func field(_ name: String) -> String? {
        fields.range(of: #"\#(name): *([^\n]+)"#, options: .regularExpression)
            .map { String(fields[$0].dropFirst(name.count + 1)).trimmingCharacters(in: .whitespaces) }
    }
    guard let signature = field("edSignature").flatMap({ Data(base64Encoded: $0) }),
          let length = field("length").flatMap({ Int($0) }), length > 0, length <= feed.count else {
        fail("The feed's signature can't be read.")
    }
    guard key.isValidSignature(signature, for: feed.prefix(length)) else {
        fail("The feed's signature doesn't match the public key. Check SPARKLE_PUBLIC_KEY and the signing key.")
    }
    // Everything a client reads is under the signature: only the comment follows it.
    guard String(decoding: feed.dropFirst(length), as: UTF8.self).hasPrefix("<!-- sparkle-signatures:") else {
        fail("The feed has content its signature doesn't cover.")
    }
    print("Feed signature matches the public key.")
    exit(0)
}

guard arguments.count == 4 else {
    fail("usage: verify-update-signature.swift <public key> <archive> <signature>\n       verify-update-signature.swift --feed <public key> <appcast.xml>", code: 64)
}
// sign_update -p prints just the base64 signature; accept its full output too.
let printed = arguments[3]
let signatureText = printed.range(of: #"sparkle:edSignature="([^"]+)""#, options: .regularExpression)
    .map { String(printed[$0].dropFirst(21).dropLast()) } ?? printed.trimmingCharacters(in: .whitespacesAndNewlines)

let key = publicKey(arguments[1])
guard let signature = Data(base64Encoded: signatureText) else { fail("The signature isn't base64.") }
guard let archive = FileManager.default.contents(atPath: arguments[2]) else { fail("Can't read \(arguments[2]).") }
guard key.isValidSignature(signature, for: archive) else {
    fail("The archive's signature doesn't match the public key. Check SPARKLE_PUBLIC_KEY and the signing key.")
}
print("Update signature matches the public key.")
