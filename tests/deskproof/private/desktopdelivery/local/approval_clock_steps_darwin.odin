#+build darwin
package deliverylocal

import "core:testing"

@(test)
deskproof_install_clock_scalar_edges :: proc(t: ^testing.T) {
	deadline :: u64(800_000_000_000)
	floor :: u64(200_000_000_000)
	cases := [?]struct{now, prior, deadline: u64, live: bool}{
		{0, 0, deadline, false},
		{floor-1, 0, deadline, true},
		{floor, 0, deadline, true},
		{floor+1, 0, deadline, true},
		{floor, floor, deadline, true},
		{floor+1, floor+1, deadline, true},
		{floor, floor+1, deadline, false},
		{deadline-1, floor, deadline, true},
		{deadline, floor, deadline, false},
		{deadline+1, floor, deadline, false},
		{1, 0, 0, false},
		{max(u64)-1, max(u64)-1, max(u64), true},
		{max(u64)-2, max(u64)-1, max(u64), false},
		{max(u64), max(u64)-1, max(u64), false},
	}
	for vector in cases {
		testing.expect_value(t, install_clock_live(vector.now, vector.prior, vector.deadline), vector.live)
	}
}

@(test)
deskproof_install_clock_rejected_probe_preserves_run :: proc(t: ^testing.T) {
	deadline :: u64(800_000_000_000)
	floor :: u64(200_000_000_001)
	// These probes must fail before looking at the root or advancing the floor.
	run := Install_Run{fd = -1, control = -1, clock_floor = floor, attempted = true}
	before := run
	for cut in ([3]Install_Clock_Cut{.Snapshot, .Grant, .First_Enactment}) {
		for sample in ([4]u64{0, floor-1, deadline, deadline+1}) {
			testing.expect(t, !accept_grant_clock(&run, cut, {deadline = deadline}, sample))
			testing.expect(t, run == before)
		}
	}
	testing.expect(t, !accept_grant_clock(&run, .Invalid, {deadline = deadline}, floor))
	testing.expect(t, run == before)
}
