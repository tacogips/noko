#+build darwin
package webcli

// One owned execution of an admitted compute plan. The session thread is the
// only writer of its run directory. It reaches durable state only through
// runstate decisions and runstore publication, and installs no signal handler.

import "base:intrinsics"
import "core:mem"
import "core:thread"
import "core:time"
import fp "../flowplan"
import fpl "../flowplan/local"
import fr "../flowrun"
import rs "../runstate"
import store "../runstore"

@(private)
DEADLINE_MS :: 600_000
@(private)
LOCK_WAIT :: 10 * time.Second
@(private)
LOCK_PAUSE :: 20 * time.Millisecond

@(private)
Session :: struct {
	worker:        ^thread.Thread,
	cancel, done:  i32, // atomics
	uncertain:     bool, // read only after join
	plan:          fp.Plan,
	owner:         fpl.Owner,
	lock:          store.Owner,
	root_fd:       i32,
	device, inode: u64,
	header:        rs.Header,
	allocator:     mem.Allocator,
}

// The session owns its own compiled copy of the live plan.
@(private)
session_create :: proc(source: []u8, header: rs.Header, allocator: mem.Allocator) -> ^Session {
	s, err := new(Session, allocator)
	if err != nil {return nil}
	s.allocator, s.root_fd, s.header = allocator, -1, header
	diagnostic: fp.Diagnostic
	s.plan, diagnostic = fp.compile(source, nil, allocator)
	code := fp.Code.Internal
	if s.plan != nil && diagnostic.code == .None {
		s.owner, code = fpl.open_owner(&s.plan, {roles = {.Compute}}, allocator)
	}
	if code != .None {
		session_destroy(s)
		return nil
	}
	return s
}

// Call only for a session that never started or has been joined.
@(private)
session_destroy :: proc(s: ^Session) {
	if s.worker != nil {thread.destroy(s.worker)}
	fpl.release_owner(&s.owner)
	fp.release(&s.plan)
	close_fd(s.root_fd)
	free(s, s.allocator)
}

@(private)
session_start :: proc(s: ^Session) -> bool {
	s.worker = thread.create(session_run)
	if s.worker == nil {return false}
	s.worker.data = s
	thread.start(s.worker)
	return true
}

@(private)
session_run :: proc(t: ^thread.Thread) {
	s := (^Session)(t.data)
	s.uncertain = execute(s)
	intrinsics.atomic_store(&s.done, 1)
}

// The next decision of the sequential compute loop. A literal or pass node
// succeeds and a fail node fails, without payload. Nothing else is admitted.
@(private)
next_command :: proc(head: ^rs.Workspace, plan: ^fr.Plan) -> rs.Command {
	entries := rs.active_view(head)
	if len(entries) == 0 {return {event = {op = .Reserve}}}
	entry := entries[0]
	if entry.phase == .Reserved {return {event = {op = .Dispatch, key = entry.key}}}
	outcome: rs.Outcome = .Failed if fr.plan_node_kind(plan, entry.key.ticket.step) == .Fail else .Success
	return {event = {op = .Complete, key = entry.key, outcome = outcome}}
}

// Returns true only when a commit has an unknown result. Every other failure
// ends the session with whatever was durably committed.
@(private)
execute :: proc(s: ^Session) -> (uncertain: bool) {
	// A busy owner is waited for, also while cancellation is latched, so the
	// cancellation can still be recorded.
	waiting := time.tick_now()
	token: u64
	for {
		status: store.Status
		token, status = store.acquire(&s.lock, s.root_fd, s.device, s.inode)
		if status.reason == .None {break}
		if status.reason != .Busy || time.tick_since(waiting) >= LOCK_WAIT {return false}
		time.sleep(LOCK_PAUSE)
	}
	defer _ = store.close(&s.lock, token)

	head, head_err := new(rs.Workspace, s.allocator)
	scratch, scratch_err := new(rs.Workspace, s.allocator)
	// The workspaces swap, so both are released through the final pointers.
	defer {
		if head != nil {free(head, s.allocator)}
		if scratch != nil {free(scratch, s.allocator)}
	}
	if head_err != nil || scratch_err != nil {return false}
	plan := fpl.owner_plan(&s.owner)
	binding := store.Binding{plan = plan, identity = s.header.identity}
	origin := time.tick_now()
	created, stamp := store.create(&s.lock, token, s.header, binding, head)
	if created.status.reason != .None {return created.status.reason == .Unknown_Commit}

	for {
		if _, ended := rs.terminal_view(head); ended {return false}
		sample := rs.Sample {
			now_ms = u64(time.tick_since(origin) / time.Millisecond),
			cancel = intrinsics.atomic_load(&s.cancel) != 0,
		}
		command := next_command(head, plan)
		if sample.now_ms < head.last_ms {command = {event = {op = .Stop, reason = .Clock_Lost}}}
		revision := rs.head_revision(head)
		decision := rs.prepare(head, plan, s.header.identity, revision, sample, command, scratch)
		if decision.status != .Prepared {
			// Never spin on a decision that cannot progress.
			command = {event = {op = .Stop, reason = .Internal}}
			decision = rs.prepare(head, plan, s.header.identity, revision, sample, command, scratch)
			if decision.status != .Prepared {return false}
		}
		result, successor := store.append(&s.lock, token, stamp, head, binding, sample, command, decision.record, nil, nil, scratch)
		if result.status.reason != .None {return result.status.reason == .Unknown_Commit}
		stamp = successor
		head, scratch = scratch, head
	}
}
