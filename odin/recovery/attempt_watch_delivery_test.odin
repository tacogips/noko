#+test
package recovery

import "core:testing"

// Progress can precede the transport reply. Unknown is still terminal when
// the engine's logical follow-up was already answered by that output.
@(test)
attempt_watch_answered_nudge_requires_transport_resolution :: proc(t: ^testing.T) {
	r := rig_new()
	defer rig_free(r)
	r.e.header.monitored = true
	r.e.header.watch = .Normal
	r.e.header.stall_ms = r.e.policy.stall_ms
	key := rig_running(r)
	r.now = RIG_START + 10_000
	if !testing.expect(t, rig_tick(r).effect.kind == .Send_Nudge) {return}
	r.now += 1
	if !testing.expect(t, rig_work(r, key).status == .Applied &&
	                   r.e.nudges[0][0].state == .Answered) {return}
	r.now += 1
	resolution := rig_nudge(r, key, 1, .Unknown)
	testing.expect(t, resolution.committed && resolution.status == .Latched &&
	                  resolution.effect.kind == .Stop_Attempt && resolution.cause == .Uncertain)
	testing.expect(t, validate(r.e))
	duplicate := rig_nudge(r, key, 1, .Delivered)
	testing.expect(t, !duplicate.committed && duplicate.effect.kind == .None && r.e.cause == .Uncertain)
}
