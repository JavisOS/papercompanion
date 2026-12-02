import CryptoKit
import Foundation

func stop(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

let arguments = CommandLine.arguments
guard arguments.count == 5,
      let rawPublicKey = Data(base64Encoded: arguments[1]),
      let archiveSignature = Data(base64Encoded: arguments[4]) else {
    stop("Usage: verify-update.swift PUBLIC_KEY APPCAST ZIP ZIP_SIGNATURE")
}

let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: rawPublicKey)
let feed = try Data(contentsOf: URL(fileURLWithPath: arguments[2]))
let marker = Data("<!-- sparkle-signatures:\n".utf8)
// Sparkle 2.10.1 appends the feed signature in an XML comment.
guard let trailerStart = feed.range(of: marker, options: .backwards),
      let trailer = String(data: feed[trailerStart.upperBound...], encoding: .utf8) else {
    stop("The Sparkle feed does not have a signature trailer.")
}
let lines = trailer.split(separator: "\n")
let signaturePrefix = "edSignature: "
let lengthPrefix = "length: "
let content = feed[..<trailerStart.lowerBound]
guard lines.count == 3, lines[0].hasPrefix(signaturePrefix),
      lines[1].hasPrefix(lengthPrefix), lines[2] == "-->",
      Int(lines[1].dropFirst(lengthPrefix.count)) == content.count,
      let feedSignature = Data(base64Encoded: String(lines[0].dropFirst(signaturePrefix.count))),
      publicKey.isValidSignature(feedSignature, for: content) else {
    stop("The appcast signature is invalid.")
}

let archive = try Data(contentsOf: URL(fileURLWithPath: arguments[3]), options: .mappedIfSafe)
guard publicKey.isValidSignature(archiveSignature, for: archive) else {
    stop("The ZIP signature is invalid.")
}
