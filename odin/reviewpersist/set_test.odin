#+test
package reviewpersist

import "core:testing"

@(test)
set_valid_accepts_only_canonical_bytes :: proc(t: ^testing.T) {
	one := Finding{rule = "r1", location = "a/one", severity = .High, defect = "d1"}
	two := Finding{rule = "r2", location = "b/two", severity = .Low, defect = "d2"}
	forward, forward_digest, err := canonical_set({one, two, one})
	defer delete(forward)
	testing.expect_value(t, err, Finding_Error.None)
	reversed, reversed_digest, other := canonical_set({two, one})
	defer delete(reversed)
	testing.expect_value(t, other, Finding_Error.None)
	testing.expect(t, string(forward) == string(reversed) && forward_digest == reversed_digest)

	digest, ok := set_valid(forward)
	testing.expect(t, ok && digest == forward_digest && digest == set_digest(forward))
	testing.expect(t, forward_digest != Digest{})
}

@(test)
set_valid_rejects_each_noncanonical_edit :: proc(t: ^testing.T) {
	one := Finding{rule = "r", location = "a/b", severity = .High, defect = "d"}
	two := Finding{rule = "s", location = "a/b", severity = .High, defect = "d"}
	set, _, err := canonical_set({one, two})
	defer delete(set)
	testing.expect_value(t, err, Finding_Error.None)
	_, base := set_valid(set)
	testing.expect(t, base)

	for i in 0 ..< len(set) {
		damaged := make([]u8, len(set))
		copy(damaged, set)
		damaged[i] ~= 0x80
		if _, accepted := set_valid(damaged); accepted {
			// Only a flip that keeps the tuples valid and ordered may pass,
			// and it still has to change the digest.
			sum, _ := set_valid(damaged)
			testing.expectf(t, sum != set_digest(set), "flip at %d kept the digest", i)
		}
		delete(damaged)
	}

	_, short := set_valid(set[:len(set)-1])
	testing.expect(t, !short)
	longer := make([]u8, len(set) + 1)
	defer delete(longer)
	copy(longer, set)
	_, extra := set_valid(longer)
	testing.expect(t, !extra)
	_, empty := set_valid(nil)
	testing.expect(t, !empty)

	// Swapping the two tuples breaks the strict byte order.
	split := 8 + get32(set[4:])
	swapped := make([]u8, len(set))
	defer delete(swapped)
	copy(swapped, set[:4])
	copy(swapped[4:], set[split:])
	copy(swapped[4 + len(set) - split:], set[4:split])
	_, ordered := set_valid(swapped)
	testing.expect(t, !ordered)
	// Repeating one tuple twice is not canonical either.
	doubled := make([]u8, 4 + 2 * (split - 4))
	defer delete(doubled)
	copy(doubled, set[:4])
	doubled[0] = 2
	copy(doubled[4:], set[4:split])
	copy(doubled[split:], set[4:split])
	_, repeated := set_valid(doubled)
	testing.expect(t, !repeated)
}
