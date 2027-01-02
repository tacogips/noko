package main

// The decision grid of public admit_repair, in the line format and order of
// PromptRouteVectors.lean.in. Each line is keyed by its indices and holds the
// acceptance, the sealed limit and whether the parent is then consumed.

import "core:fmt"
import rp "../../../odin/runprogress"

bit :: proc(x: bool) -> int {return x ? 1 : 0}

Vector :: struct {
	p: rp.Rejected_Parent,
	c: rp.Repair_Candidate,
	a: rp.Repair_Authority,
	b: rp.Repair_Bounds,
}

commit_of :: proc(v: u8) -> (d: rp.Commit) {
	d[0] = v
	return
}

base :: proc(refusal: bool) -> Vector {
	return {
		p = {
			rejection = refusal ? .Provider_Refusal : .Local_Overflow, stop_refused = refusal,
			launches = refusal ? 1 : 0, effects = .None_Outstanding, cleanup_done = refusal,
			terminal_evidence = refusal, body = commit_of(1), assembly = commit_of(2), input_rev = 3,
			frame_bytes = 200,
		},
		c = {body = commit_of(4), assembly = commit_of(5), input_rev = 7, frame_bytes = 150},
		a = {bound_grant = commit_of(9), supplied_grant = commit_of(9), consent = true, owner_ok = true},
		b = {
			final_limit = 160, scheduler_used = 1, step_limit = 4, step_ceiling = 6,
			max_replacements = 1, attempt = 1, max_attempts = 2, revision_room = true,
		},
	}
}

GUARDS :: 31

vary :: proc(v: ^Vector, i: int) {
	switch i {
	case 1: v.p.rejection = .None
	case 2: v.p.launches += 1
	case 3: v.p.stop_refused = !v.p.stop_refused
	case 4: v.p.terminal_evidence = false
	case 5: v.p.cleanup_done = false
	case 6: v.p.effects = .Unknown
	case 7: v.p.effects = .Reconciled
	case 8: v.p.repaired = true
	case 9: v.a.cancelled = true
	case 10: v.a.expired = true
	case 11: v.a.owner_ok = false
	case 12: v.a.revoked = true
	case 13: v.a.consent = false
	case 14: v.a.bound_grant, v.a.supplied_grant = {}, {}
	case 15: v.a.supplied_grant = commit_of(8)
	case 16: v.c.body = {}
	case 17: v.c.assembly = {}
	case 18: v.c.input_rev = 0
	case 19: v.c.frame_bytes = 0
	case 20: v.c.body = v.p.body
	case 21: v.c.assembly = v.p.assembly
	case 22: v.c.input_rev = v.p.input_rev
	case 23: v.b.scheduler_stopped = true
	case 24: v.b.allowance_used = 1
	case 25: v.b.attempt = 2
	case 26: v.b.revision_room = false
	case 27: v.b.step_ceiling = 3
	case 28: v.b.step_ceiling = 257
	case 29: v.b.step_limit = 0
	case 30: v.b.scheduler_used, v.b.monitor_charged = max(u64), 1
	}
}

emit :: proc(kind: string, i, j, k, l, m: int, v: Vector) {
	d := rp.admit_repair(v.p, v.c, v.a, v.b)
	accepted := d.deny == .None
	// The acknowledged reservation consumes the parent. The same request with a
	// changed body must then be refused.
	after := v
	after.p.repaired = accepted
	after.c.body = commit_of(6)
	consumed := accepted && rp.admit_repair(after.p, after.c, after.a, after.b).deny == .Consumed
	fmt.printfln("V %s %d %d %d %d %d %d %d %d", kind, i, j, k, l, m, bit(accepted), d.charge_limit, bit(consumed))
}

vectors :: proc() {
	for r in 0 ..< 2 {
		for i in 0 ..< GUARDS {
			v := base(r == 1)
			vary(&v, i)
			emit("G", r, i, 0, 0, 0, v)
		}
	}
	used := [6]u64{0, 3, 4, 5, max(u64) - 1, max(u64)}
	renewed := [6]u32{0, 3, 4, 5, 6, 7}
	limits := [2]u32{0, 4}
	ceilings := [5]u32{3, 4, 6, 256, 257}
	for u, i in used {
		for charged in 0 ..< 2 {
			for k, m in renewed {
				for limit, j in limits {
					for ceiling, l in ceilings {
						v := base(false)
						v.b.scheduler_used, v.b.monitor_charged = u, u64(charged)
						v.b.renewed_limit, v.b.step_limit, v.b.step_ceiling = k, limit, ceiling
						emit("C", i, charged, m, j, l, v)
					}
				}
			}
		}
	}
	frames := [4]u64{0, 199, 200, 201}
	bounds := [6]u64{0, 1, 199, 200, 262144, 262145}
	for frame, i in frames {
		for bound, j in bounds {
			v := base(false)
			v.c.frame_bytes, v.b.final_limit = frame, bound
			emit("F", i, j, 0, 0, 0, v)
		}
	}
}
