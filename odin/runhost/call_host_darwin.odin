#+build darwin
package runhost

// The workflow call effect (docs/migration/noko-workflow-calls.md section 8):
// one pool worker binds the step input, finds or creates the one child run of
// its ticket and runs it to its end with the ordinary coordinator.

import "base:intrinsics"
import "core:mem"
import "core:sync"
import "core:strings"
import fpl "../flowplan"
import fr "../flowrun"
import rs "../runstate"
import sg "../stepgrant"
import pxl "../pluginexec/local"
import px "../pluginexec"
import wc "../workflowcall"

@(private)
CALL_BUSY_TRIES :: 250 // 20 ms each: someone reads the child by hand

// What the child session reads from its caller and what it hands back.
// lifetime: part of a Call_Slot of the parent Session. Borrowed by one worker
// until its job is joined.
@(private)
Call_Frame :: struct {
	mixed: rs.Mixed_Dispatch,
	mixed_source: rs.Ref,
	tree:       ^Call_Tree, // lifetime: owned by the root Session
	parent:     Platform,
	job:        ^fr.Job, // lifetime: the pool's job, live until joined
	name:       wc.Call_Name,
	callee:     int,
	depth:      u32,
	bindings:   [fr.MAX_CALL_PARAMETERS]fpl.Binding, // lifetime: into the slot's pool or the job input
	n_bindings: int,
	end:        wc.Child_End,
	has_end:    bool,
	text:       [fr.MAX_RESULT_BYTES]u8,
	text_n:     int, // the child's text length, also when it did not fit
}

// Filled by the coordinator, then used by one worker until the job is joined.
@(private)
Call_Slot :: struct {
	a:           mem.Allocator,
	input_as:    fpl.Call_Input,
	parameter:   string, // lifetime: borrows s.admitted.handle, released after the pool joined
	step:        string, // lifetime: owned by s.plan
	callee:      int,
	serial:      u32,
	item:        u32,
	parent_name: wc.Call_Name,
	parent_end:  u64, // the parent's deadline in its clock
	limit:       int,
	parent_need: sg.Needs, // what the calling session holds; the child gets no more
	frame:       Call_Frame,
	rows:        [fr.MAX_CALL_PARAMETERS]fr.Call_Row,
	pool:        [fr.MAX_JOINED_BYTES]u8,
}

@(private)
call_prepare :: proc(s: ^Session, slot_idx: int, ticket: fr.Ticket) -> bool {
	tree := s.calls.tree
	if tree == nil || !s.admitted.has {return false}
	handle := &s.admitted.handle
	sv, found := fpl.step(handle, fpl.Step_Index(ticket.step))
	if !found {return false}
	view, is_call := fpl.workflow(handle, sv.node)
	if !is_call {return false}
	callee := -1
	for row, i in tree.callees.rows[:tree.callees.n] {
		if row.id == view.id {callee = i}
	}
	depth := u32(0)
	parent_name: wc.Call_Name
	if frame := s.calls.frame; frame != nil {
		depth, parent_name = frame.depth, frame.name
	}
	// The closure check bounds the chain; a deeper one is never started.
	if callee < 0 || depth >= wc.MAX_DEPTH {return false}
	slot := s.steps.calls[slot_idx]
	if slot == nil {
		err: mem.Allocator_Error
		slot, err = new(Call_Slot, s.a)
		if err != nil {return false}
		s.steps.calls[slot_idx] = slot
	}
	mem.zero_explicit(slot, size_of(Call_Slot))
	slot.a = s.a
	slot.input_as, slot.parameter = view.input_as, view.parameter
	slot.step = fr.plan_step_id(s.plan, ticket.step)
	slot.callee = callee
	slot.parent_need = s.authority
	slot.serial, slot.item = ticket.serial, ticket.item
	slot.parent_name = parent_name
	slot.parent_end = s.head.header.start_ms + s.head.header.deadline_ms
	slot.limit = fr.result_limit(.Workflow, ticket.wave)
	slot.frame.tree = tree
	slot.frame.parent = s.platform
	slot.frame.callee = callee
	slot.frame.depth = depth + 1
	if ticket.wave != 0 && s.head.mixed.source.ticket.serial != 0 {
		if depth != 0 || ticket.item != 1 || ticket.wave != s.head.mixed.source.ticket.serial ||
		   s.head.mixed.dispatch[1].key.ticket != ticket {return false}
		slot.frame.mixed = s.head.mixed.dispatch[1]
		slot.frame.mixed_source = s.head.mixed.source.output
	}
	return true
}

// Builds the values of the callee's parameters from the step input. None for a
// usable input.
@(private)
call_bindings :: proc(slot: ^Call_Slot, input: []u8) -> wc.Reason {
	frame := &slot.frame
	switch slot.input_as {
	case .Object:
		n, why := fr.call_object(input, &slot.rows, slot.pool[:])
		switch why {
		case .None:
		case .Json: return .Input_Json
		case .Object: return .Input_Object
		case .Count: return .Input_Count
		case .Name: return .Input_Name
		case .Value: return .Input_Value
		}
		for i in 0 ..< n {
			row := slot.rows[i]
			frame.bindings[i] = {
				name = string(slot.pool[row.name.off:row.name.off + row.name.len]),
				value = string(slot.pool[row.value.off:row.value.off + row.value.len]),
			}
		}
		frame.n_bindings = n
	case .Text:
		if !fr.text_valid(input) {return .Input_Value}
		frame.bindings[0] = {name = slot.parameter, value = string(input)}
		frame.n_bindings = 1
	case .None:
		frame.n_bindings = 0
	}
	return .None
}

// The reservation record of one try.
@(private)
call_record_state :: proc(tree: ^Call_Tree, slot: ^Call_Slot, name: wc.Call_Name, run_id: u64) -> wc.Record_State {
	leaf: [34]u8
	record_name := wc.entry_name('r', name, &leaf)
	data: [wc.RECORD_BYTES + 1]u8
	n, reason := read_private_file(tree.calls_fd, record_name, data[:], 0, tree.device)
	#partial switch reason {
	case .None:
	case .Missing: return .Missing
	case .Bad_Result: return .Damaged // longer than a record
	case: return .Unreadable
	}
	record, ok := wc.record_decode(name, data[:n])
	if !ok {return .Damaged}
	if record.parent != slot.parent_name || record.serial != slot.serial || record.callee != u32(slot.callee) ||
	   record.run_id != run_id || (slot.frame.mixed.generation != 0 &&
	   (record.item != slot.item || record.depth != slot.frame.depth || string(record.step[:record.step_n]) != slot.step)) {
		return .Foreign
	}
	return .Valid
}

// The child journal under the path that the try's name and run id give. It does
// not depend on the reservation record.
@(private)
call_journal_state :: proc(tree: ^Call_Tree, name: wc.Call_Name, run_id: u64) -> wc.Journal_State {
	leaf: [34]u8
	child := wc.entry_name('c', name, &leaf)
	child_fd, child_reason := open_named_dir(tree.calls_fd, child)
	if child_reason == .Missing {return .Absent}
	if child_reason != .None {return .Unreadable}
	defer close_fd(child_fd)
	idname := id_hex(run_id)
	run_fd, run_reason := open_named_dir(child_fd, string(idname[:]))
	if run_reason == .Missing {return .Absent}
	if run_reason != .None {return .Unreadable}
	defer close_fd(run_fd)
	exists, uncertain := entry_exists(run_fd, "journal")
	if uncertain {return .Unreadable}
	return .Present if exists else .Absent
}

// What one try of this ticket looks like. No journal proves that nothing was
// launched: drive runs only after st.create returned success.
@(private)
call_probe :: proc(tree: ^Call_Tree, slot: ^Call_Slot, name: wc.Call_Name, run_id: u64) -> wc.Try_State {
	return wc.try_state(call_record_state(tree, slot, name, run_id), call_journal_state(tree, name, run_id))
}

@(private)
call_fail :: proc(job: ^fr.Job, why: wc.Reason, name: wc.Call_Name) {
	evidence: [wc.EVIDENCE_BYTES]u8
	n := wc.render_failure(&evidence, why, name)
	fr.job_command_done(job, evidence[:n], true)
}

// Reserves one try: the record first, then the child's private store root.
// False when the job was completed here; nothing was launched then.
@(private)
call_reserve :: proc(slot: ^Call_Slot, job: ^fr.Job, name: wc.Call_Name, run_id: u64) -> bool {
	tree := slot.frame.tree
	if intrinsics.atomic_add(&tree.runs, 1) >= wc.MAX_RUNS {
		intrinsics.atomic_sub(&tree.runs, 1)
		call_fail(job, .Call_Limit, {})
		return false
	}
	record := wc.Record {
		parent = slot.parent_name,
		run_id = run_id,
		serial = slot.serial,
		item = slot.item,
		depth = slot.frame.depth,
		callee = u32(slot.callee),
	}
	record.step_n = u32(copy(record.step[:], slot.step))
	data := wc.record_encode(name, record)
	leaf: [34]u8
	if write_immutable(tree.calls_fd, wc.entry_name('r', name, &leaf), data[:], tree.device) != .None {
		fr.job_command_lost(job, true)
		return false
	}
	call_cut("call_record")
	fd, reason := make_host_dir(tree.calls_fd, wc.entry_name('c', name, &leaf))
	if reason != .None {
		fr.job_command_lost(job, true)
		return false
	}
	close_fd(fd)
	call_cut("call_dir")
	return true
}

@(private)
child_snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot {
	frame := (^Call_Frame)(ctx)
	source := frame.tree.callees.rows[frame.callee].source
	copy_of, err := make([]u8, len(source), a)
	if err != nil {return {status = .Out_Of_Memory}}
	copy(copy_of, source)
	return {status = .Ok, bytes = copy_of, backing = copy_of}
}

// A cancel of the parent, a drain of its pool or a signal of the process.
@(private)
child_signalled :: proc(ctx: rawptr) -> bool {
	return fr.job_cancelled((^Call_Frame)(ctx).job)
}

@(private)
child_now :: proc(ctx: rawptr) -> (u64, bool) {
	return now_of((^Call_Frame)(ctx).parent)
}

@(private)
child_boot :: proc(ctx: rawptr) -> ([16]u8, bool) {
	return boot_of((^Call_Frame)(ctx).parent)
}

@(private)
child_wait :: proc(ctx: rawptr, ms: u64) {
	parent := (^Call_Frame)(ctx).parent
	if parent.wait_ms != nil {
		parent.wait_ms(parent.ctx, ms)
	} else {
		fr.native_wait_ms(ms)
	}
}

// The resolver seam of the parent, for a child session.
@(private)
child_resolve_plugin :: proc(ctx: rawptr, env: pxl.Env, want: px.Step_Want, target: ^pxl.Step_Target, a: mem.Allocator) -> px.Step_Refusal {
	parent := (^Call_Frame)(ctx).parent
	return parent.resolve_plugin(parent.ctx, env, want, target, a)
}

// Only the root arms signals, writes output and gates creation.
@(private)
child_platform :: proc(frame: ^Call_Frame) -> Platform {
	platform := Platform {
		ctx = frame,
		snapshot = child_snapshot,
		signalled = child_signalled,
		wait_ms = child_wait,
		now_ms = child_now,
		boot_uuid = child_boot,
	}
	if frame.parent.resolve_plugin != nil {platform.resolve_plugin = child_resolve_plugin}
	when RUNHOST_DRIVER {
		platform.after_create = driver_call_host
		if driver_call_barrier_wanted() {platform.barrier = driver_call_barrier}
	}
	return platform
}

// True when the run ended in a view report and the stored receipt names exactly
// this head. A failed receipt repair leaves the rebuilt head but neither.
@(private)
call_view_acknowledged :: proc(s: ^Session) -> bool {
	return s.out.kind == .View_Report && control_receipt_exact(s)
}

// The terminal cause of a child, and its final text after a success, copied
// while the child still owns its store. Without a frame nothing happens. A head
// whose publication is not acknowledged ends the call as unproven.
@(private)
call_capture :: proc(s: ^Session) {
	frame := s.calls.frame
	if frame == nil || s.head == nil {return}
	terminal, text, ok := rs.terminal_result(s.head)
	if !ok {return}
	end: wc.Child_End
	switch terminal.cause {
	case .None: return
	case .Succeeded: end = .Succeeded
	case .Failed: end = .Failed
	case .Step_Limit: end = .Step_Limit
	case .Timeout: end = .Timeout
	case .Cancelled: end = .Cancelled
	case .Exhausted: end = .Exhausted
	case .Internal, .Out_Of_Memory: end = .Internal
	case .Ambiguous, .Stalled: end = .Uncertain
	}
	frame.end = wc.consumed_end(end, call_view_acknowledged(s))
	frame.has_end = true
	if frame.end == .Uncertain {return}
	frame.text_n = len(text)
	if len(text) <= len(frame.text) {copy(frame.text[:], text)}
}

// Runs or reopens the child of one try and completes the job from its end.
@(private)
call_child :: proc(slot: ^Call_Slot, job: ^fr.Job, name: wc.Call_Name, run_id: u64, op: Operation) {
	frame := &slot.frame
	tree := frame.tree
	frame.name = name
	leaf: [34]u8
	root: [1280]u8
	n := copy(root[:], tree.root[:tree.root_n])
	n += copy(root[n:], "/")
	n += copy(root[n:], wc.entry_name('c', name, &leaf))
	row := tree.callees.rows[frame.callee]
	req := Request {
		op = op,
		verb = operation_name(op),
		root = string(root[:n]),
		run_id = run_id,
	}
	if op == .Run {
		// The child's deadline is never earlier than its parent's.
		now, ok := now_of(frame.parent)
		left, live := child_deadline_ms(slot.parent_end, now)
		if !ok || !live {
			fr.job_command_lost(job, true)
			return
		}
		req.file = row.id
		req.max_steps = tree.callees.max_steps
		req.deadline_ms = left
	}
	// The child gets exactly the needs of its own subtree, taken from the root's
	// request and never more than the parent holds.
	row_need, known := sg.from_bits(row.needs)
	given, within := sg.narrow(slot.parent_need, row_need)
	if !known || !within {
		fr.job_command_lost(job, op == .Run)
		return
	}
	if frame.mixed.generation != 0 && given != (sg.Needs{.Plugin}) {
		fr.job_command_lost(job,true)
		return
	}
	child_grants(&req, tree.req, given)
	report, err := new(Report, tree.a)
	if err != nil {
		fr.job_command_lost(job, op == .Run)
		return
	}
	defer {
		mem.zero_explicit(report, size_of(Report))
		free(report, tree.a)
	}
	for _ in 0 ..< CALL_BUSY_TRIES {
		frame.end, frame.has_end, frame.text_n = {}, false, 0
		_ = execute_with_host(req, child_platform(frame), nil, tree.a, report, nil, false, nil, nil, frame)
		if report.cleanup_failed {sync.atomic_store(&tree.cleanup_failed, true)}
		busy := report.kind == .Error && strings.has_prefix(report_code(report), "busy")
		// The admission probes of a reopen saw the stop and wrote nothing. The
		// next try sees it first, prepares only the removal and records the end.
		stopped := report.kind == .Error && report_code(report) == "cancelled"
		if op != .Resume || frame.has_end || !(stopped || busy && !fr.job_cancelled(job)) {break}
		child_wait(frame, 20)
	}
	call_cut("call_child_done")
	call_settle(slot, job, report, name, run_id)
}

@(private)
call_settle :: proc(slot: ^Call_Slot, job: ^fr.Job, report: ^Report, name: wc.Call_Name, run_id: u64) {
	frame := &slot.frame
	if report.has_unknown {
		fr.job_command_lost(job, false)
		return
	}
	if frame.has_end {
		outcome, why := wc.settle(frame.end, fr.job_cancelled(job), frame.text_n, slot.limit)
		switch outcome {
		case .Done: fr.job_command_done(job, frame.text[:frame.text_n], false)
		case .Failed: call_fail(job, why, name)
		case .Stopped: fr.job_command_stopped(job)
		case .Lost: fr.job_command_lost(job, false)
		}
		return
	}
	code := report_code(report) if report.kind == .Error else ""
	state := call_probe(frame.tree, slot, name, run_id)
	// Admission refusals: no journal, so nothing ran. Conflicting evidence
	// proves no such thing.
	if state == .Debris || state == .Absent {
		switch code {
		case "cancelled":
			// The child's admission saw the parent job's stop. Nothing ran.
			if fr.job_cancelled(job) {
				fr.job_command_stopped(job)
				return
			}
		case "input_unknown":
			call_fail(job, .Input_Unknown, name)
			return
		case "input_missing":
			call_fail(job, .Input_Missing, name)
			return
		case "invalid_plan", "limit":
			call_fail(job, .Child_Refused, name)
			return
		}
	}
	fr.job_command_lost(job, state == .Debris && code != "")
}

// Runs on the job's worker thread.
@(private)
call_work :: proc(ctx: rawptr, job: ^fr.Job) {
	slot := (^Call_Slot)(ctx)
	slot.frame.job = job
	if why := call_bindings(slot, transmute([]u8)job.eff.input); why != .None {
		call_fail(job, why, {})
		return
	}
	if slot.frame.mixed.generation != 0 {
		d := slot.frame.mixed
		tree := slot.frame.tree
		name, id := wc.call_name(slot.parent_name, slot.serial, 0)
		if d.generation != 1 || d.input != ref_of(transmute([]u8)job.eff.input) {
			fr.job_command_lost(job,true)
			return
		}
		state, ok := mixed_call_entries(tree,rs.Mixed_Dispatch{})
		if !ok || state.child || state.record {
			fr.job_command_lost(job,false)
			return
		}
		if call_reserve(slot,job,name,id) {call_child(slot,job,name,id,.Run)}
		return
	}
	names: [wc.MAX_TRIES]wc.Call_Name
	ids: [wc.MAX_TRIES]u64
	tries: [wc.MAX_TRIES]wc.Try_State
	// An absent try does not end the walk: a later one may hold evidence.
	for t in 0 ..< wc.MAX_TRIES {
		names[t], ids[t] = wc.call_name(slot.parent_name, slot.serial, u8(t))
		tries[t] = call_probe(slot.frame.tree, slot, names[t], ids[t])
		if tries[t] == .Published || tries[t] == .Uncertain {break}
	}
	action, t := wc.decide_call(tries)
	switch action {
	case .Refuse: fr.job_command_lost(job, true)
	case .Uncertain: fr.job_command_lost(job, false)
	case .Create:
		if call_reserve(slot, job, names[t], ids[t]) {call_child(slot, job, names[t], ids[t], .Run)}
	case .Reopen: call_child(slot, job, names[t], ids[t], .Resume)
	}
}
