import CryptoKit
import Foundation

// Checks an update the way an installed copy will: usage is
// verify-update.swift <dmg> <base64 signature> <base64 public key>.

let arguments = CommandLine.arguments
guard
    arguments.count == 4,
    let archive = FileManager.default.contents(atPath: arguments[1]),
    let signature = Data(base64Encoded: arguments[2]),
    let rawKey = Data(base64Encoded: arguments[3]),
    let key = try? Curve25519.Signing.PublicKey(rawRepresentation: rawKey)
else {
    FileHandle.standardError.write(Data("error: could not read the update, signature or public key\n".utf8))
    exit(1)
}

guard key.isValidSignature(signature, for: archive) else {
    FileHandle.standardError.write(Data("error: the signature doesn't match the app's public key, so installed copies would refuse this update\n".utf8))
    exit(1)
}

print("Signature matches the app's public key")
