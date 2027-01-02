#+test
package desktopimage

import "core:testing"

// The six controls change one guard at the model's witness edge. Prefixes and
// the ordinary comparison run through public transitions. Only this test file
// can supply alternate decisions to the private completion reducer.
mutant_outer_first :: proc(s: State, r: Request) -> bool {
	return s.phase == .Active && s.progress.custody && r.attempt == s.attempt &&
		s.progress.consumed == grant_right(r.effect) &&
		(u8(r.effect) == s.progress.count + 1 ||
		 (s.progress.count == u8(Effect.Private_Copy) && r.effect == .Sign_Outer))
}

mutant_skip_app_ticket :: proc(s: State, r: Request) -> bool {
	return s.phase == .Active && s.progress.custody && r.attempt == s.attempt &&
		s.progress.consumed == grant_right(r.effect) &&
		(u8(r.effect) == s.progress.count + 1 ||
		 (s.progress.count == u8(Effect.App_Zip) && r.effect == .Create_Dmg))
}

mutant_reuse_app_acceptance :: proc(s: State, i: Input) -> bool {
	if i.request.effect != .Dmg_Accept do return observation_matches(s, i)
	o := i.outcome
	return o.explicit_keychain && (o.observed == .A || o.observed == .B) &&
		o.binding == .Signed_Image && o.binding == s.content.image
}

mutant_hash_before_staple :: proc(s: State, i: Input) -> bool {
	return observation_matches(s, i) ||
		(i.request.effect == .Measure_Final && i.outcome.observed == .Signed_Image)
}

mutant_accept_foreign_manifest :: proc(s: State, i: Input) -> bool {
	if i.request.effect != .Review_Approval do return observation_matches(s, i)
	return (i.outcome.observed == .A || i.outcome.observed == .B) &&
		i.outcome.binding == .Destination_Binding
}

mutant_publish_after_failure :: proc(s: State, r: Request) -> bool {
	return (s.phase == .Active || (s.phase == .Failed && r.effect == .Move)) &&
		s.progress.custody && r.attempt == s.attempt &&
		u8(r.effect) == s.progress.count + 1 && s.progress.consumed == grant_right(r.effect)
}

ordered_prefix :: proc(s: State) -> bool {
	p := s.progress
	return u8(p.last) == p.count && (p.stopped_at == .None || p.count == p.cut)
}

distinct_submission_ids :: proc(s: State) -> bool {
	return s.dmg_result.id == .None || s.dmg_result.id != s.app_result.id
}

final_measurement :: proc(s: State) -> bool {
	return s.content.measured == .Absent || s.content.measured == s.content.image
}

matching_approval :: proc(s: State) -> bool {
	return s.publication.approved_attempt == .None ||
		s.publication.approved_attempt == s.content.manifest_attempt
}

@(test)
six_negative_controls_break_independent_claims :: proc(t: ^testing.T) {
	Case :: struct {
		e: Effect,
		changed_observation: Evidence,
		after_failure: bool,
		admit: proc(State, Request) -> bool,
		match: proc(State, Input) -> bool,
		invariant: proc(State) -> bool,
	}
	cases := [?]Case{
		{.Sign_Outer, .Absent, false, mutant_outer_first, observation_matches, ordered_prefix},
		{.Create_Dmg, .Absent, false, mutant_skip_app_ticket, observation_matches, ordered_prefix},
		{.Dmg_Accept, .A, false, eligible, mutant_reuse_app_acceptance, distinct_submission_ids},
		{.Measure_Final, .Signed_Image, false, eligible, mutant_hash_before_staple, final_measurement},
		{.Review_Approval, .B, false, eligible, mutant_accept_foreign_manifest, matching_approval},
		{.Move, .Absent, true, mutant_publish_after_failure, observation_matches, ordered_prefix},
	}
	for c in cases {
		end := Effect(u8(c.e) - 1)
		if c.e == .Sign_Outer do end = .Private_Copy
		if c.e == .Create_Dmg do end = .App_Zip
		m := prefix(t, end)
		r := Request{.A, c.e}
		o := callback(c.e)
		if c.after_failure {
			failure := o
			failure.completion = .Failed
			testing.expect(t, complete(&m, r, failure))
		}
		pre := snapshot(m).s
		if c.changed_observation != .Absent do o.observed = c.changed_observation
		testing.expectf(t, c.invariant(pre), "invariant already false before %v", c.e)
		testing.expect(t, complete(&m, r, o))
		ordinary := snapshot(m)
		testing.expectf(t, ordinary.reply == .Refused && c.invariant(ordinary.s) &&
			ordinary.s.publication.moves == pre.publication.moves &&
			ordinary.s.publication.receipt_attempt == .None, "ordinary successor at %v", c.e)
		mutant := complete_event(pre, {r, o}, c.admit, c.match)
		testing.expectf(t, mutant.reply == .Accepted && !c.invariant(mutant.s), "mutated successor at %v", c.e)
	}
}
