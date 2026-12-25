#+test
#+build darwin
package main

import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:os"
import delegate "../../delegate"
import dstore "../../delegate/store"

// A scripted host: no store, no lock, no thread and no sleep.
@(private = "file")
Script :: struct {
	queue_status:  dstore.Status, // .Ok serves the claims below
	claims:        []Serve_Claim, // in order; the last one repeats
	waiting:       int, // drones still queued
	turn_ticks:    int, // ticks until an owned drone finishes
	cancel_after:  int, // pauses before the signal; 0 never
	unrecorded:    bool, // the finished turn cannot be written
	polls, claimed, joins, pauses: int,
	left:          [delegate.MAX_ACTIVE]int,
	stuck:         bool,
}

@(private = "file")
script_ops :: proc(script: ^Script) -> Serve_Ops {
	return {
		data = script,
		cancelled = proc(data: rawptr) -> bool {
			s := (^Script)(data)
			return s.stuck || (s.cancel_after > 0 && s.pauses >= s.cancel_after)
		},
		observe = proc(data: rawptr) {},
		queued = proc(data: rawptr) -> (string, dstore.Status) {
			s := (^Script)(data)
			s.polls += 1
			if s.queue_status != .Ok {
				return "", s.queue_status
			}
			return "drone", s.waiting > 0 ? .Ok : .Not_Found
		},
		claim = proc(data: rawptr, slot: int, id: string) -> Serve_Claim {
			s := (^Script)(data)
			result := s.claims[min(s.claimed, len(s.claims) - 1)]
			s.claimed += 1
			#partial switch result {
			case .Started:
				s.waiting -= 1
				s.left[slot] = s.turn_ticks
			case .Settled, .Unrecorded:
				s.waiting -= 1
			}
			return result
		},
		tick = proc(data: rawptr, slot: int, stop: bool) -> (bool, bool) {
			s := (^Script)(data)
			s.left[slot] -= 1
			if s.left[slot] > 0 {
				return false, true
			}
			s.joins += 1
			return true, !s.unrecorded
		},
		pause = proc(data: rawptr) {
			s := (^Script)(data)
			s.pauses += 1
			// A loop that never ends is stopped here and reported.
			s.stuck = s.pauses > 1000
		},
	}
}

@(test)
delegate_serve_bounds_one_shot_retries :: proc(t: ^testing.T) {
	broken := Script{queue_status = .Io, claims = {.Failed}}
	end := serve_loop(script_ops(&broken), true)
	testing.expect_value(t, end, Serve_End{gave_up = true, cause = .Queue_Unreadable})
	testing.expect_value(t, broken.polls, SERVE_RETRIES)
	testing.expect(t, broken.claimed == 0 && broken.joins == 0 && !broken.stuck)

	lock := Script{claims = {.Failed}, waiting = 1}
	end = serve_loop(script_ops(&lock), true)
	testing.expect_value(t, end, Serve_End{gave_up = true, cause = .Unclaimable})
	testing.expect(t, lock.polls == SERVE_RETRIES && lock.claimed == SERVE_RETRIES && !lock.stuck)

	// Held once, then free: one retry starts it and it is joined once.
	held := Script{claims = {.Contended, .Started}, waiting = 1, turn_ticks = 2}
	end = serve_loop(script_ops(&held), true)
	testing.expect_value(t, end, Serve_End{cause = .Held_Elsewhere})
	testing.expect(t, held.claimed == 2 && held.joins == 1 && !held.stuck)

	// A failed start that is recorded is progress: one claim, then an empty queue.
	settled := Script{claims = {.Settled}, waiting = 1}
	end = serve_loop(script_ops(&settled), true)
	testing.expect_value(t, end, Serve_End{})
	testing.expect(t, settled.claimed == 1 && settled.polls == 2 && settled.joins == 0 && !settled.stuck)

	unrecorded := Script{claims = {.Unrecorded}, waiting = 1}
	end = serve_loop(script_ops(&unrecorded), true)
	testing.expect_value(t, end, Serve_End{unrecorded = true})
	testing.expect_value(t, unrecorded.claimed, 1)

	turn := Script{claims = {.Started}, waiting = 1, turn_ticks = 1, unrecorded = true}
	end = serve_loop(script_ops(&turn), true)
	testing.expect_value(t, end, Serve_End{unrecorded = true})
	testing.expect_value(t, turn.joins, 1)

	// Exhaustion stops claiming and still drains the owned drone, which runs longer.
	drain := Script{claims = {.Started, .Failed}, waiting = 2, turn_ticks = SERVE_RETRIES + 20}
	end = serve_loop(script_ops(&drain), true)
	testing.expect_value(t, end, Serve_End{gave_up = true, cause = .Unclaimable})
	testing.expect(t, drain.claimed == 1 + SERVE_RETRIES && drain.joins == 1 && !drain.stuck)
}

@(test)
delegate_serve_keeps_a_continuous_host_running :: proc(t: ^testing.T) {
	broken := Script{queue_status = .Io, claims = {.Failed}, cancel_after = 3 * SERVE_RETRIES}
	end := serve_loop(script_ops(&broken), false)
	testing.expect_value(t, end, Serve_End{cause = .Queue_Unreadable})
	testing.expect(t, broken.polls == 3 * SERVE_RETRIES && !broken.stuck)

	// A signal ends it only after the owned drone is joined.
	owned := Script{claims = {.Started}, waiting = 1, turn_ticks = 5, cancel_after = 2}
	end = serve_loop(script_ops(&owned), false)
	testing.expect_value(t, end, Serve_End{})
	testing.expect(t, owned.claimed == 1 && owned.joins == 1 && !owned.stuck)
}

// The real claim against a private store: a bad lock, a held lock and a start
// that fails and is recorded. Nothing is launched.
@(test)
delegate_serve_claim_tells_the_refusals_apart :: proc(t: ^testing.T) {
	base, have_base := os.lookup_env("TMPDIR", context.temp_allocator)
	if !have_base || base == "" {
		base = "/tmp"
	}
	made, made_error := os.make_directory_temp(base, "noko-serve-*", context.temp_allocator)
	if !testing.expect(t, made_error == nil) {
		return
	}
	defer os.remove_all(made)
	resolved: [1024]u8 // PATH_MAX on Darwin
	if !testing.expect(t, posix.realpath(strings.clone_to_cstring(made, context.temp_allocator), raw_data(resolved[:])) != nil) {
		return
	}
	path := string(cstring(raw_data(resolved[:])))
	fd := posix.open(cstring(raw_data(resolved[:])), {.DIRECTORY, .CLOEXEC})
	if !testing.expect(t, fd >= 0) {
		return
	}
	defer posix.close(fd)
	h := Home{i32(fd), path}
	s, opened := dstore.open(h.fd, h.path, .Create)
	if !testing.expect_value(t, opened, dstore.Status.Ok) {
		return
	}
	defer dstore.close(&s)

	work := strings.concatenate({path, "/work-d1"}, context.temp_allocator)
	_, inserted := dstore.insert(&s, {id = "d1", working_dir = work, model = "fixture-model"}, {"task", "/no/such/agent", ""}, .Queued)
	if !testing.expect_value(t, inserted, dstore.Status.Ok) {
		return
	}
	slot: Slot
	buffer: [64]u8
	name, _ := dstore.run_lock_name(&buffer, "d1")
	lock_path := strings.concatenate({path, "/", name}, context.temp_allocator)

	// A folder where the lock file belongs.
	testing.expect(t, os.make_directory(lock_path) == nil)
	testing.expect_value(t, claim_into(&s, h, &slot, "d1"), Serve_Claim.Failed)
	testing.expect(t, os.remove(lock_path) == nil)

	other: dstore.Lock
	testing.expect_value(t, dstore.lock_acquire(&other, h.fd, name, false), dstore.Lock_State.Free)
	testing.expect_value(t, claim_into(&s, h, &slot, "d1"), Serve_Claim.Contended)
	r, _ := dstore.get(&s, "d1")
	testing.expect_value(t, r.state, delegate.State.Queued)
	dstore.lock_release(&other)

	// The retry claims it. A file where the empty work folder belongs stops the start.
	testing.expect(t, os.write_entire_file(work, "") == nil)
	testing.expect_value(t, claim_into(&s, h, &slot, "d1"), Serve_Claim.Settled)
	r, _ = dstore.get(&s, "d1")
	testing.expect_value(t, r.state, delegate.State.Failed_Error)
	testing.expect_value(t, r.reason, "launch_paths_refused")
	testing.expect(t, !slot.used && slot.worker == nil && !slot.lock.held)

	// It is no longer queued, so a second claim changes nothing.
	testing.expect_value(t, claim_into(&s, h, &slot, "d1"), Serve_Claim.Contended)
}
