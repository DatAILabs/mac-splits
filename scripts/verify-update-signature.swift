// Checks an update archive's EdDSA signature against the public update key the app carries, so scripts/release.sh never
// publishes an update that installed copies would reject (signed with another key than the one built into the app).
//
// Usage: swift scripts/verify-update-signature.swift <public key, base64> <signature, base64> <archive>
// Exits 0 when the signature is valid for the archive, 1 when it is not, and 2 when the arguments cannot be read.
import CryptoKit
import Foundation

let arguments = CommandLine.arguments
guard arguments.count == 4,
      let keyData = Data(base64Encoded: arguments[1]),
      let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData),
      let signature = Data(base64Encoded: arguments[2]),
      let archive = FileManager.default.contents(atPath: arguments[3])
else {
    FileHandle.standardError.write(Data("usage: verify-update-signature.swift <public key> <signature> <archive>\n".utf8))
    exit(2)
}
exit(key.isValidSignature(signature, for: archive) ? 0 : 1)
