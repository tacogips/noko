#+test
#+build darwin
package runhost

// RC3 settlement decision and the private pairing seam.

import agent "../../vendor/miko/agent"
import fr "../flowrun"
import rc "../recovery"
import rp "../runprogress"
import rs "../runstate"
import "core:sync"
import "core:testing"

@(private = "file")
report :: proc(value: f64) -> Monitor_Report {
	return {snapshot = true, definite = true, usage = agent.Usage{present = {.Cost_USD}, cost_usd = value}}
}

@(test)
monitor_usage_decision_distinguishes_every_report :: proc(t: ^testing.T) {
	cost, verdict := monitor_usage_decide(report(0.25))
	testing.expect(t, verdict == .Settle && cost == rc.Cost{present = true, units = 250000000})
	negative_zero := transmute(f64)(u64(1) << 63)
	cost, verdict = monitor_usage_decide(report(negative_zero))
	testing.expect(t, verdict == .Settle && cost == rc.Cost{present = true})
	cost, verdict = monitor_usage_decide({snapshot = true})
	testing.expect(t, verdict == .Settle && cost == rc.Cost{})
	cost, verdict = monitor_usage_decide({definite = true})
	testing.expect(t, verdict == .Settle && cost == rc.Cost{})
	_, verdict = monitor_usage_decide({})
	testing.expect_value(t, verdict, Monitor_Verdict.Pending)
	_, verdict = monitor_usage_decide({required = true, definite = true})
	testing.expect_value(t, verdict, Monitor_Verdict.Missing_Report)
	nan := transmute(f64)u64(0x7ff8000000000000)
	inf := transmute(f64)u64(0x7ff0000000000000)
	for value in ([]f64{-1, nan, inf, 1e30, 1e-12}) {
		cost, verdict = monitor_usage_decide(report(value))
		testing.expect(t, verdict == .Bad_Cost && cost == rc.Cost{})
	}
}

@(test)
monitor_usage_pairing_needs_an_armed_settlement :: proc(t: ^testing.T) {
	s := new(Session)
	defer free(s)
	mon := new(Progress_State)
	defer free(mon)
	s.mon = mon
	// Nothing armed, or a decision that does not settle a worker, pairs nothing.
	testing.expect(t, mon_usage_pair(s, {}, DECISION_COMPLETE))
	mon.report = {armed = true}
	testing.expect(t, mon_usage_pair(s, {}, DECISION_START))
	// An attempt the engine never launched earns no receipt.
	testing.expect(t, mon_usage_pair(s, {}, DECISION_COMPLETE))
	testing.expect(t, !mon.attach.paired)
}

@(private = "file")
usage_key :: proc(attempt: u64) -> rs.Key {
	identity := rs.Identity{run_id = 7, definition = {0 = 1}, policy = {0 = 2}}
	return {identity = identity, ticket = {run_id = 7, serial = 1}, attempt = attempt}
}

@(test)
monitor_usage_binding_refuses_stale_owner_and_reused_slot :: proc(t: ^testing.T) {
	s := new(Session)
	defer free(s)
	mon := new(Progress_State)
	defer free(mon)
	job := new(fr.Job)
	defer free(job)
	other := new(fr.Job)
	defer free(other)
	s.mon = mon
	s.token = 11
	sync.atomic_store(&job.token, 3)
	sync.atomic_store(&other.token, 3)
	env := Envelope{slot_generation = 2, owner_token = 11, key = usage_key(1)}
	s.slots[0].in_use = true
	mon.live.slot, mon.live.job, mon.live.token, mon.live.env = 0, job, 3, env
	testing.expect(t, mon_usage_bound(s, 0, job, env))

	stale := env
	stale.owner_token = 10
	testing.expect(t, !mon_usage_bound(s, 0, job, stale))
	stale = env
	stale.slot_generation = 1
	testing.expect(t, !mon_usage_bound(s, 0, job, stale))
	stale = env
	stale.key = usage_key(2)
	testing.expect(t, !mon_usage_bound(s, 0, job, stale))
	testing.expect(t, !mon_usage_bound(s, 0, other, env))
	testing.expect(t, !mon_usage_bound(s, 1, job, env))
	sync.atomic_store(&job.token, 4) // the slot was begun again
	testing.expect(t, !mon_usage_bound(s, 0, job, env))
	sync.atomic_store(&job.token, 3)
	s.slots[0].in_use = false
	testing.expect(t, !mon_usage_bound(s, 0, job, env))
}

@(test)
monitor_usage_capture_checks_route_and_forced_stop :: proc(t: ^testing.T) {
	s := new(Session)
	defer free(s)
	mon := new(Progress_State)
	defer free(mon)
	job := new(fr.Job)
	defer free(job)
	rn := new(fr.Runner)
	defer free(rn)
	s.mon = mon
	s.has_grant = true
	s.grant.route = .Claude_Code
	env := Envelope{key = usage_key(1)}
	job.owner = rn
	sync.atomic_store(&job.done, 1)
	job.verified = true
	job.status = .Ok
	job.n = copy(job.out[:], "ok")
	job.eff.ticket = env.key.ticket
	job.usage = {
		valid = true, ticket = env.key.ticket, route = .Claude_Code,
		usage = agent.Usage{present = {.Cost_USD}, cost_usd = 0.25},
	}
	mapped := rp.Mapped{effects = .None_Outstanding}

	mon_usage_capture(s, job, env, mapped, true, true)
	testing.expect(t, mon.report.armed && !mon.report.defect)
	testing.expect(t, mon.report.key == env.key && mon.report.cost == rc.Cost{present = true, units = 250000000})

	mon_usage_capture(s, job, env, mapped, true, false)
	testing.expect(t, !mon.report.armed && mon.report.defect)

	job.usage.route = .Antigravity
	mon_usage_capture(s, job, env, mapped, true, true)
	testing.expect(t, !mon.report.armed && mon.report.defect)
	job.usage.route = .Claude_Code

	s.has_grant = false
	mon_usage_capture(s, job, env, mapped, true, true)
	testing.expect(t, !mon.report.armed && mon.report.defect)
	s.has_grant = true

	// A success snapshot that should exist and does not is a defect.
	job.usage.valid = false
	mon_usage_capture(s, job, env, mapped, true, true)
	testing.expect(t, !mon.report.armed && mon.report.defect)
	job.usage.valid = true

	// A forced drain gives no cost authority. The definite end is unreported.
	sync.atomic_store(&job.stop_state, u32(fr.Job_Stop.Forced))
	mon_usage_capture(s, job, env, mapped, true, true)
	testing.expect(t, mon.report.armed && !mon.report.defect && mon.report.cost == rc.Cost{})
	monitor_usage_checks_existing_only(t)
}

// The armed receipt meets an engine that cannot take it. Nothing may be paired.
@(private = "file")
refused_pair :: proc(t: ^testing.T, s: ^Session, code: string, loc := #caller_location) {
	before := s.mon.next.revision
	s.out^ = {}
	testing.expect(t, !mon_usage_pair(s, {now_ms = 2}, DECISION_COMPLETE), loc = loc)
	testing.expect_value(t, report_code(s.out), code, loc = loc)
	testing.expect(t, !s.mon.attach.paired && s.mon.next.revision == before, loc = loc)
}

@(test)
monitor_usage_pairing_refuses_exhaustion_overflow_and_conflict :: proc(t: ^testing.T) {
	s := new(Session)
	defer free(s)
	mon := new(Progress_State)
	defer free(mon)
	out := new(Report)
	defer free(out)
	head := new(rs.Workspace)
	defer free(head)
	s.mon, s.out, s.head = mon, out, head
	first, second := usage_key(1), usage_key(2)
	s.identity = first.identity
	e := &mon.next
	e.ready = true
	e.header.identity = first.identity
	e.header.start_ms = 1
	e.header.deadline_ms = 1000
	e.attempt_n = 2
	e.attempts[0] = {key = first, launches = 1}
	e.attempts[1] = {key = second, launches = 1}
	mon.report = {armed = true, key = second, cost = {present = true, units = 1}}

	e.revision = rc.MAX_REVISION
	refused_pair(t, s, "limit")

	e.revision = 5
	e.receipt_n = rc.MAX_REQUESTS
	refused_pair(t, s, "limit")

	e.receipt_n = 0
	e.attempts[0].usage, e.attempts[0].units = .Reported, max(u64)
	refused_pair(t, s, "limit")

	e.attempts[1].usage, e.attempts[1].units = .Reported, 2
	refused_pair(t, s, "internal_validate")

	// An equal settled cost is idle and pairs nothing.
	e.attempts[1].units = 1
	testing.expect(t, mon_usage_pair(s, {now_ms = 2}, DECISION_COMPLETE))
	testing.expect(t, !mon.attach.paired)
}
