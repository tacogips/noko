#+build darwin
// Test-only publisher with a fixed synthetic key. Signs standard input and
// prints the public key and the signature as hex lines.
package main

import "core:crypto/ed25519"
import "core:fmt"
import "core:sys/posix"

main :: proc() {
	seed: [32]u8
	for &b, i in seed {b = u8(i + 1)}
	private: ed25519.Private_Key
	if !ed25519.private_key_set_bytes(&private, seed[:]) {posix.exit(1)}
	public: ed25519.Public_Key
	ed25519.public_key_set_priv(&public, &private)
	key: [32]u8
	ed25519.public_key_bytes(&public, key[:])

	message: [4096]u8
	n := 0
	for n < len(message) {
		got := posix.read(posix.STDIN_FILENO, raw_data(message[n:]), uint(len(message) - n))
		if got < 0 {posix.exit(1)}
		if got == 0 {break}
		n += int(got)
	}
	signature: [64]u8
	ed25519.sign(&private, message[:n], signature[:])
	for b in key {fmt.printf("%02x", b)}
	fmt.println()
	for b in signature {fmt.printf("%02x", b)}
	fmt.println()
}
