#+build darwin
package main

// The queued jobs of a one shot pass. A preflight proves every job before the
// first write and keeps only what identifies it; each job is prepared again,
// and must be the same, just before its claim. So one plan is held at a time.

import flowrun "../../flowrun"
import host "../../specialisthost"
import "core:mem/virtual"

// Queued work of an existing store, preflighted before the pass writes. The
// list owns every plan in it; the queued preflight leaves none.
@(private)
Spec_Work :: struct {
	dispatch_id: string,
	prepared:    Spec_Prepared,
}

// Prepares one queued job. An empty reason means that out holds a plan that the
// caller releases. fatal means that the store or memory failed, not that the job
// is bad.
@(private)
Spec_Preflight :: proc(data: rawptr, id: string) -> (out: Spec_Prepared, reason: string, fatal: bool)

// Room for every job is made once, before the first is prepared, so that every
// prepared plan has an owner. skip leaves out a refused job and returns the first
// such reason at the end. A fatal reason ends the preflight in either mode: nothing may be
// dispatched from a partial list.
@(private)
spec_collect :: proc(ids: []string, work: ^[dynamic]Spec_Work, skip: bool, data: rawptr, preflight: Spec_Preflight) -> (reason: string, fatal: bool) {
	refused := ""
	if len(ids) > max(int) - len(work) || reserve(work, len(work) + len(ids)) != nil {return OUT_OF_MEMORY, true}
	for id in ids {
		prepared, why, broken := preflight(data, id)
		if broken {return why, true}
		if why != "" {
			if !skip {return why, false}
			if refused == "" {refused = why}
			continue
		}
		added, error := append(work, Spec_Work{id, prepared})
		if added != 1 || error != nil {
			flowrun.plan_release(&prepared.plan)
			return OUT_OF_MEMORY, true
		}
	}
	return refused, false
}

// lifetime: spec_queued_work owns every pointee. spec_collect hands the queue
// to the preflight during that call only.
@(private = "file")
Spec_Queue :: struct {
	ctx:     ^Spec_Context,
	reader:  ^host.Store,
	scratch: ^virtual.Arena, // emptied after each job
}

// The plan and everything read for one job are released before the next. What
// stays is the pin; the reasons are static.
@(private = "file")
spec_queued_preflight :: proc(data: rawptr, id: string) -> (out: Spec_Prepared, reason: string, fatal: bool) {
	queue := (^Spec_Queue)(data)
	defer virtual.arena_free_all(queue.scratch)
	context.temp_allocator = virtual.arena_allocator(queue.scratch)
	preview, read := host.dispatch_preview(queue.reader, id)
	if read != .Ok {return {}, job_status_text(read), true}
	prepared, why, broken := spec_prepare(queue.ctx, &preview, "")
	flowrun.plan_release(&prepared.plan)
	return {pin = prepared.pin}, why, broken
}

@(private)
spec_queued_work :: proc(ctx: ^Spec_Context, work: ^[dynamic]Spec_Work, skip := false) -> (reason: string, fatal: bool) {
	reader, status := host.open_store(ctx.job_root, .Read, catalog_directory)
	if status == .Absent {return "", false}
	if status != .Ok {return job_status_text(status), true}
	defer host.close_store(&reader)
	latch: Typed_Latch
	ids, unlisted := spec_listed(&latch, &reader, proc(ctx: rawptr) -> ([dynamic]string, host.Status) {
		return host.list_dispatchable((^host.Store)(ctx))
	})
	if unlisted != "" {return unlisted, true}
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil {return OUT_OF_MEMORY, true}
	defer virtual.arena_destroy(&scratch)
	queue := Spec_Queue{ctx, &reader, &scratch}
	return spec_collect(ids[:], work, skip, &queue, spec_queued_preflight)
}
