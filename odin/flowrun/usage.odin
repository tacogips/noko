package flowrun

// Typed worker usage handoff (docs/migration/noko-workflow-usage.md). Plain
// values only. This file never imports odin/agentusage. Folding, conversion
// and rendering live in odin/flowusage. A snapshot is written by the worker
// before it publishes and is read only after the physical join.

import "base:intrinsics"
import agent "../../vendor/miko/agent"

// One accepted adapter outcome. `valid` is distinct from field presence in
// `usage`, so an empty usage still counts as one attempt.
Usage_Snapshot :: struct {
	valid:  bool,
	ticket: Ticket,
	route:  Grant_Route,
	usage:  agent.Usage,
}

// Bounded per run collector of accepted attempt snapshots, indexed by
// ticket serial minus one. `failed` latches any accounting defect.
Usage_Collector :: struct {
	rows:   [MAX_BUDGET]Usage_Snapshot,
	count:  u32,
	failed: bool,
}

// Record one accepted successful agent attempt. A recovery substitution has
// no adapter outcome and is excluded. Exact redelivery is ignored. Any other
// defect latches `failed` and never overwrites stored evidence.
usage_collect :: proc(c: ^Usage_Collector, run_id: u64, t: Ticket, snap: Usage_Snapshot, recovery: bool) {
	if c == nil || recovery {
		return
	}
	if !snap.valid || snap.ticket != t || t.run_id != run_id || t.serial == 0 || t.serial > MAX_BUDGET {
		c.failed = true
		return
	}
	slot := &c.rows[t.serial - 1]
	if slot.valid {
		if slot^ != snap {
			c.failed = true
		}
		return
	}
	slot^ = snap
	c.count += 1
}

// Checked value copy for a durable coordinator. Valid only after the
// physical join of a matching, verified, bounded successful job. A ready
// poll alone gives no authority. The copy keeps no reference into the job.
job_usage_copy :: proc(job: ^Job, ticket: Ticket) -> (snap: Usage_Snapshot, ok: bool) {
	if job == nil || job.used || intrinsics.atomic_load_explicit(&job.done, .Acquire) != 1 {
		return {}, false
	}
	if job.owner != nil && job_stop_requested(job) {
		return {}, false
	}
	if !job_verified(job) || !text_valid(job.out[:job.n]) {
		return {}, false
	}
	if !job.usage.valid || job.usage.ticket != ticket || job.eff.ticket != ticket {
		return {}, false
	}
	return job.usage, true
}

// Watches can account a joined, fenced turn when the protocol definitively
// settled the whole request. The caller also validates the owner envelope,
// route, cost and its own selected terminal/teardown evidence.
watch_job_usage_copy :: proc(job: ^Job, ticket: Ticket) -> (Usage_Snapshot, bool) {
	if job == nil || job.used || intrinsics.atomic_load_explicit(&job.done, .Acquire) != 1 ||
	   !job.scalars.valid || !job.scalars.turn_completed || job.scalars.unknown_outcome ||
	   job.scalars.tools_ran || !job.watch_usage.valid || job.watch_usage.ticket != ticket ||
	   job.eff.ticket != ticket {return {}, false}
	return job.watch_usage, true
}
