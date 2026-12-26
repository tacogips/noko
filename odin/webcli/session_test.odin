#+test
#+build darwin
package webcli

import "base:intrinsics"
import "core:c"
import "core:crypto/sha2"
import "core:mem"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"
import fpl "../flowplan/local"
import fr "../flowrun"
import rs "../runstate"
import store "../runstore"

// An allocator that refuses exactly one request, counted from zero. A negative
// target refuses none.
@(private)
Denying :: struct {
	backing:              mem.Allocator,
	target, seen, denied: int,
}

@(private)
denying :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> ([]u8, mem.Allocator_Error) {
	d := (^Denying)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		index := d.seen
		d.seen += 1
		if index == d.target {
			d.denied += 1
			return nil, .Out_Of_Memory
		}
	}
	return d.backing.procedure(d.backing.data, mode, size, alignment, old_memory, old_size, location)
}

@(private = "file")
SESSION_SOURCE :: `{"format":"noko-plan-1","id":"report","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"synthetic"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

// What one construction under one denial left behind.
@(private = "file")
Attempt :: struct {
	requests, denied, live, bad: int,
	built:                       bool,
}

// Constructs through the allocator it is given, releases what it got and tells
// whether it got anything.
@(private = "file")
Construct :: #type proc(allocator: mem.Allocator) -> bool

@(private = "file")
attempt :: proc(construct: Construct, target: int) -> Attempt {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	state := Denying{backing = mem.tracking_allocator(&track), target = target}
	// lifetime: state and track outlive the construction, which keeps nothing.
	built := construct(mem.Allocator{denying, &state})
	return {state.seen, state.denied, len(track.allocation_map), len(track.bad_free_array), built}
}

@(private = "file")
attempt_ok :: proc(a: Attempt, denials: int) -> bool {
	return a.denied == denials && a.live == 0 && a.bad == 0
}

// The clean attempt that bounds a sweep must itself have built something.
@(private = "file")
baseline_ok :: proc(a: Attempt) -> bool {
	return a.built && a.requests > 0 && attempt_ok(a, 0)
}

// Count the requests of a clean construction, then deny each of them once. A
// later attempt may succeed. Returns the clean attempt, the one that denied the
// first request, the denial attempts made and how many attempts were wrong.
@(private = "file")
sweep :: proc(construct: Construct) -> (clean, first: Attempt, attempts, wrong: int) {
	clean = attempt(construct, -1)
	if !baseline_ok(clean) {wrong += 1}
	for i in 0 ..< clean.requests {
		attempts += 1
		denied := attempt(construct, i)
		if i == 0 {first = denied}
		if !attempt_ok(denied, 1) {wrong += 1}
	}
	return clean, first, attempts, wrong
}

@(private = "file")
construct_session :: proc(allocator: mem.Allocator) -> bool {
	source := SESSION_SOURCE
	header := rs.Header{identity = {run_id = 1, definition = 1, policy = 1}, limit = 8, deadline_ms = DEADLINE_MS}
	session := session_create(transmute([]u8)source, header, allocator)
	if session == nil {return false}
	session_destroy(session)
	return true
}

@(test)
session_allocation_failures_release_everything :: proc(t: ^testing.T) {
	clean, first, attempts, wrong := sweep(construct_session)
	testing.expect(t, baseline_ok(clean))
	// The first request is the session itself, without which nothing is built.
	testing.expect(t, !first.built)
	testing.expect_value(t, first.requests, 1)
	testing.expect_value(t, attempts, clean.requests)
	testing.expect_value(t, wrong, 0)
}

// The sweep over scripted constructions, so that it can be seen to fail.
@(test)
session_allocation_sweep_refuses_faulty_constructors :: proc(t: ^testing.T) {
	// A refused middle request is tolerated and the last index is still denied.
	tolerant :: proc(allocator: mem.Allocator) -> bool {
		a, a_err := mem.alloc(8, 8, allocator)
		if a_err != nil {return false}
		defer mem.free(a, allocator)
		b, b_err := mem.alloc(8, 8, allocator)
		if b_err == nil {defer mem.free(b, allocator)}
		c, c_err := mem.alloc(8, 8, allocator)
		if c_err == nil {mem.free(c, allocator)}
		return true
	}
	clean, first, attempts, wrong := sweep(tolerant)
	testing.expect(t, clean.built && !first.built)
	testing.expect_value(t, clean.requests, 3)
	testing.expect_value(t, attempts, 3)
	testing.expect_value(t, wrong, 0)

	// Releases everything and refuses cleanly, but never builds anything.
	never :: proc(allocator: mem.Allocator) -> bool {
		p, err := mem.alloc(8, 8, allocator)
		if err == nil {mem.free(p, allocator)}
		return false
	}
	clean, first, attempts, wrong = sweep(never)
	testing.expect(t, attempt_ok(clean, 0) && attempt_ok(first, 1))
	testing.expect_value(t, attempts, 1)
	testing.expect_value(t, wrong, 1)

	// What the leaking construction kept, returned to the backing afterwards.
	context.user_ptr = &[8]rawptr{}
	leaking :: proc(allocator: mem.Allocator) -> bool {
		kept := (^[8]rawptr)(context.user_ptr)
		p, err := mem.alloc(8, 8, allocator)
		if err != nil {return false}
		for &slot in kept {
			if slot == nil {
				slot = p
				break
			}
		}
		return true
	}
	clean, first, _, wrong = sweep(leaking)
	// Only the clean attempt kept a block, so only it is wrong.
	testing.expect_value(t, clean.live, 1)
	testing.expect_value(t, wrong, 1)
	for p in (^[8]rawptr)(context.user_ptr) {
		if p != nil {testing.expect(t, mem.free(p) == .None)}
	}

	// A request that a later construction no longer makes is a missed denial.
	calls := 0
	context.user_ptr = &calls
	shrinking :: proc(allocator: mem.Allocator) -> bool {
		calls := (^int)(context.user_ptr)
		calls^ += 1
		for _ in 0 ..< (2 if calls^ == 1 else 1) {
			p, err := mem.alloc(8, 8, allocator)
			if err == nil {mem.free(p, allocator)}
		}
		return true
	}
	_, _, _, wrong = sweep(shrinking)
	testing.expect_value(t, wrong, 1)

	stray :: proc(allocator: mem.Allocator) -> bool {
		p, err := mem.alloc(8, 8, allocator)
		if err != nil {return false}
		mem.free(p, allocator)
		local: int
		mem.free(&local, allocator)
		return true
	}
	clean, _, _, wrong = sweep(stray)
	testing.expect_value(t, clean.bad, 1)
	testing.expect_value(t, wrong, 1)

	// A missed, a doubled, a leaking and a bad freeing attempt are all wrong.
	testing.expect(t, attempt_ok({denied = 1}, 1))
	for bad in ([?]Attempt{{denied = 0}, {denied = 2}, {denied = 1, live = 1}, {denied = 1, bad = 1}}) {
		testing.expect(t, !attempt_ok(bad, 1))
	}
}

// An acquisition script over a clock that only the double moves.
@(private = "file")
Waited :: struct {
	now, took:          time.Duration, // took is added by each acquisition
	answers:            []store.Reason,
	acquired, released: int,
	released_token:     u64,
	pauses:             [8]time.Duration,
	paused:             int,
}

@(private = "file")
waited_ops :: proc(w: ^Waited) -> Lock_Ops {
	return {
		user = w,
		acquire = proc(user: rawptr) -> (u64, store.Status) {
			w := (^Waited)(user)
			w.now += w.took
			reason := w.answers[min(w.acquired, len(w.answers) - 1)]
			w.acquired += 1
			return 7 if reason == .None else 0, store.Status{reason = reason}
		},
		release = proc(user: rawptr, token: u64) {
			w := (^Waited)(user)
			w.released += 1
			w.released_token = token
		},
		elapsed = proc(user: rawptr) -> time.Duration {return (^Waited)(user).now},
		pause = proc(user: rawptr, pause: time.Duration) {
			w := (^Waited)(user)
			if w.paused < len(w.pauses) {w.pauses[w.paused] = pause}
			w.paused += 1
			w.now += pause
		},
	}
}

@(test)
session_lock_wait_stops_at_its_limit :: proc(t: ^testing.T) {
	// Written here and not read from the production constants.
	limit :: 10 * time.Second
	step :: 20 * time.Millisecond

	// Free before the limit: kept, after one pause of the whole step per refusal.
	early := Waited{answers = {.Busy, .Busy, .None}}
	token, held := wait_owner(waited_ops(&early))
	testing.expect(t, held && token == 7)
	testing.expect_value(t, early.acquired, 3)
	testing.expect_value(t, early.released, 0)
	testing.expect_value(t, early.paused, 2)
	testing.expect_value(t, early.pauses[0], step)

	// An owner that arrives just before ten seconds is used.
	before := Waited{now = limit - time.Second, took = time.Second - time.Nanosecond, answers = {.None}}
	_, held = wait_owner(waited_ops(&before))
	testing.expect(t, held)
	testing.expect_value(t, before.released, 0)

	// The limit passes during the sleep: the sleep is only what is left and no
	// further acquisition follows.
	expiring := Waited{now = limit - 5 * time.Millisecond, answers = {.Busy, .None}}
	_, held = wait_owner(waited_ops(&expiring))
	testing.expect(t, !held)
	testing.expect_value(t, expiring.acquired, 1)
	testing.expect_value(t, expiring.paused, 1)
	testing.expect_value(t, expiring.pauses[0], 5 * time.Millisecond)

	// An owner that arrives at the limit, or after it, is released once and not
	// used.
	for took in ([?]time.Duration{time.Second, time.Second + time.Nanosecond}) {
		late := Waited{now = limit - time.Second, took = took, answers = {.None}}
		_, held = wait_owner(waited_ops(&late))
		testing.expect(t, !held)
		testing.expect_value(t, late.released, 1)
		testing.expect_value(t, late.released_token, u64(7))
	}

	// Nothing but a busy owner is waited for.
	refused := Waited{answers = {.Policy}}
	_, held = wait_owner(waited_ops(&refused))
	testing.expect(t, !held)
	testing.expect_value(t, refused.acquired, 1)
	testing.expect_value(t, refused.paused, 0)
	testing.expect_value(t, refused.released, 0)
}

// Closes the lock and then reports that it could not. Counted across threads.
@(private = "file")
failed_closes: int

@(private = "file")
close_failing :: proc(owner: ^store.Owner, token: u64) -> store.Status {
	intrinsics.atomic_add(&failed_closes, 1)
	_ = store.close(owner, token)
	return {reason = .IO}
}

@(private = "file")
Run_Root :: struct {
	path: [1100]u8,
	fd:   i32,
}

@(private = "file")
run_root :: proc(t: ^testing.T, out: ^Run_Root) -> bool {
	resolved: [1024]u8
	base := posix.getenv("TMPDIR")
	if !testing.expect(t, base != nil && posix.realpath(base, raw_data(resolved[:])) != nil) {return false}
	n := copy(out.path[:len(out.path) - 1], string(cstring(raw_data(resolved[:]))))
	copy(out.path[n:len(out.path) - 1], "/release.XXXXXX")
	if !testing.expect(t, posix.mkdtemp(raw_data(out.path[:])) != nil) {return false}
	out.fd = i32(posix.open(cstring(raw_data(out.path[:])), {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	return testing.expect(t, out.fd >= 0)
}

// What the fixture does to the outside, so that both refusals can be driven.
@(private = "file")
Rooting :: struct {
	stat:   proc(fd: i32) -> (Meta, bool),
	create: proc(source: []u8, header: rs.Header, allocator: mem.Allocator) -> ^Session,
	close:  proc(fd: i32),
}

// A session over a fresh run directory, which it owns and closes.
@(private = "file")
rooted_session :: proc(t: ^testing.T, root: ^Run_Root, source := SESSION_SOURCE) -> ^Session {
	if !run_root(t, root) {return nil}
	s := session_over(Rooting{stat_fd, session_create, close_fd}, root.fd, source)
	testing.expect(t, s != nil)
	return s
}

// Takes the descriptor: the session owns it on success and it is closed here,
// once, on a refusal. Nothing is constructed before the directory is known.
@(private = "file")
session_over :: proc(rooting: Rooting, fd: i32, source := SESSION_SOURCE) -> ^Session {
	meta, found := rooting.stat(fd)
	if !found {
		rooting.close(fd)
		return nil
	}
	text := source
	header := rs.Header{identity = {run_id = 7, definition = 1, policy = 1}, limit = 8, deadline_ms = DEADLINE_MS}
	s := rooting.create(transmute([]u8)text, header, context.allocator)
	if s == nil {
		rooting.close(fd)
		return nil
	}
	s.root_fd, s.device, s.inode = fd, meta.id.device, meta.id.inode
	s.close_lock = close_failing
	return s
}

@(private = "file")
Rooted :: struct {
	creates, closes: int,
	closed:          i32,
}

@(test)
session_fixture_refusals_close_once_and_keep_no_session :: proc(t: ^testing.T) {
	// lifetime: seen lives in this frame, which outlives every call below.
	seen: Rooted
	context.user_ptr = &seen
	found :: proc(fd: i32) -> (Meta, bool) {return {id = {3, 4}}, true}
	unknown :: proc(fd: i32) -> (Meta, bool) {return {}, false}
	refuse :: proc(source: []u8, header: rs.Header, allocator: mem.Allocator) -> ^Session {
		(^Rooted)(context.user_ptr).creates += 1
		return nil
	}
	shut :: proc(fd: i32) {
		seen := (^Rooted)(context.user_ptr)
		seen.closes += 1
		seen.closed = fd
	}
	testing.expect(t, session_over({unknown, refuse, shut}, 41) == nil)
	testing.expect_value(t, seen, Rooted{creates = 0, closes = 1, closed = 41})
	seen = {}
	testing.expect(t, session_over({found, refuse, shut}, 42) == nil)
	testing.expect_value(t, seen, Rooted{creates = 1, closes = 1, closed = 42})
}

// The first reading is before the limit and every later one is at it.
@(private = "file")
late_clock :: proc(user: rawptr) -> time.Duration {
	calls := (^int)(context.user_ptr)
	calls^ += 1
	return 0 if calls^ == 1 else 10 * time.Second
}

// Whether the root holds the run of this header, replayed with this plan to a
// success whose sink is the plan's literal.
@(private = "file")
committed_success :: proc(root: i32, header: rs.Header, plan: ^fr.Plan) -> bool {
	_, summary, status := store.committed(root, header.identity.run_id)
	if status.reason != .None {return false}
	head, head_err := new(rs.Workspace)
	if head_err != nil {return false}
	defer free(head)
	scratch, scratch_err := new(rs.Workspace)
	if scratch_err != nil {return false}
	defer free(scratch)
	replayed, _, outcome := store.committed_replay(root, header, plan, summary.revision, summary.digest, nil, nil, head, scratch)
	if outcome.reason != .None {return false}
	end, ended := rs.terminal_view(replayed)
	// The sink is named by the size and SHA-256 of the literal's bytes.
	text := "synthetic"
	sink := rs.Ref{size = 9}
	hash: sha2.Context_256
	sha2.init_256(&hash)
	sha2.update(&hash, transmute([]u8)text)
	sha2.final(&hash, sink.hash[:])
	return ended && end.cause == .Succeeded && end.sink == sink
}

// The check above must be able to fail.
@(test)
committed_success_refuses_unfinished_failed_and_other_runs :: proc(t: ^testing.T) {
	// A journal that holds nothing but its header.
	root: Run_Root
	s := rooted_session(t, &root)
	if s == nil {return}
	defer session_destroy(s)
	// Allocated first: nothing may return between the acquire and its close.
	head, head_err := new(rs.Workspace)
	if !testing.expect(t, head_err == nil) {return}
	defer free(head)
	token, acquired := store.acquire(&s.lock, s.root_fd, s.device, s.inode)
	if !testing.expect(t, acquired.reason == .None) {return}
	plan := fpl.owner_plan(&s.owner)
	created, _ := store.create(&s.lock, token, s.header, {plan = plan, identity = s.header.identity}, head)
	testing.expect(t, created.status.reason == .None)
	testing.expect(t, store.close(&s.lock, token).reason == .None)
	_, summary, status := store.committed(s.root_fd, 7)
	testing.expect(t, status.reason == .None && summary.terminal.cause == .None)
	testing.expect(t, !committed_success(s.root_fd, s.header, plan))

	// A run that ended in failure.
	failed_root: Run_Root
	failing := rooted_session(t, &failed_root, `{"format":"noko-plan-1","id":"report","entryStepId":"s","nodes":[{"id":"n","kind":"fail"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`)
	if failing == nil {return}
	defer session_destroy(failing)
	failing.close_lock = store.close
	wait := Disk_Wait{failing, time.tick_now()}
	testing.expect(t, !execute(failing, disk_lock_ops(&wait)))
	_, summary, status = store.committed(failing.root_fd, 7)
	testing.expect(t, status.reason == .None && summary.terminal.cause == .Failed)
	testing.expect(t, !committed_success(failing.root_fd, failing.header, fpl.owner_plan(&failing.owner)))

	// A success, asked for as another run and as another definition.
	done_root: Run_Root
	done := rooted_session(t, &done_root)
	if done == nil {return}
	defer session_destroy(done)
	done.close_lock = store.close
	wait = Disk_Wait{done, time.tick_now()}
	testing.expect(t, !execute(done, disk_lock_ops(&wait)))
	done_plan := fpl.owner_plan(&done.owner)
	testing.expect(t, committed_success(done.root_fd, done.header, done_plan))
	other_run, other_definition := done.header, done.header
	other_run.identity.run_id = 8
	other_definition.identity.definition = 2
	testing.expect(t, !committed_success(done.root_fd, other_run, done_plan))
	testing.expect(t, !committed_success(done.root_fd, other_definition, done_plan))
}

@(test)
session_release_failure_is_recorded_apart_from_the_commit :: proc(t: ^testing.T) {
	// On time: the run is committed to its end, the lock is closed once and the
	// failure does not count as an unknown commit.
	root: Run_Root
	s := rooted_session(t, &root)
	if s == nil {return}
	intrinsics.atomic_store(&failed_closes, 0)
	wait := Disk_Wait{s, time.tick_now()}
	testing.expect(t, !execute(s, disk_lock_ops(&wait)))
	testing.expect(t, s.release_failed)
	testing.expect_value(t, intrinsics.atomic_load(&failed_closes), 1)
	testing.expect(t, entry_count(cstring(raw_data(root.path[:]))) > 1)
	testing.expect(t, committed_success(s.root_fd, s.header, fpl.owner_plan(&s.owner)))
	session_destroy(s)

	// Late: the owner that arrives at the limit is closed once and nothing but
	// its lock file is created.
	late_root: Run_Root
	s = rooted_session(t, &late_root)
	if s == nil {return}
	intrinsics.atomic_store(&failed_closes, 0)
	calls := 0
	context.user_ptr = &calls
	wait = Disk_Wait{s, time.tick_now()}
	ops := disk_lock_ops(&wait)
	ops.elapsed = late_clock
	testing.expect(t, !execute(s, ops))
	testing.expect(t, s.release_failed)
	testing.expect_value(t, intrinsics.atomic_load(&failed_closes), 1)
	testing.expect_value(t, entry_count(cstring(raw_data(late_root.path[:]))), 1)
	_, _, absent := store.committed(s.root_fd, 7)
	testing.expect(t, absent.reason == .Missing)
	session_destroy(s)
}

// session_run, then the fixture's word that it returned.
@(private = "file")
signalled_run :: proc(s: ^Session, returned: ^sync.Sema) {
	session_run(s)
	sync.sema_post(returned)
}

// Two completed or running sessions with failing releases, held by one writer
// whose warnings go to a recording descriptor. With returned, each thread posts
// its semaphore when session_run is over; without, production starts it.
@(private = "file")
two_sessions :: proc(t: ^testing.T, writer: ^Writer, roots: ^[2]Run_Root, output: ^Recorded, returned: ^[2]sync.Sema) -> bool {
	writer.output = recorded_ops(output)
	for &root, i in roots {
		s := rooted_session(t, &root)
		if s == nil {return false}
		started := false
		if returned == nil {
			started = session_start(s)
		} else {
			// lifetime: s is joined in finish before session_destroy, and the
			// caller keeps returned until that join.
			s.worker = thread.create_and_start_with_poly_data2(s, &returned[i], signalled_run)
			started = s.worker != nil
		}
		if !testing.expect(t, started) {
			session_destroy(s)
			return false
		}
		// lifetime: the writer borrows nothing of the session beyond finish,
		// which joins and destroys it.
		writer.entries[i] = {target = {phase = .Running, session = 7}, session = s}
		writer.used = i + 1
	}
	return true
}

@(private = "file")
settled :: proc(t: ^testing.T, writer: ^Writer) {
	for &entry in writer.entries[:writer.used] {
		// The completed run leaves the target open and not frozen.
		testing.expect(t, entry.target.phase == .Open && entry.session == nil)
	}
}

@(test)
session_release_failure_is_told_after_the_join :: proc(t: ^testing.T) {
	line := "noko serve: warning: a run lock could not be released\n"
	twice := "noko serve: warning: a run lock could not be released\nnoko serve: warning: a run lock could not be released\n"
	for by_reap in ([?]bool{false, true}) {
		// A pipe with room takes one exact line for each failed release. A full
		// one is tried once for each and never waited for.
		for full in ([?]bool{false, true}) {
			// lifetime: output, roots and writer live in this iteration, and
			// every session is joined before it ends.
			output := Recorded{steps = {{-1, .EAGAIN}} if full else {{256, .NONE}}, flags = 1}
			roots: [2]Run_Root
			writer: Writer
			returned: [2]sync.Sema
			// Also joins a partial start.
			defer drain(&writer)
			if !two_sessions(t, &writer, &roots, &output, &returned if by_reap else nil) {return}
			if by_reap {
				for &entry, i in writer.entries[:writer.used] {
					if !testing.expect(t, sync.sema_wait_with_timeout(&returned[i], 60 * time.Second)) {return}
					testing.expect(t, intrinsics.atomic_load(&entry.session.done) != 0)
				}
				reap(&writer)
				reap(&writer)
			} else {
				drain(&writer)
				drain(&writer)
			}
			settled(t, &writer)
			testing.expect_value(t, output.waits, 0)
			testing.expect_value(t, output.writes, 2)
			testing.expect_value(t, output.fd, i32(2))
			testing.expect_value(t, output.flags, c.int(1))
			testing.expect_value(t, string(output.taken[:output.length]), "" if full else twice)
		}
	}

	// One session and a clean release: the line once, then silence.
	for failing in ([?]bool{true, false}) {
		output := Recorded{steps = {{256, .NONE}}}
		root: Run_Root
		s := rooted_session(t, &root)
		if s == nil {return}
		if !failing {s.close_lock = store.close}
		writer := Writer{output = recorded_ops(&output)}
		entry := Entry{target = {phase = .Running, session = 7}, session = s}
		if !testing.expect(t, session_start(s)) {
			session_destroy(s)
			return
		}
		finish(&writer, &entry)
		testing.expect_value(t, string(output.taken[:output.length]), line if failing else "")
		testing.expect(t, entry.target.phase == .Open && entry.session == nil)
	}
}

@(private = "file")
Probed :: struct {
	acquired, closed: store.Reason,
	closes:           int,
	token:            u64,
}

@(test)
run_root_probe_refuses_a_failed_release :: proc(t: ^testing.T) {
	// lifetime: each row's state outlives the probe_runs call that reads it.
	acquire :: proc(out: ^store.Owner, root_fd: i32, device, inode: u64) -> (u64, store.Status) {
		state := (^Probed)(context.user_ptr)
		return 9 if state.acquired == .None else 0, store.Status{reason = state.acquired}
	}
	release :: proc(owner: ^store.Owner, token: u64) -> store.Status {
		state := (^Probed)(context.user_ptr)
		state.closes += 1
		state.token = token
		return {reason = state.closed}
	}
	rows := [?]struct {
		acquired, closed: store.Reason,
		admitted:         bool,
		closes:           int,
	}{
		{.None, .None, true, 1},
		{.None, .IO, false, 1},
		{.Busy, .IO, true, 0},
		{.Missing, .IO, true, 0},
		{.Policy, .None, false, 0},
		{.IO, .None, false, 0},
	}
	for row in rows {
		state := Probed{acquired = row.acquired, closed = row.closed}
		context.user_ptr = &state
		probe: store.Owner
		testing.expect_value(t, probe_runs(&probe, 3, Id{1, 2}, acquire, release), row.admitted)
		testing.expect_value(t, state.closes, row.closes)
		if row.closes == 1 {testing.expect_value(t, state.token, u64(9))}
	}
}
