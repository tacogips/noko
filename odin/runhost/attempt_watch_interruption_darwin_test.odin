#+test
package runhost

import fr "../flowrun"
import rc "../recovery"
import rp "../runprogress"
import rs "../runstate"
import "base:intrinsics"
import "core:testing"
import agent "../../vendor/miko/agent"

@(test)
watch_joined_cost_keeps_absent_zero_and_unknown_separate :: proc(t: ^testing.T) {
	s, s_error := new(Session)
	if !testing.expect(t, s_error == nil && s != nil) {return}
	defer free(s)
	job, job_error := new(fr.Job)
	if !testing.expect(t, job_error == nil && job != nil) {return}
	defer free(job)
	key := rs.Key{ticket = {run_id = 7, step = 1, serial = 2}, attempt = 2}
	s.grant.route = .Codex
	job.eff.ticket = key.ticket
	job.scalars = {valid = true, reason = .Cancelled, cleanup = .Succeeded, turn_ran = true}
	intrinsics.atomic_store_explicit(&job.done, 1, .Release)
	mapped := rp.map_job(job.scalars)
	testing.expect(t, mapped.outcome == .Cancelled && mapped.effects == .Unknown)
	cost, verdict := watch_joined_cost(s, job, key, mapped, false)
	testing.expect(t, verdict == .Pending && cost == {})

	local := rp.job_scalars(job.scalars)
	local.terminal_receipt = true
	cost, verdict = watch_joined_cost(s, job, key, rp.map_outcome(local), false)
	testing.expect(t, verdict == .Settle && cost == {}, "definite interruption has no reported cost")
	testing.expect(t, rp.map_job(job.scalars) == mapped, "the job still has the ordinary mapping")

	// An ordinary definitive completion can report zero. The checked cost
	// path must still reject a wrong route or a malformed canonical amount.
	job.scalars.reason, job.scalars.turn_completed = .Completed, true
	job.watch_usage = {valid = true, route = .Codex, ticket = key.ticket, usage = agent.Usage{present = {.Cost_USD}}}
	mapped = rp.map_job(job.scalars)
	cost, verdict = watch_joined_cost(s, job, key, mapped, false)
	testing.expect(t, verdict == .Settle && cost == (rc.Cost{present = true}))
	job.watch_usage.route = .Claude_Code
	_, verdict = watch_joined_cost(s, job, key, mapped, false)
	testing.expect_value(t, verdict, Monitor_Verdict.Bad_Cost)
	job.watch_usage.route, job.watch_usage.usage.cost_usd = .Codex, -1
	_, verdict = watch_joined_cost(s, job, key, mapped, false)
	testing.expect_value(t, verdict, Monitor_Verdict.Bad_Cost)
}

@(test)
watch_delivery_receipts_gate_replacement_even_after_output_answered :: proc(t: ^testing.T) {
	line, alloc_error := new(Watch_Lineage)
	if !testing.expect(t, alloc_error == nil && line != nil) {return}
	defer free(line)
	key := rs.Key{ticket = {run_id = 7, serial = 2}, attempt = 2}
	line.key = key
	line.engine.attempts[0] = {key = key, nudges = 1}
	line.engine.nudges[0][0] = {ordinal = 1, state = .Answered}
	live: Watch_Live
	testing.expect(t, !watch_delivery_resolved(&live, line, 0))
	line.engine.receipt_n = 1
	line.engine.receipts[0].intent = {key = key, op = .Nudge_Result, ordinal = 1, nudge = .Unknown}
	testing.expect(t, !watch_delivery_resolved(&live, line, 0))
	line.engine.receipts[0].intent.nudge = .Delivered
	testing.expect(t, watch_delivery_resolved(&live, line, 0))
	line.pending = 1
	testing.expect(t, !watch_delivery_resolved(&live, line, 0))
	line.pending = 0
	live.mail.command.ordinal = 1
	testing.expect(t, !watch_delivery_resolved(&live, line, 0))
	watch_delivery_clear(&live.mail)
	live.delivery_unknown = true
	testing.expect(t, !watch_delivery_resolved(&live, line, 0))
}
