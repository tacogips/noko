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
	// The run lock could not be released. Read only after join. It says nothing
	// about what was committed.
	release_failed: bool,
	close_lock:     Probe_Close, // closes the run lock, once
	plan:          fp.Plan,
	owner:         fpl.Owner,
	lock:          store.Owner,
	root_fd:       i32,
	device, inode: u64,
	header:        rs.Header,
	allocator:     mem.Allocator,
}

// What waiting for the run directory's owner needs. Times are since the wait
// began.
@(private)
Lock_Ops :: struct {
	user:    rawptr,
	acquire: proc(user: rawptr) -> (u64, store.Status),
	release: proc(user: rawptr, token: u64),
	elapsed: proc(user: rawptr) -> time.Duration,
	pause:   proc(user: rawptr, pause: time.Duration),
}

// Waits for a busy owner for at most LOCK_WAIT. No retry starts and no owner is
// kept at or after the limit: a late one is released here, once. A latched
// cancellation does not end the wait, so that it can still be recorded.
@(private)
wait_owner :: proc(ops: Lock_Ops) -> (token: u64, held: bool) {
	for ops.elapsed(ops.user) < LOCK_WAIT {
		got, status := ops.acquire(ops.user)
		if status.reason == .None {
			if ops.elapsed(ops.user) < LOCK_WAIT {return got, true}
			ops.release(ops.user, got)
			break
		}
		if status.reason != .Busy {break}
		left := LOCK_WAIT - ops.elapsed(ops.user)
		if left <= 0 {break}
		ops.pause(ops.user, min(LOCK_PAUSE, left))
	}
	return 0, false
}

@(private)
Disk_Wait :: struct {
	session: ^Session,
	since:   time.Tick,
}

// The one release of a held run lock, on time or late. A failure is recorded
// apart from the durable result and the close is never tried again.
@(private)
session_release :: proc(s: ^Session, token: u64) {
	if s.close_lock(&s.lock, token).reason != .None {s.release_failed = true}
}

// lifetime: wait lives in the caller's frame and is used only during execute.
@(private)
disk_lock_ops :: proc(wait: ^Disk_Wait) -> Lock_Ops {
	return {
		user = wait,
		acquire = proc(user: rawptr) -> (u64, store.Status) {
			s := (^Disk_Wait)(user).session
			return store.acquire(&s.lock, s.root_fd, s.device, s.inode)
		},
		release = proc(user: rawptr, token: u64) {
			session_release((^Disk_Wait)(user).session, token)
		},
		elapsed = proc(user: rawptr) -> time.Duration {
			return time.tick_since((^Disk_Wait)(user).since)
		},
		pause = proc(user: rawptr, pause: time.Duration) {
			time.sleep(pause)
		},
	}
}

// The session owns its own compiled copy of the live plan.
@(private)
session_create :: proc(source: []u8, header: rs.Header, allocator: mem.Allocator) -> ^Session {
	s, err := new(Session, allocator)
	if err != nil {return nil}
	s.allocator, s.root_fd, s.header = allocator, -1, header
	s.close_lock = store.close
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
	// lifetime: s is on the heap. The writer owns it and joins the thread, in
	// finish, before session_destroy frees it.
	s.worker = thread.create_and_start_with_poly_data(s, session_run)
	return s.worker != nil
}

@(private)
session_run :: proc(s: ^Session) {
	wait := Disk_Wait{s, time.tick_now()}
	s.uncertain = execute(s, disk_lock_ops(&wait))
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
execute :: proc(s: ^Session, ops: Lock_Ops) -> (uncertain: bool) {
	token, held := wait_owner(ops)
	if !held {return false}
	defer session_release(s, token)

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
