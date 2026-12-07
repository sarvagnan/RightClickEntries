// Prints a throwaway Ed25519 key pair for the VM's update checks (scripts/vm-check.sh): the private
// seed on the first line, in the format Sparkle's `sign_update --ed-key-file` reads, and the public
// key (SUPublicEDKey) on the second. A new pair every run, kept only in the run's temporary folder;
// never the release key, which lives in the owner's login keychain.
import CryptoKit
import Foundation

let key = Curve25519.Signing.PrivateKey()
print(key.rawRepresentation.base64EncodedString())
print(key.publicKey.rawRepresentation.base64EncodedString())
