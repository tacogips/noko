#+test
package runstore

import "core:crypto/sha2"
import "core:testing"
import rp "../reviewpersist"
import rs "../runstate"

// Legacy byte golden for the header and seal of an untargeted journal. The
// bytes are written out here field by field and hashed with sha2 directly, so
// a change in the encoder cannot move the expectation with it.

@(private = "file")
sha :: proc(data: []u8) -> (sum: [32]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	sha2.final(&ctx, sum[:])
	return
}

@(test)
target_legacy_image_bytes_are_unchanged :: proc(t: ^testing.T) {
	header := rs.Review_Header{
		base = {identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 16, deadline_ms = 1000},
		steps = {1, 2, 3, 4}, contract = {0 = 3},
		max_visits = rp.MAX_VISITS, max_equal = rp.MAX_EQUAL, device = 5, inode = 6,
	}
	image, built := encode_review_image(header, nil)
	defer delete(image)
	if !testing.expect(t, built && len(image) == 216 + SEAL_BYTES && SEAL_BYTES == 80) {return}

	want: [296]u8
	copy(want[0:8], "NOKORVW1")
	want[8] = 1
	want[10], want[11] = 0x47, 0x04 // Frame size 1095.
	want[12] = 7
	want[20], want[52] = 1, 2
	want[84] = 16
	want[96], want[97] = 0xe8, 0x03 // Deadline 1000.
	want[112], want[116], want[120], want[124] = 1, 2, 3, 4
	want[128] = 3
	want[160], want[164] = 4, 2
	want[168], want[176] = 5, 6
	digest := sha(want[:184])
	copy(want[184:216], digest[:])
	copy(want[216:224], "NOKORVE1")
	want[224] = 1
	copy(want[232:264], digest[:])
	seal := sha(want[216:264])
	copy(want[264:296], seal[:])

	testing.expect_value(t, string(image), string(want[:]))
}
