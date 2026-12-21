#+test
package runhost

// Model requests never touch review state. A real flowrun Review_Gate is
// driven through pending, rejected, repaired and accepted states twice: once
// alone and once with a model request issued between every transition. The
// two gates and schedulers must stay identical, so a request can neither
// accept, reject nor reclassify a decision. Durable approval execution is a
// separate tranche (see impl-plans/noko-model-switch/design.md).

import fr "../flowrun"
import ms "../modelswitch"
import "core:testing"

@(private = "file")
same_review :: proc(a, b: fr.Review_Gate, sa, sb: fr.Sched) -> bool {
	return a.pending == b.pending && a.revision == b.revision && a.verified == b.verified &&
		a.approved == b.approved && a.accepted == b.accepted && a.live == b.live &&
		sa.used == sb.used && sa.cause == sb.cause
}

@(test)
test_model_requests_do_not_change_review_gate :: proc(t: ^testing.T) {
	control_s := fr.Sched{admitted = true, run_id = 1, limit = 6, has_ready = true}
	mixed_s := control_s
	control_g, mixed_g: fr.Review_Gate
	testing.expect(t, fr.review_bind(&control_g, {0, 1, 2, 3}))
	testing.expect(t, fr.review_bind(&mixed_g, {0, 1, 2, 3}))
	plan: ms.Mask
	ms.mask_set(&plan, 0)
	ms.mask_set(&plan, 1)
	only0: ms.Mask
	ms.mask_set(&only0, 0)
	h: ms.History
	want := ms.Target.Alternate
	roles := [?]fr.Review_Role{.Verify, .Review, .Repair, .Verify, .Review, .Accept}
	verdicts := [?]fr.Review_Verdict{.Passed, .Rejected, .Repaired, .Passed, .Passed, .Accepted}
	for role, i in roles {
		// A request before issue, while the decision is pending.
		next, res := ms.propose(h, h.count, only0, want, u64(i + 2), {}, plan, false)
		want = ms.Target.Base if want == ms.Target.Alternate else ms.Target.Alternate
		testing.expect_value(t, res.outcome, ms.Outcome.Appended)
		h = next
		testing.expect(t, same_review(control_g, mixed_g, control_s, mixed_s))
		testing.expect(t, !mixed_g.accepted)

		ct, cok := fr.review_issue(&control_g, &control_s, role)
		mt, mok := fr.review_issue(&mixed_g, &mixed_s, role)
		testing.expect(t, cok && mok)
		// A request while the gated step is live changes nothing in the gate.
		next, res = ms.propose(h, h.count, only0, want, u64(i + 2), {}, plan, false)
		want = ms.Target.Base if want == ms.Target.Alternate else ms.Target.Alternate
		testing.expect_value(t, res.outcome, ms.Outcome.Appended)
		h = next
		testing.expect(t, same_review(control_g, mixed_g, control_s, mixed_s))
		testing.expect(t, !mixed_g.accepted)

		testing.expect(t, fr.review_settle(&control_g, &control_s, ct, role, control_g.revision, verdicts[i]))
		testing.expect(t, fr.review_settle(&mixed_g, &mixed_s, mt, role, mixed_g.revision, verdicts[i]))
		testing.expect(t, same_review(control_g, mixed_g, control_s, mixed_s))
	}
	testing.expect(t, mixed_g.accepted && control_g.accepted)
	testing.expect_value(t, h.count, u32(12))
	// A terminal head refuses further requests without touching either side.
	before := h
	_, res := ms.propose(h, h.count, only0, .Alternate, 30, {}, plan, true)
	testing.expect_value(t, res.outcome, ms.Outcome.Refused)
	testing.expect_value(t, res.refusal, ms.Refusal.Terminal)
	testing.expect(t, h == before && mixed_g.accepted)
}
