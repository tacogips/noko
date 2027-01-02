#+build darwin
package runhost

import trace "../appscreens/timeline/trace"
import fp "../flowplan"
import fr "../flowrun"
import ps "../publicsessions"
import rs "../runstate"
import st "../runstore"
import "core:mem"
import "core:sys/posix"

INSPECTION_EVENTS :: 50

Inspection_Event :: struct {
	revision, at, attempt: u64,
	step, serial: u32,
	operation: rs.Operation,
}

Inspection_Projection :: struct {
	run: ^Public_Session, // borrowed through the sink
	origin: rs.Identity,
	model: bool,
	plan_absent: bool,
	trace: ^trace.Trace,
	events: [INSPECTION_EVENTS]Inspection_Event,
	event_count, event_next: int,
	plan: ^fp.Plan,
	native: ^fr.Plan,
}

Run_Inspection_Sink :: proc(user: rawptr, view: ^Inspection_Projection) -> bool

@(private)
Inspection_Observe :: struct {
	trail: ^ps.Trail,
	view: ^Inspection_Projection,
}

@(private)
inspection_observe :: proc(user: rawptr, revision: u64, digest: st.Digest, record: ^rs.Record) {
	ctx := (^Inspection_Observe)(user)
	public_fold_observe(ctx.trail, revision, digest, record)
	v := ctx.view
	if v == nil || record == nil {return}
	trace.trace_add(v.trace, record)
	key := record.event.key
	v.events[v.event_next] = {revision, record.now_ms, key.attempt, key.ticket.step, key.ticket.serial, record.event.op}
	v.event_next = (v.event_next + 1) % INSPECTION_EVENTS
	v.event_count = min(INSPECTION_EVENTS, v.event_count + 1)
}

Inspection_Read :: enum u8 {Failed, Confirmed, Plan_Absent}

// Names, journal records and plan stay borrowed through the sink. No action
// may be taken on a read that does not return Confirmed, even if its sink ran.
run_inspection :: proc(root: string, id: u64, a: mem.Allocator, use: Run_Inspection_Sink, user: rawptr) -> Inspection_Read {
	if use == nil || id == 0 {return .Failed}
	root_fd, device, inode, why := walk_root(root)
	if why != .None {return .Failed}
	result := inspect_run_pinned(root_fd, device, inode, root, id, a, use, user)
	return result if posix.close(posix.FD(root_fd)) == .OK else .Failed
}

@(private)
inspect_run_pinned :: proc(root_fd: i32, device, inode: u64, root: string, id: u64, a: mem.Allocator, use: Run_Inspection_Sink, user: rawptr) -> Inspection_Read {
	if !st.descriptor_is_local(root_fd) {return .Failed}
	source, err := make([]u8, fr.MAX_INPUT_BYTES, a)
	if err != nil {return .Failed}
	defer {
		mem.zero_explicit(raw_data(source), len(source))
		delete(source, a)
	}
	fold, ferr := new(trace.Trace, a)
	if ferr != nil {return .Failed}
	defer {
		mem.zero_explicit(fold, size_of(trace.Trace))
		free(fold, a)
	}
	run: Public_Session
	view := Inspection_Projection{run = &run, trace = fold}
	ok := public_confirm(root_fd, device, root, id, source, a, &run, &view, use, user)
	if ok {public_session_release(&run)}
	if !public_root_unchanged(root, device, inode) {return .Failed}
	if ok {return .Confirmed}
	return .Plan_Absent if view.plan_absent else .Failed
}

inspection_step_count :: proc(view: ^Inspection_Projection) -> int {
	return view.native.n_steps
}

inspection_step_id :: proc(view: ^Inspection_Projection, i: u32) -> string {
	if i >= u32(view.native.n_steps) {return ""}
	return fr.plan_step_id(view.native, i)
}

inspection_event_at :: proc(view: ^Inspection_Projection, index: int) -> (Inspection_Event, bool) {
	if index < 0 || index >= view.event_count {return {}, false}
	first := (view.event_next + INSPECTION_EVENTS - view.event_count) % INSPECTION_EVENTS
	return view.events[(first + index) % INSPECTION_EVENTS], true
}

Inspection_Dependency :: struct {
	origin, destination: string,
}

// Page owners may use this bounded edge reader to copy public names. A legacy
// question plan has no compiler edge view.
inspection_dependency_count :: proc(view: ^Inspection_Projection) -> (u32, bool) {
	summary, ok := fp.summary(view.plan)
	return summary.edges, ok
}

inspection_dependency_at :: proc(view: ^Inspection_Projection, index: u32) -> (Inspection_Dependency, Inspection_Dependency, bool) {
	edge, ok := fp.edge(view.plan, fp.Edge_Index(index))
	if !ok {return {}, {}, false}
	source, source_ok := fp.step(view.plan, edge.source)
	dest, dest_ok := fp.step(view.plan, edge.destination)
	if !source_ok || !dest_ok {return {}, {}, false}
	join: Inspection_Dependency
	if edge.wave {
		step, join_ok := fp.step(view.plan, edge.join)
		if !join_ok {return {}, {}, false}
		join = {dest.id, step.id}
	}
	return {source.id, dest.id}, join, true
}
