package main

// The continuous form of noko specialist serve. See
// docs/migration/noko-specialist-serve.md and docs/migration/noko-matrix.md.

import flowrun "../../flowrun"
import pdfcli "../../pdfcli"
import sp "../../specialist"
import cli "../../specialistcli"
import host "../../specialisthost"
import matrix_lanes "../../specialistmatrix"
import "base:runtime"
import "core:hash"
import "core:strings"

@(private = "file")
BROKEN_REASON :: "specialist service lost its store or lease"

// Cancels settled between two checks of the signal and the lease.
@(private = "file")
SETTLE_BATCH :: 64

// Runs until a signal (empty reason), until the store or the lease is lost, or
// until a Matrix lane halts. A running job ends before a halt is seen. The lanes
// of m are stopped by the caller.
// The returned reason is always static text, never a temporary one.
@(private)
spec_service :: proc(ctx: ^Spec_Context, store: ^host.Store, lease: ^Spec_Lease, m: ^Spec_Matrix) -> string {
	service: sp.Service
	holds: sp.Holds // about 12 KiB
	full_reported := false
	settling := false // more unstarted cancels may be left
	cursor: string // owned by context.allocator, the last task id of this pass
	defer if len(cursor) > 0 {delete(cursor)}
	for {
		// Frees every temporary text of this step. Nothing of it is kept.
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		if flowrun.darwin_cancelled(nil) {return ""}
		// .None without Matrix.
		if halt := matrix_lanes.halted(&m.lanes); halt != .None {return matrix_lanes.halt_text(halt)}
		if !spec_lease_renew(lease) {return job_status_text(.Lease_Held)}
		// The mark is read before looking, so a commit after this read is seen in a
		// later step.
		mark, marked := host.change_mark(store)
		if marked != .Ok {return job_status_text(marked)}
		if sp.service_settle_due(&service, mark) {settling = true}
		if settling {
			count, settled := host.settle_cancelled(store, SETTLE_BATCH)
			if settled != .Ok {return job_status_text(settled)}
			settling = count == SETTLE_BATCH
			// A full batch goes back to the signal and lease checks first.
			if settling {continue}
		}
		switch sp.service_step(&service, flowrun.darwin_now_ms(nil), mark) {
		case .Wait:
			flowrun.darwin_wait(nil, sp.SERVICE_TICK_MS)
			continue
		case .Begin:
			if len(cursor) > 0 {delete(cursor)}
			cursor = ""
		case .Continue:
		}
		job, found, looked := host.next_dispatchable(store, cursor)
		if looked != .Ok {return job_status_text(looked)}
		if !found {
			sp.holds_sweep(&holds, service.pass)
			sp.service_pass_end(&service)
			continue
		}
		moved, failed := strings.clone(job.task_id)
		if failed != nil {return "out of memory"}
		if len(cursor) > 0 {delete(cursor)}
		cursor = moved
		key := host.request_hash("held", job.dispatch_id)
		if sp.holds_skip(&holds, key, service.pass, service.retrying) {continue}
		reason, stop := spec_service_job(ctx, store, lease, job.dispatch_id)
		if stop != "" {return stop}
		if reason == "" {continue}
		switch sp.holds_put(&holds, key, hash.fnv64a(transmute([]u8)reason), service.pass) {
		case .New:
			spec_service_note(job.dispatch_id, "waits", reason)
		case .Known:
		case .Full:
			if !full_reported {
				full_reported = true
				_ = pdfcli.write_all(.Err, "specialist: more than 256 jobs wait, further ones are not listed\n")
			}
		}
	}
}

// Preflights and runs one job. held means that it was not started. A non-empty
// stop ends the service and is static text.
@(private)
spec_service_job :: proc(ctx: ^Spec_Context, store: ^host.Store, lease: ^Spec_Lease, dispatch_id: string) -> (held, stop: string) {
	preview, read := host.dispatch_preview(store, dispatch_id)
	if read == .Store_Failed {return "", BROKEN_REASON}
	if read != .Ok {return job_status_text(read), ""}
	prepared, reason, fatal := spec_prepare(ctx, &preview, "")
	if fatal {return "", reason}
	if reason != "" {return reason, ""}
	defer flowrun.plan_release(&prepared.plan)
	// A signal during the preflight leaves the job queued.
	if flowrun.darwin_cancelled(nil) {return "", ""}
	// The preflight may have outlasted the lease. Start nothing for a lost one.
	if !spec_lease_renew(lease, true) {return "", BROKEN_REASON}
	_, end, why := spec_run(ctx, store, lease, dispatch_id, &prepared)
	switch end {
	case .Broken:
		return "", BROKEN_REASON
	case .Refused:
		return why, ""
	case .Failed:
		spec_service_note(dispatch_id, "failed", why)
	case .Cancelled:
		spec_service_note(dispatch_id, "cancelled", "")
	case .Completed, .Stopped:
		// The service sets no stop guard, so nothing returns Stopped here.
	}
	return "", ""
}

// One line on stderr. The id is a JSON string, so it cannot forge a line. A
// failed write does not stop the service.
@(private = "file")
spec_service_note :: proc(id, verb, reason: string) {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "specialist: job ")
	cli.write_string(&b, id)
	strings.write_byte(&b, ' ')
	strings.write_string(&b, verb)
	if reason != "" {
		strings.write_string(&b, ": ")
		strings.write_string(&b, reason)
	}
	strings.write_byte(&b, '\n')
	_ = pdfcli.write_all(.Err, strings.to_string(b))
}

// The reply of a service that a signal ended.
@(private)
spec_service_reply :: proc() -> int {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"mode":`)
	cli.write_string(&b, SERVE_MODE)
	strings.write_string(&b, "}\n")
	return job_reply(strings.to_string(b))
}
