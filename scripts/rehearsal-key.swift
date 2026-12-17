// A throwaway EdDSA (Ed25519) key pair for update rehearsals, never the release key.
//   swift scripts/rehearsal-key.swift <private key file>
// Writes the private key (base64 of its 32-byte seed, the format sign_update's --ed-key-file
// reads) to a new file with mode 0600 and prints the public key for SUPublicEDKey.
import CryptoKit
import Foundation

let args = CommandLine.arguments
guard args.count == 2 else {
    FileHandle.standardError.write(Data("usage: rehearsal-key.swift <private key file>\n".utf8))
    exit(2)
}
let key = Curve25519.Signing.PrivateKey()
let fd = open(args[1], O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
guard fd >= 0 else {
    FileHandle.standardError.write(Data("could not create \(args[1])\n".utf8))
    exit(1)
}
let text = Data(key.rawRepresentation.base64EncodedString().utf8)
let written = text.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
close(fd)
guard written == text.count else { exit(1) }
print(key.publicKey.rawRepresentation.base64EncodedString())
