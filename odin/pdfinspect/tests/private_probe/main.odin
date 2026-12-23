package main

// This program must NOT compile. The first line uses an exported name and is
// fine. The second names a private parser helper, which the compiler refuses.
// tests/boundary.py checks that the refusal names exactly that helper.

import pdfinspect "../.."

main :: proc() {
	_ = pdfinspect.admit(0, 0, 0)
	_ = pdfinspect.parse_value
}
