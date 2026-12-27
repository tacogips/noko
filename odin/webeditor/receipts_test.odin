#+test
package webeditor

import "core:testing"

@(test)
receipt_routes_are_canonical :: proc(t: ^testing.T) {
	LABEL :: "r0123456789abcdef0123456789abcdef"
	POST :: "/api/v1/workflow-editor/recorded-launches/"
	GET :: "/api/v1/workflow-editor/receipts/"
	post := match("POST", POST + LABEL)
	read := match("GET", GET + LABEL)
	testing.expect(t, post.op == .Recorded_Start && text(&post.a) == LABEL && op_is_post(post.op))
	testing.expect(t, read.op == .Receipt_Read && text(&read.a) == LABEL && !op_is_post(read.op))
	for bad in ([6]string{"0123456789abcdef0123456789abcdef", "r0123456789ABCDEF0123456789abcdef",
	                      LABEL + "/x", LABEL + "?x", LABEL + "/", "r%30123456789abcdef0123456789abcdef"}) {
		// A fixed builder is unnecessary for the positive route checks. Here a
		// local array provides writable space for the deliberately invalid tails.
		buf: [128]u8
		n := copy(buf[:], GET)
		n += copy(buf[n:], bad)
		testing.expect(t, match("GET", string(buf[:n])).op == .None)
	}
	testing.expect(t, match("POST", GET + LABEL).op == .None)
	testing.expect(t, match("GET", POST + LABEL).op == .None)
}

@(test)
receipt_prefix_and_seal :: proc(t: ^testing.T) {
	r := Receipt{profile = small("team"), source = small("demo"), device = 1, inode = 2,
	             label = small("r0123456789abcdef0123456789abcdef")}
	for &ch in r.revision {ch = 'a'}
	testing.expect(t, !receipt_issue(&r, 2, 0, "choose", "pick"))
	testing.expect(t, receipt_issue(&r, 1, 0, "choose", "pick"))
	testing.expect(t, !receipt_stop(&r))
	testing.expect(t, !receipt_settle(&r, 2, .Succeeded, .Open))
	testing.expect(t, receipt_settle(&r, 1, .Succeeded, .Open))
	testing.expect(t, !receipt_settle(&r, 1, .Failed, .Failed))
	testing.expect(t, !receipt_issue(&r, 2, 0, "tail", "pick"))
	testing.expect(t, !receipt_issue(&r, 2, 1, "choose", "pick"))
	testing.expect(t, receipt_issue(&r, 2, 1, "tail", "pick"))
	testing.expect(t, receipt_settle(&r, 2, .Succeeded, .Succeeded))
	testing.expect(t, !receipt_issue(&r, 3, 2, "later", "pick"))
	testing.expect(t, !receipt_stop(&r))
	buf: [RECEIPT_LIMIT]u8
	n, sum, encoded := receipt_encode(&r, buf[:])
	if !testing.expect(t, encoded) {return}
	round: Receipt
	decoded_sum, ok := receipt_decode(buf[:n], &round)
	testing.expect(t, ok && decoded_sum == sum && round == r)
	testing.expect(t, receipt_binding(&round, 0, "team", 1, 3) == .Corrupt)
	testing.expect(t, receipt_binding(&round, 0, "team", 1, 2) == .Ok)
	seal := receipt_seal(sum)
	testing.expect(t, receipt_seal_matches(seal[:], decoded_sum))
	testing.expect(t, !receipt_seal_matches(seal[:len(seal) - 1], decoded_sum))
	testing.expect(t, receipt_state(&round, false, true) == "uncertain" && receipt_outcome(&round, 1, false) == .Pending)
	testing.expect(t, receipt_state(&round, true, false) == "succeeded" && receipt_outcome(&round, 1, true) == .Succeeded)
	_, truncated := receipt_decode(buf[:n - 1], &round)
	testing.expect(t, !truncated)
	buf[n] = 1
	_, trailing := receipt_decode(buf[:n + 1], &round)
	testing.expect(t, !trailing)
	// Recomputing the digest cannot legitimize an internally impossible prefix.
	row_start := RECEIPT_FIXED - REVISION_LEN + 3 + r.label.n + r.profile.n + r.source.n
	buf[row_start + 4] = u8(Outcome.Failed)
	fixed := digest({"editor receipt snapshot v1", string(buf[:n - REVISION_LEN])})
	copy(buf[n - REVISION_LEN:n], fixed[:])
	_, inconsistent := receipt_decode(buf[:n], &round)
	testing.expect(t, !inconsistent)
	r.rows[0].outcome = .Failed
	_, _, invalid := receipt_encode(&r, buf[:])
	testing.expect(t, !invalid)
}

@(test)
receipt_room_has_two_bounds :: proc(t: ^testing.T) {
	testing.expect(t, receipt_room(0, 0))
	testing.expect(t, receipt_room(127, 32544))
	testing.expect(t, !receipt_room(128, 32544))
	testing.expect(t, !receipt_room(127, 32545))
	testing.expect(t, !receipt_room(max(u64), max(u64)))
}
