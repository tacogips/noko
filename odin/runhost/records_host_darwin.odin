#+build darwin
package runhost

// The records effect: one call of a state store on a pool worker
// (docs/migration/noko-state-steps.md section 11).

import "core:mem"
import "core:sys/posix"
import fpl "../flowplan"
import fr "../flowrun"
import statestephost "../statestep/host"

// Filled by the coordinator, then only read and written by one worker until the
// job is joined.
@(private)
Records_Slot :: struct {
	a:          mem.Allocator, // used by the worker and its record server; the session allocator is thread safe
	view:       fpl.Records_View, // lifetime: owned by s.admitted.handle, released after the pool is destroyed
	workflow:   string, // lifetime: owned by s.admitted.handle
	node, step: string, // lifetime: owned by s.admitted.handle
	grant:      State_Grant, // lifetime: its strings borrow argv, which outlives the session
	links:      statestephost.Route_Link, // lifetime: owned by the caller of the run
	request_id: [32]u8,
	limit:      int,
	out:        [fr.MAX_RESULT_BYTES]u8,
}

@(private)
records_prepare :: proc(s: ^Session, slot_idx: int, ticket: fr.Ticket) -> bool {
	if !s.admitted.has || .Records not_in s.authority {return false}
	handle := &s.admitted.handle
	summary, summarized := fpl.summary(handle)
	sv, found := fpl.step(handle, fpl.Step_Index(ticket.step))
	if !summarized || !found {return false}
	node, known := fpl.node(handle, sv.node)
	view, is_records := fpl.records(handle, sv.node)
	if !known || !is_records {return false}
	slot := s.steps.records[slot_idx]
	if slot == nil {
		err: mem.Allocator_Error
		slot, err = new(Records_Slot, s.a)
		if err != nil {return false}
		s.steps.records[slot_idx] = slot
	}
	mem.zero_explicit(slot, size_of(Records_Slot))
	slot.a = s.a
	slot.view = view
	slot.workflow = summary.id
	slot.node = node.id
	slot.step = sv.id
	slot.grant = s.req.state_grant
	slot.links = s.req.links
	slot.request_id = state_request_id(s.identity, ticket.serial)
	slot.limit = fr.result_limit(.Records, ticket.wave)
	return true
}

// Runs on the job's worker thread.
@(private)
records_work :: proc(ctx: rawptr, job: ^fr.Job) {
	slot := (^Records_Slot)(ctx)
	request := statestephost.Request {
		op = slot.view.op,
		input_as = slot.view.input_as,
		config = slot.view.config,
		input = job.eff.input,
		dir = slot.grant.dir,
		workflow = slot.workflow,
		node = slot.node,
		step = slot.step,
		request_id = slot.request_id,
		allow = slot.grant.allow[:slot.grant.n],
		limit = slot.limit,
		stop = {ctx = job, check = fr.job_cancelled},
		link = slot.links,
	}
	n, outcome := statestephost.execute(request, slot.out[:], slot.a)
	switch outcome {
	case .Done: fr.job_command_done(job, slot.out[:n], false)
	case .Failed: fr.job_command_done(job, slot.out[:n], true)
	case .Lost: fr.job_command_lost(job, false)
	case .Stopped: fr.job_command_stopped(job)
	case .No_Memory: fr.job_command_lost(job, true)
	}
}

// The state directory is a real private directory of this user and is not the
// run store.
@(private)
state_dir_ok :: proc(s: ^Session, out: ^Report) -> bool {
	state_fd, state_device, state_inode, reason := walk_root(s.req.state_grant.dir)
	if reason != .None {
		set_store_error(out, reason, .Acquire)
		return false
	}
	posix.close(posix.FD(state_fd))
	root_fd, device, inode, root_reason := walk_root(s.req.root)
	if root_reason != .None {
		set_store_error(out, root_reason, .Acquire)
		return false
	}
	posix.close(posix.FD(root_fd))
	if state_device == device && state_inode == inode {
		set_store_error(out, .Policy, .Acquire)
		return false
	}
	return true
}
