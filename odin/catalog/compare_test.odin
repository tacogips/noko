#+test
package catalog

import "core:testing"

@(test)
compare_splice_reconstructs_binary :: proc(t: ^testing.T) {
 left := []u8{0, 255, 1, 2, 0, 9}
 right := []u8{0, 255, 7, 0, 9}
 prefix, suffix, removed, inserted := compare_bytes(left, right)
 testing.expect(t, prefix == 2 && suffix == 2)
 testing.expect(t, len(removed) == 2 && len(inserted) == 1 && inserted[0] == 7)
 rebuilt := [5]u8{}
 copy(rebuilt[:prefix], left[:prefix])
 copy(rebuilt[prefix:], inserted)
 copy(rebuilt[prefix+len(inserted):], left[len(left)-suffix:])
 for b, i in rebuilt { testing.expect(t, b == right[i]) }
 p, s, old, new := compare_bytes(left, left)
 testing.expect(t, p == len(left) && s == 0 && len(old) == 0 && len(new) == 0)
}
