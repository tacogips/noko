#+test
#+build darwin
package webcli

import "core:mem"
import "core:testing"
import "core:time"
import rs "../runstate"
import store "../runstore"

@(private = "file")
Failing :: struct {
	backing: mem.Allocator,
	left:    int,
}

@(private = "file")
failing :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> ([]u8, mem.Allocator_Error) {
	f := (^Failing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if f.left == 0 {return nil, .Out_Of_Memory}
		f.left -= 1
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, location)
}

// Fail each allocation in turn. A refused session keeps nothing, and the first
// success releases everything through session_destroy.
@(test)
session_allocation_failures_release_everything :: proc(t: ^testing.T) {
	source := `{"format":"noko-plan-1","id":"report","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"synthetic"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
	header := rs.Header{identity = {run_id = 1, definition = 1, policy = 1}, limit = 8, deadline_ms = DEADLINE_MS}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	refused := 0
	created := false
	for budget in 0 ..< 4096 {
		state := Failing{mem.tracking_allocator(&track), budget}
		session := session_create(transmute([]u8)source, header, mem.Allocator{failing, &state})
		if session != nil {
			created = true
			session_destroy(session)
			testing.expect_value(t, len(track.allocation_map), 0)
			break
		}
		refused += 1
		testing.expect_value(t, len(track.allocation_map), 0)
	}
	// No diverging exit, so the deferred destroy also runs when this fails.
	testing.expect(t, created, "session creation never succeeded")
	testing.expect(t, refused > 0)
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
	// Free before the limit: kept, after one pause of the whole step per refusal.
	early := Waited{answers = {.Busy, .Busy, .None}}
	token, held := wait_owner(waited_ops(&early))
	testing.expect(t, held && token == 7)
	testing.expect_value(t, early.acquired, 3)
	testing.expect_value(t, early.released, 0)
	testing.expect_value(t, early.paused, 2)
	testing.expect_value(t, early.pauses[0], LOCK_PAUSE)

	// The limit passes during the sleep: the sleep is only what is left and no
	// further acquisition follows.
	expiring := Waited{now = LOCK_WAIT - 5 * time.Millisecond, answers = {.Busy, .None}}
	_, held = wait_owner(waited_ops(&expiring))
	testing.expect(t, !held)
	testing.expect_value(t, expiring.acquired, 1)
	testing.expect_value(t, expiring.paused, 1)
	testing.expect_value(t, expiring.pauses[0], 5 * time.Millisecond)

	// An owner that arrives at the limit is released once and not used.
	late := Waited{now = LOCK_WAIT - time.Second, took = time.Second, answers = {.None}}
	_, held = wait_owner(waited_ops(&late))
	testing.expect(t, !held)
	testing.expect_value(t, late.released, 1)
	testing.expect_value(t, late.released_token, u64(7))

	// Nothing but a busy owner is waited for.
	refused := Waited{answers = {.Policy}}
	_, held = wait_owner(waited_ops(&refused))
	testing.expect(t, !held)
	testing.expect_value(t, refused.acquired, 1)
	testing.expect_value(t, refused.paused, 0)
	testing.expect_value(t, refused.released, 0)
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
