#+test
package workcli

import wb "../workboard"
import "core:testing"

@(private = "file")
Fixture :: struct {
	sc:   Signed_Scope,
	rhex: string,
	shex: string,
}

// One real signed assignment from fixture keys. The request is only decoded and
// checked here, no store is opened.
@(private = "file")
fixture_make :: proc(s: ^wb.State, tp: wb.Topic_ID, task: wb.Task_ID) -> Fixture {
	owner, worker, reviewer := actor_make(1), actor_make(50), actor_make(100)
	_, req, sig := signed_step(s, &owner, .Assign, tp, task, &worker, &reviewer, "", "")
	return Fixture {
		sc = Signed_Scope {
			op = .Assign,
			topic = tp,
			task = task,
			caller = owner.key,
			version = req.version,
			revision = req.revision,
			entry = wb.entry_id(&req, sig),
		},
		rhex = request_hex(req),
		shex = hex_of(sig[:]),
	}
}

@(private = "file")
check :: proc(sc: Signed_Scope, rhex, shex: string) -> (scope_ok, proof_ok: bool, why: Usage) {
	wire: [dynamic]u8
	defer signed_release(&wire)
	c, w := signed_check(sc, rhex, shex, &wire)
	return c.scope_ok, c.proof_ok, w
}

@(test)
signed_check_accepts_the_exact_launch_proof :: proc(t: ^testing.T) {
	s, tp, task := board_with_task()
	defer wb.state_release(&s)
	f := fixture_make(&s, tp, task)
	scope_ok, proof_ok, why := check(f.sc, f.rhex, f.shex)
	testing.expect_value(t, why, Usage.None)
	testing.expect(t, scope_ok && proof_ok)
}

@(test)
signed_check_refuses_every_scope_mismatch :: proc(t: ^testing.T) {
	s, tp, task := board_with_task()
	defer wb.state_release(&s)
	f := fixture_make(&s, tp, task)
	other_topic, _ := wb.topic_make("topic:other")
	cases := []struct {
		name: string,
		mut:  proc(sc: ^Signed_Scope, tp: wb.Topic_ID),
	} {
		{"topic", proc(sc: ^Signed_Scope, tp: wb.Topic_ID) { sc.topic = tp }},
		{"task", proc(sc: ^Signed_Scope, tp: wb.Topic_ID) { sc.task += 1 }},
		{"caller", proc(sc: ^Signed_Scope, tp: wb.Topic_ID) { sc.caller[0] ~= 1 }},
		{"version", proc(sc: ^Signed_Scope, tp: wb.Topic_ID) { sc.version += 1 }},
		{"revision", proc(sc: ^Signed_Scope, tp: wb.Topic_ID) { sc.revision += 1 }},
	}
	for c in cases {
		sc := f.sc
		c.mut(&sc, other_topic)
		scope_ok, proof_ok, why := check(sc, f.rhex, f.shex)
		testing.expect_value(t, why, Usage.None)
		testing.expect(t, !scope_ok, c.name)
		// The proof of the exact bytes still verifies. Only the scope differs.
		testing.expect(t, proof_ok, c.name)
	}
	// Another operation refuses the request before any scope is compared.
	sc := f.sc
	sc.op = .Deliver
	_, _, why := check(sc, f.rhex, f.shex)
	testing.expect_value(t, why, Usage.Invalid_Request)
	sc.op = .Handover_Show
	_, _, why = check(sc, f.rhex, f.shex)
	testing.expect_value(t, why, Usage.Invalid_Request)
}

@(test)
signed_check_refuses_an_altered_or_substituted_proof :: proc(t: ^testing.T) {
	s, tp, task := board_with_task()
	defer wb.state_release(&s)
	f := fixture_make(&s, tp, task)
	// A flipped signature byte fails the proof, not the decoding.
	flipped := make([]u8, len(f.shex), context.temp_allocator)
	copy(flipped, transmute([]u8)f.shex)
	flipped[0] = flipped[0] == 'a' ? 'b' : 'a'
	scope_ok, proof_ok, why := check(f.sc, f.rhex, string(flipped))
	testing.expect_value(t, why, Usage.None)
	testing.expect(t, scope_ok && !proof_ok, "altered signature")
	// A different entry ID means a different proof, even for a valid signature.
	sc := f.sc
	sc.entry[0] ~= 1
	scope_ok, proof_ok, why = check(sc, f.rhex, f.shex)
	testing.expect(t, why == .None && scope_ok && !proof_ok, "entry")
	// Malformed hex is a decoding failure with no result.
	_, _, why = check(f.sc, f.rhex[:len(f.rhex) - 1], f.shex)
	testing.expect_value(t, why, Usage.Invalid_Request)
	_, _, why = check(f.sc, f.rhex, f.shex[:10])
	testing.expect_value(t, why, Usage.Invalid_Signature)
	_, _, why = check(f.sc, "", f.shex)
	testing.expect_value(t, why, Usage.Invalid_Request)
}
