#+build darwin
package main

import "core:testing"

@(test)
deskproof_session :: proc(t: ^testing.T) {
	testing.expect(t, deskproof_serve())
}
