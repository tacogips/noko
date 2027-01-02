#+test
package managerpolicy

import "core:testing"

@(private = "file")
DIGEST :: "0000000000000000000000000000000000000000000000000000000000000000"

@(private = "file")
legacy :: proc(wire: Wire) -> Request {
	r := Request{op = .Send, run_id = 7, workflow = DIGEST, revision = 3, wire = wire}
	if wire.named { r.manager = "m" }
	if wire.keyed { r.key = "k" }
	if wire.texted { r.body = "hello" }
	return r
}

@(test)
test_wire_presence_is_recorded_and_recovered :: proc(t: ^testing.T) {
	seen: [32][512]u8
	lengths: [32]int
	for bits in 0 ..< 32 {
		wire := Wire{named = bits & 1 != 0, keyed = bits & 2 != 0, texted = bits & 4 != 0, actions = bits & 8 != 0, attachments = bits & 16 != 0}
		r := legacy(wire)
		testing.expect_value(t, shape(r), Code.None)
		n, ok := canonical(r, seen[bits][:])
		testing.expect(t, ok)
		lengths[bits] = n
		for other in 0 ..< bits {
			testing.expect(t, string(seen[other][:lengths[other]]) != string(seen[bits][:n]))
		}
		got, parsed := intent(seen[bits][:n])
		testing.expect(t, parsed)
		testing.expect_value(t, got, Intent{op = .Send, manager = r.manager, body = r.body, actions = wire.actions, attachments = wire.attachments})
		_, truncated := intent(seen[bits][:n - 1])
		testing.expect(t, !truncated)
	}
	// The launch revision is a fence, not part of the wire intent.
	a, b: [512]u8
	first := legacy({named = true, keyed = true, texted = true})
	later := first
	later.revision = 9
	an, _ := canonical(first, a[:])
	bn, _ := canonical(later, b[:])
	testing.expect(t, string(a[:an]) == string(b[:bn]))
	// A recorded command frame still recovers its payload.
	command := Request{op = .Send, run_id = 7, workflow = DIGEST, manager = "m", revision = 3, key = "k", body = "old"}
	cn, _ := canonical(command, a[:])
	got, parsed := intent(a[:cn])
	testing.expect(t, parsed)
	testing.expect_value(t, got, Intent{op = .Send, manager = "m", body = "old"})
}

@(test)
test_claim_resolution_and_wire_outcome :: proc(t: ^testing.T) {
	Case :: struct {
		named:     bool,
		holder:    Holder,
		elsewhere: bool,
		claim:     Claim,
		adopt:     bool,
	}
	cases := [?]Case{
		{true, .None, false, .Absent, false}, {false, .None, false, .Absent, false},
		{true, .Private, false, .Absent, true}, {false, .Private, false, .Same, false},
		{true, .Same_Name, false, .Same, false}, {true, .Other_Name, false, .Other, false},
		{false, .Other_Name, false, .Same, false}, {true, .None, true, .Other, false},
		{true, .Private, true, .Other, false},
	}
	for c in cases {
		claim, adopt := resolve_claim(c.named, c.holder, c.elsewhere)
		testing.expect_value(t, claim, c.claim)
		testing.expect_value(t, adopt, c.adopt)
	}
	testing.expect_value(t, wire_outcome(.Delivered), Code.None)
	testing.expect_value(t, wire_outcome(.Failed), Code.Continuation_Failed)
	testing.expect_value(t, wire_outcome(.Pending), Code.Unavailable)
}
