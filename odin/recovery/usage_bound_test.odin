#+test
package recovery

import "core:testing"

// The largest subtotal is exact and a later zero still fits. One more unit is
// refused by the overflow test in limits_test.odin.
@(test)
test_usage_total_at_the_bound_accepts_zero :: proc(t: ^testing.T) {
	r := rig_new()
	defer rig_free(r)
	key := rig_running(r)
	testing.expect_value(t, rig_usage(r, key, true, max(u64)).status, Status.Applied)
	testing.expect_value(t, rig_done(r, key, .Failed).status, Status.Applied)
	fresh := rig_reserve(r)
	testing.expect_value(t, rig_claim(r, fresh, 2, 40, .Retry).status, Status.Applied)
	testing.expect_value(t, rig_start(r, fresh).status, Status.Applied)
	testing.expect_value(t, rig_usage(r, fresh, true, 0).status, Status.Applied)
	sum := inspect(r.e)
	testing.expect_value(t, sum.totals.units, max(u64))
	testing.expect_value(t, sum.totals.reported_n, u32(2))
	testing.expect_value(t, sum.totals.zero_n, u32(1))
	testing.expect(t, !sum.totals.overflow)
	testing.expect(t, validate(r.e))
}
