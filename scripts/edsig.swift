// Checks an EdDSA (Ed25519) signature with a public key, independently of Sparkle.
//   swift scripts/edsig.swift <file> <base64 signature> <base64 SUPublicEDKey>
import CryptoKit
import Foundation

let args = CommandLine.arguments
guard args.count == 4, let data = FileManager.default.contents(atPath: args[1]),
      let signature = Data(base64Encoded: args[2]), let raw = Data(base64Encoded: args[3]),
      let key = try? Curve25519.Signing.PublicKey(rawRepresentation: raw) else {
    FileHandle.standardError.write(Data("usage: edsig.swift <file> <signature> <public key>\n".utf8))
    exit(2)
}
guard key.isValidSignature(signature, for: data) else {
    FileHandle.standardError.write(Data("EdDSA signature does NOT match SUPublicEDKey\n".utf8))
    exit(1)
}
print("EdDSA signature matches SUPublicEDKey")
