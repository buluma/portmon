import CryptoKit
import Foundation

// Prints the EdDSA signature Sparkle expects for an update: sign-update.swift <dmg>.
// The exported key comes from SPARKLE_PRIVATE_KEY, never the command line, where other
// processes could read it.
//
// Sparkle's own sign_update does the same, but it is third-party code, and the runner that
// holds the key doesn't run any.

guard
    CommandLine.arguments.count == 2,
    let archive = FileManager.default.contents(atPath: CommandLine.arguments[1])
else {
    FileHandle.standardError.write(Data("error: could not read the update\n".utf8))
    exit(1)
}

guard
    let encoded = ProcessInfo.processInfo.environment["SPARKLE_PRIVATE_KEY"],
    let seed = Data(base64Encoded: encoded.trimmingCharacters(in: .whitespacesAndNewlines)),
    let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed),
    let signature = try? key.signature(for: archive)
else {
    FileHandle.standardError.write(Data("error: SPARKLE_PRIVATE_KEY is not a valid update key\n".utf8))
    exit(1)
}

print(signature.base64EncodedString())
