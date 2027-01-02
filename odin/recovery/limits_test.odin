#+test
package recovery

import "core:testing"

// The revision counter is bounded; at the limit every new request is refused
// without mutating the candidate or committing anything.
@(test)
test_revision_limit_refuses_without_commit :: proc(t: ^testing.T) {
	r := rig_new()
	defer rig_free(r)
	key := rig_running(r)
	r.e.revision = MAX_REVISION
	before := r.e.revision
	res := rig_beat(r, key)
	testing.expect_value(t, res.status, Status.Capacity)
	testing.expect_value(t, res.reason, Reason.Revision_Limit)
	testing.expect(t, !res.committed)
	testing.expect_value(t, res.effect.kind, Effect_Kind.None)
	testing.expect_value(t, r.e.revision, before)
}

// Summed reported usage that would overflow is refused and the attempt stays
// pending rather than silently wrapping or being recorded as zero.
@(test)
test_usage_total_overflow_stays_pending :: proc(t: ^testing.T) {
	r := rig_new()
	defer rig_free(r)
	key := rig_running(r)
	testing.expect_value(t, rig_usage(r, key, true, max(u64)).status, Status.Applied)
	testing.expect_value(t, rig_done(r, key, .Failed).status, Status.Applied)
	fresh := rig_reserve(r)
	testing.expect_value(t, rig_claim(r, fresh, 2, 40, .Retry).status, Status.Applied)
	testing.expect_value(t, rig_start(r, fresh).status, Status.Applied)
	res := rig_usage(r, fresh, true, 1)
	testing.expect_value(t, res.status, Status.Invalid)
	testing.expect_value(t, res.reason, Reason.Usage_Overflow)
	testing.expect(t, !res.committed)
	sum := inspect(r.e)
	testing.expect_value(t, sum.totals.pending_n, u32(1))
	testing.expect_value(t, sum.totals.reported_n, u32(1))
	testing.expect(t, validate(r.e))
}
