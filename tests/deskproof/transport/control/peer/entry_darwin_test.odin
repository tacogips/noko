package main

import "core:testing"

@(test)
deskproof_session :: proc(t: ^testing.T) {
	testing.expect_value(t, serve(.Approval), 0)
}
