#+build darwin
package instancehost

import "core:mem"
import "core:mem/virtual"
import "core:sync"
import "core:thread"
import rq "../appscreens/operations/request"
import x "../instanceexecution"
import ins "../instances"
import rh "../runhost"

Job :: struct {
	using flags: Job_Flags,
	root: string,
	proposal: Proposal,
	guard: Guard,
	observer: Observer,
	worker: ^thread.Thread,
	allocator: mem.Allocator,
}

@(private)
Job_Flags :: struct {
	mutex: sync.Mutex,
	changed: sync.Cond,
	closing, entered, ready, done: bool,
	result: Result,
}

// Optional observations for external fixtures. Callbacks run outside the job
// mutex and outside the store visitor. They never select a receipt or effect.
Observer :: struct {
	ctx: rawptr,
	before: proc(ctx: rawptr, stage: Stage),
	entered: proc(ctx: rawptr),
	journaled: proc(ctx: rawptr),
	closing: proc(ctx: rawptr),
	joined: proc(ctx: rawptr),
}

@(private)
job_before :: proc(ctx: rawptr, stage: Stage) {
	job := (^Job)(ctx)
	if job.observer.before != nil {job.observer.before(job.observer.ctx, stage)}
}

@(private)
job_issue :: proc(ctx: rawptr, stage: Stage) -> bool {
	job := (^Job)(ctx)
	sync.mutex_lock(&job.mutex)
	allowed := !job.closing
	if allowed && stage == .Engine {job.entered = true}
	sync.mutex_unlock(&job.mutex)
	if allowed && stage == .Engine && job.observer.entered != nil {job.observer.entered(job.observer.ctx)}
	return allowed
}

@(private)
job_journaled :: proc(ctx: rawptr) {
	job := (^Job)(ctx)
	sync.mutex_lock(&job.mutex)
	job.ready = true
	sync.cond_broadcast(&job.changed)
	sync.mutex_unlock(&job.mutex)
	if job.observer.journaled != nil {job.observer.journaled(job.observer.ctx)}
}

@(private)
job_run :: proc(job: ^Job) {
	result := Result{failure = "Resource"}
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) == nil {
		context.allocator = virtual.arena_allocator(&arena)
		context.temp_allocator = context.allocator
		result = run_local(job.root, job.proposal, .Confirm, true, job.guard,
			{ctx = job, before = job_before, issue = job_issue, journaled = job_journaled})
		virtual.arena_destroy(&arena)
	}
	sync.mutex_lock(&job.mutex)
	job.result, job.done = result, true
	sync.cond_broadcast(&job.changed)
	sync.mutex_unlock(&job.mutex)
}

// One hub worker owns a job and is its only closer. root, guard and observer
// refer to storage their caller keeps through the physical join.
job_start :: proc(root: string, proposal: Proposal, guard: Guard, observer: Observer, a: mem.Allocator) -> (^Job, bool) {
	job, err := new(Job, a)
	if err != nil || job == nil {return nil, false}
	job.root, job.proposal, job.guard, job.observer, job.allocator = root, proposal, guard, observer, a
	// lifetime: the hub worker owns the heap job and joins before freeing it.
	handle := thread.create_and_start_with_poly_data(job, job_run)
	if handle == nil {
		free(job, a)
		return nil, false
	}
	job.worker = handle
	return job, true
}

@(private)
job_destroy :: proc(owner: ^^Job) {
	job := owner^
	thread.destroy(job.worker)
	if job.observer.joined != nil {job.observer.joined(job.observer.ctx)}
	free(job, job.allocator)
	owner^ = nil
}

job_poll :: proc(owner: ^^Job) -> (Result, bool) {
	job := owner^
	if job == nil {return {}, false}
	sync.mutex_lock(&job.mutex)
	done, result := job.done, job.result
	sync.mutex_unlock(&job.mutex)
	if !done {return {}, false}
	job_destroy(owner)
	return result, true
}

// The supervisor's grace includes this entire synchronous close. Only our
// engine's journal callback can authorize a cancellation attempt.
job_close :: proc(owner: ^^Job) {
	job := owner^
	if job == nil {return}
	sync.mutex_lock(&job.mutex)
	job.closing = true
	sync.cond_broadcast(&job.changed)
	sync.mutex_unlock(&job.mutex)
	if job.observer.closing != nil {job.observer.closing(job.observer.ctx)}
	sync.mutex_lock(&job.mutex)
	for job.entered && !job.ready && !job.done {
		sync.cond_wait(&job.changed, &job.mutex)
	}
	cancel := job.entered && job.ready && !job.done
	sync.mutex_unlock(&job.mutex)
	if cancel {cancel_owned(job.root, job.proposal)}
	job_destroy(owner)
}

@(private)
Cancel_Call :: struct {
	root: string,
	proposal: Proposal,
}

@(private)
visit_cancel :: proc(ctx: rawptr, p: ^ins.Key_View) -> ins.Change {
	call := (^Cancel_Call)(ctx)
	wanted := call.proposal.record
	c, retired := decision_context(p, wanted.session)
	if retired || !subject_matches(call.proposal.subject, p) || !rq.matches(wanted, c.target) ||
	   !root_matches(call.root, call.proposal.subject.root) {return {}}
	buf: [PATH_CAP]u8
	root := session_path(buf[:], call.root, wanted.session)
	if root == "" {return {}}
	parent := rh.Instance_Root_Pin{call.proposal.subject.root.device, call.proposal.subject.root.inode}
	d := x.decide(c, {op = .Cancel, session = wanted.session, expected = wanted.revision,
		journaled = rh.pinned_journaled(root, wanted.session, parent)})
	if d.reason != .None {return {}}
	change := ins.Change{effect = d.effect, record = d.record, set_reason = d.first}
	change.reason, _ = ins.text_make("application quit")
	switch rh.pinned_cancel_checked(root, wanted.session, wanted.selected.revision, wanted.selected.instance, context.allocator, parent) {
	case .Requested: return change
	case .Settled:
		terminal := rh.pinned_terminal(root, wanted.session, wanted.selected.revision, wanted.selected.instance, parent)
		phase, confirmed := end_phase(terminal.end)
		if confirmed {
			change.effect, change.record.phase = .Update, phase
			change.set_reason = d.first && phase == .Cancelled
			return change
		}
	case .Unavailable, .Failed:
	}
	return {}
}

@(private)
cancel_owned :: proc(root: string, proposal: Proposal) {
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {return}
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	context.temp_allocator = context.allocator
	call := Cancel_Call{root, proposal}
	pin := proposal.subject.root
	target := scope_target(root, &call.proposal.subject)
	_ = ins.execution_transact(target, ins.text_string(&call.proposal.subject.identity), true, &pin, &call, visit_cancel)
}
