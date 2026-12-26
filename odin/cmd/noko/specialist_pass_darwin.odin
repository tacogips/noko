#+build darwin
package main

// The one shot passes of `noko specialist serve`: the effects they drive, the
// lists they report and the reply, and the reply of `specialist execute`. Every list is checked, so an id is never
// left out of a reply that claims success. See
// docs/migration/noko-specialist-serve.md.

import flowrun "../../flowrun"
import cli "../../specialistcli"
import host "../../specialisthost"
import "core:mem"
import "core:strings"

// The four lists of a --once reply. lifetime: the temporary allocator of the pass.
@(private)
Spec_Report :: struct {
	accepted, continuations, executed, delivered: [dynamic]string,
}

// Makes room for one more id before the effect it records.
@(private = "file")
spec_reserve_one :: proc(list: ^[dynamic]string) -> bool {
	return len(list) < cap(list) || reserve(list, max(8, 2 * cap(list))) == nil
}

@(private = "file")
spec_note :: proc(list: ^[dynamic]string, ids: ..string) -> bool {
	added, error := append(list, ..ids)
	return added == len(ids) && error == nil
}

// What a one shot pass does outside its own lists. Every reason but "" ends the
// pass. ctx is borrowed for the pass. Production is spec_live_effects.
@(private)
Spec_Effects :: struct {
	ctx:     rawptr,
	renew:   proc(ctx: rawptr) -> bool,
	ingest:  proc(ctx: rawptr, event: ^Spec_Event, cursor_key: string) -> (created: bool, reason: string),
	pick:    proc(ctx: rawptr, event: ^Spec_Event) -> (dispatch_id: string, eligible: bool, reason: string),
	// Without a preflighted plan the dispatch is admitted now.
	execute: proc(ctx: rawptr, dispatch_id: string, prepared: ^Spec_Prepared) -> (reason: string),
	deliver: proc(ctx: rawptr, task_id: string) -> (delivered: []string, reason: string),
}

// lifetime: every pointer is owned by the hosted pass, which outlives the effects.
@(private = "file")
Spec_Live :: struct {
	ctx:   ^Spec_Context,
	store: ^host.Store,
	lease: ^Spec_Lease,
	// The delivered list keeps the latched allocator, so the latch lives here.
	latch: Typed_Latch,
	// The store is unknown or the lease is lost. The caller then settles, renews,
	// delivers and reports nothing as success.
	broken: bool,
}

@(private = "file")
spec_live_renew :: proc(ctx: rawptr) -> bool {
	live := (^Spec_Live)(ctx)
	if spec_lease_renew(live.lease) {return true}
	live.broken = true
	return false
}

@(private = "file")
spec_live_ingest :: proc(ctx: rawptr, event: ^Spec_Event, cursor_key: string) -> (created: bool, reason: string) {
	live := (^Spec_Live)(ctx)
	status: host.Status
	created, status = host.ingest_mock_event(live.store, event.task_id, event.principal, event.id, event.payload, cursor_key, event.cursor)
	return created, job_status_text(status)
}

@(private = "file")
spec_live_pick :: proc(ctx: rawptr, event: ^Spec_Event) -> (dispatch_id: string, eligible: bool, reason: string) {
	live := (^Spec_Live)(ctx)
	status: host.Status
	dispatch_id, eligible, status = host.select_mock_dispatchable(live.store, event.task_id, event.principal, event.id)
	return dispatch_id, eligible, job_status_text(status)
}

@(private = "file")
spec_live_execute :: proc(ctx: rawptr, dispatch_id: string, prepared: ^Spec_Prepared) -> (reason: string) {
	live := (^Spec_Live)(ctx)
	end: Spec_End
	if prepared != nil {
		_, end, reason = spec_run(live.ctx, live.store, live.lease, dispatch_id, prepared)
		live.broken |= end == .Broken
		return
	}
	preview, read := host.dispatch_preview(live.store, dispatch_id)
	if read != .Ok {return job_status_text(read)}
	admitted, refused, _ := spec_prepare(live.ctx, &preview, live.ctx.command.values[.Mock_Workflow])
	if refused != "" {return refused}
	defer flowrun.plan_release(&admitted.plan)
	_, end, reason = spec_run(live.ctx, live.store, live.lease, dispatch_id, &admitted)
	live.broken |= end == .Broken
	return
}

// Runs one store listing into the temporary allocator. The store appends its
// ids unchecked, so a lost one is seen through the latch; a store failure keeps
// precedence. lifetime: ids keeps latch as its allocator, so latch outlives
// every use of that list. ctx is borrowed for the call.
@(private)
spec_listed :: proc(latch: ^Typed_Latch, ctx: rawptr, list: proc(ctx: rawptr) -> ([dynamic]string, host.Status)) -> (ids: [dynamic]string, reason: string) {
	context.temp_allocator = typed_latch(latch, context.temp_allocator, strict = true)
	listed, status := list(ctx)
	if status != .Ok {return nil, job_status_text(status)}
	if latch.failed {return nil, "out of memory"}
	return listed, ""
}

// lifetime: borrowed for one delivery.
@(private = "file")
Spec_Outbox :: struct {
	store:   ^host.Store,
	task_id: string,
}

@(private = "file")
spec_live_deliver :: proc(ctx: rawptr, task_id: string) -> (delivered: []string, reason: string) {
	live := (^Spec_Live)(ctx)
	// The rows are marked delivered before their ids are returned.
	outbox := Spec_Outbox{live.store, task_id}
	sent, unlisted := spec_listed(&live.latch, &outbox, proc(ctx: rawptr) -> ([dynamic]string, host.Status) {
		outbox := (^Spec_Outbox)(ctx)
		return host.deliver_mock_outbox(outbox.store, outbox.task_id)
	})
	// safety: temporary allocator of the pass; nobody deletes this slice.
	return sent[:], unlisted
}

@(private = "file")
spec_live_effects :: proc(live: ^Spec_Live) -> Spec_Effects {
	return {live, spec_live_renew, spec_live_ingest, spec_live_pick, spec_live_execute, spec_live_deliver}
}

// The mock pass over an open store. --limit bounds the executions, which are
// counted apart from the list that reports them.
@(private)
spec_mock_drive :: proc(effects: Spec_Effects, scenario: ^Spec_Scenario, report: ^Spec_Report) -> string {
	for &event in scenario.events[scenario.first:][:scenario.count] {
		if !effects.renew(effects.ctx) {return job_status_text(.Lease_Held)}
		if !spec_reserve_one(&report.accepted) {return "out of memory"}
		created, reason := effects.ingest(effects.ctx, &event, scenario.cursor_key)
		if reason != "" {return reason}
		if created && !spec_note(&report.accepted, event.id) {return "out of memory"}
		scenario.cursor, scenario.has_cursor = event.cursor, true
	}
	// Only events at or before the durable cursor belong to this pass.
	executed := 0
	for &event in scenario.events {
		if executed >= scenario.limit || flowrun.darwin_cancelled(nil) {break}
		if !effects.renew(effects.ctx) {return job_status_text(.Lease_Held)}
		dispatch_id, eligible, reason := effects.pick(effects.ctx, &event)
		if reason != "" {return reason}
		if dispatch_id != "" {
			if eligible {
				if !spec_reserve_one(&report.executed) {return "out of memory"}
				if failed := effects.execute(effects.ctx, dispatch_id, nil); failed != "" {return failed}
				executed += 1
				if !spec_note(&report.executed, dispatch_id) {return "out of memory"}
			}
			delivered, failed := effects.deliver(effects.ctx, event.task_id)
			if failed != "" {return failed}
			if !spec_note(&report.delivered, ..delivered) {return "out of memory"}
		}
		if scenario.has_cursor && event.cursor == scenario.cursor {break}
	}
	return ""
}

// Runs a completely preflighted list. The plans stay with the caller.
@(private)
spec_queued_drive :: proc(effects: Spec_Effects, work: []Spec_Work, report: ^Spec_Report) -> string {
	for &item in work {
		if flowrun.darwin_cancelled(nil) {break}
		if !effects.renew(effects.ctx) {return job_status_text(.Lease_Held)}
		if !spec_reserve_one(&report.executed) {return "out of memory"}
		if reason := effects.execute(effects.ctx, item.dispatch_id, &item.prepared); reason != "" {return reason}
		if !spec_note(&report.executed, item.dispatch_id) {return "out of memory"}
	}
	return ""
}

@(private)
spec_mock_pass :: proc(ctx: ^Spec_Context, store: ^host.Store, lease: ^Spec_Lease, scenario: ^Spec_Scenario, report: ^Spec_Report) -> string {
	if scenario.stored {
		cursor, found, read := host.get_cursor(store, scenario.cursor_key)
		if read != .Ok {return job_status_text(read)}
		if !found || cursor != scenario.cursor {return "mock cursor moved during preflight"}
	}
	live := Spec_Live{ctx = ctx, store = store, lease = lease}
	return spec_mock_drive(spec_live_effects(&live), scenario, report)
}

// Runs the preflighted work in order and stops at the first job that does not
// complete. broken: see Spec_Live.
@(private)
spec_queued_pass :: proc(ctx: ^Spec_Context, store: ^host.Store, lease: ^Spec_Lease, work: []Spec_Work, report: ^Spec_Report) -> (reason: string, broken: bool) {
	live := Spec_Live{ctx = ctx, store = store, lease = lease}
	reason = spec_queued_drive(spec_live_effects(&live), work, report)
	return reason, live.broken
}

@(private = "file")
spec_copy_ids :: proc(list: ^[dynamic]string, ids: []string) -> bool {
	for id in ids {
		if !spec_reserve_one(list) {return false}
		copied, error := strings.clone(id, context.temp_allocator)
		if error != nil || len(copied) != len(id) {return false}
		if !spec_note(list, copied) {return false}
	}
	return true
}

// The --once lists of the lanes, copied before the lanes are closed. false when
// an id was lost.
@(private)
spec_lane_report :: proc(accepted, continuations, delivered: []string, report: ^Spec_Report) -> bool {
	return spec_copy_ids(&report.accepted, accepted) &&
	       spec_copy_ids(&report.continuations, continuations) &&
	       spec_copy_ids(&report.delivered, delivered)
}

@(private = "file")
spec_write_list :: proc(b: ^strings.Builder, items: []string) {
	strings.write_byte(b, '[')
	for item, index in items {
		if index > 0 {strings.write_byte(b, ',')}
		cli.write_string(b, item)
	}
	strings.write_byte(b, ']')
}

// Writes the --once reply, or nothing when any allocation for it was lost: a cut
// document is never printed. The effects it reports stay. lifetime: a owns the text.
@(private)
spec_once_reply :: proc(report: ^Spec_Report, a: mem.Allocator, write: proc(text: string) -> int = job_reply) -> int {
	latch: Typed_Latch
	b := strings.builder_make(typed_latch(&latch, a, strict = true))
	defer strings.builder_destroy(&b)
	strings.write_string(&b, `{"acceptedInbound":`)
	spec_write_list(&b, report.accepted[:])
	strings.write_string(&b, `,"continuations":`)
	spec_write_list(&b, report.continuations[:])
	strings.write_string(&b, `,"deliveries":`)
	spec_write_list(&b, report.delivered[:])
	strings.write_string(&b, `,"executed":`)
	spec_write_list(&b, report.executed[:])
	strings.write_string(&b, `,"mode":`)
	cli.write_string(&b, SERVE_MODE)
	strings.write_string(&b, "}\n")
	if latch.failed {return job_error("out of memory")}
	return write(strings.to_string(b))
}

// The one dispatch of `specialist execute`. The work runs exactly once. Only a
// run that ended Completed without a reason is printed as completed. A reply
// that cannot be written whole is an error and never repeats the work. ctx is
// borrowed for the call; the id that run returns must outlive the write.
// lifetime: a owns the text.
@(private)
spec_execute_once :: proc(dispatch_id, cwd: string, ctx: rawptr, run: proc(ctx: rawptr) -> (task_id: string, end: Spec_End, reason: string), a: mem.Allocator, write: proc(text: string) -> int = job_reply) -> int {
	task_id, end, reason := run(ctx)
	// The end decides: a failed run may have no text to report.
	if end != .Completed || reason != "" {
		return job_error(reason if reason != "" else "specialist dispatch did not complete")
	}
	latch: Typed_Latch
	b := strings.builder_make(typed_latch(&latch, a, strict = true))
	defer strings.builder_destroy(&b)
	strings.write_string(&b, `{"dispatchId":`)
	cli.write_string(&b, dispatch_id)
	strings.write_string(&b, `,"state":"completed","taskId":`)
	cli.write_string(&b, task_id)
	strings.write_string(&b, `,"workingDir":`)
	cli.write_string(&b, cwd)
	strings.write_string(&b, "}\n")
	if latch.failed {return job_error("out of memory")}
	return write(strings.to_string(b))
}
