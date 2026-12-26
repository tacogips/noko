#+test
#+build darwin
package main

import "base:runtime"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:os"
import "base:intrinsics"
import "core:thread"
import delegateagent "../../delegate/agent"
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

// The real claim against a private store: a bad lock, a held lock, a start that
// fails and is recorded, and each refused copy of a start. Nothing is launched.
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

	// Every claim below is safe before it is made: a file where the empty work
	// folder belongs stops a start, so no claim can leave a worker behind.
	work, unjoined := strings.concatenate({path, "/work-d1"}, context.temp_allocator)
	if !testing.expect(t, unjoined == nil) || !testing.expect(t, block_work(work)) {
		return
	}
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

	// The retry claims it, and the file where its work folder belongs stops the start.
	testing.expect_value(t, claim_into(&s, h, &slot, "d1"), Serve_Claim.Settled)
	r, _ = dstore.get(&s, "d1")
	testing.expect_value(t, r.state, delegate.State.Failed_Error)
	testing.expect_value(t, r.reason, "launch_paths_refused")
	testing.expect(t, !discard_launch(&slot) && !slot.lock.held)
	testing.expect(t, work_is_blocked(work))

	// It is no longer queued, so a second claim changes nothing.
	testing.expect_value(t, claim_into(&s, h, &slot, "d1"), Serve_Claim.Contended)

	refused_starts_are_settled(t, &s, h)
}

@(private = "file")
BLOCKER :: "blocker"

@(private = "file")
block_work :: proc(work: string) -> bool {
	return os.write_entire_file(work, BLOCKER) == nil
}

@(private = "file")
work_is_blocked :: proc(work: string) -> bool {
	data, failed := os.read_entire_file(work, context.temp_allocator)
	return failed == nil && string(data) == BLOCKER
}

// Nothing here may launch. A worker that was started anyway is stopped and joined
// while the slot is alive, then everything it holds is released. True when one was.
@(private = "file")
discard_launch :: proc(slot: ^Slot) -> bool {
	if slot.worker == nil && !slot.used {return false}
	if slot.worker != nil {
		intrinsics.atomic_store(&slot.turn.stop, true)
		thread.join(slot.worker)
		thread.destroy(slot.worker)
		slot.worker = nil
	}
	// The worker ran with the default context, so its result is from that heap.
	delegateagent.release(&slot.turn.result, runtime.default_allocator())
	free_turn(&slot.turn)
	dstore.lock_release(&slot.lock)
	slot.used = false
	return true
}

// The copies prepare_turn makes: the work folder name, six texts and the scratch name.
@(private = "file")
TURN_COPIES :: 8

// Counts the allocations of prepare_turn and refuses the one at `refuse`.
@(private = "file")
Copy_Refusal :: struct {
	seen, refuse: int,
	seal:         cstring, // when set, the folder loses its write bit at the refusal
	fired, sealed: bool,
}

@(private = "file")
Refusing :: struct {
	backing: runtime.Allocator,
	state:   ^Copy_Refusal,
}

@(private = "file")
refusing :: proc(
	data: rawptr,
	mode: runtime.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> ([]byte, runtime.Allocator_Error) {
	self := (^Refusing)(data)
	if (mode == .Alloc || mode == .Alloc_Non_Zeroed) && loc.procedure == "prepare_turn" {
		at := self.state.seen
		self.state.seen += 1
		if at == self.state.refuse {
			self.state.fired = true
			if self.state.seal != nil {
				self.state.sealed = posix.chmod(self.state.seal, transmute(posix.mode_t)u16(0o500)) == .OK
			}
			return nil, .Out_Of_Memory
		}
	}
	return self.backing.procedure(self.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private = "file")
claim_refusing :: proc(s: ^dstore.Store, h: Home, slot: ^Slot, id: string, state: ^Copy_Refusal) -> Serve_Claim {
	heap := Refusing{context.allocator, state}
	temporary := Refusing{context.temp_allocator, state}
	context.allocator = {refusing, &heap}
	context.temp_allocator = {refusing, &temporary}
	return claim_into(s, h, slot, id)
}

// Refuses each copy of a start in turn, then lets every copy through. Every row has
// a file where its work folder belongs, so even a missed refusal launches nothing:
// it fails the site and reason assertions instead.
@(private = "file")
refused_starts_are_settled :: proc(t: ^testing.T, s: ^dstore.Store, h: Home) {
	ids := [TURN_COPIES + 2]string{"c0", "c1", "c2", "c3", "c4", "c5", "c6", "c7", "healthy", "unwritable"}
	for id, i in ids {
		work, unjoined := strings.concatenate({h.path, "/work-", id}, context.temp_allocator)
		if !testing.expect(t, unjoined == nil) || !testing.expect(t, block_work(work)) {return}
		_, inserted := dstore.insert(
			s,
			{id = id, working_dir = work, model = "fixture-model"},
			{"task", "/no/such/agent", "/no/such/home"},
			.Queued,
		)
		if !testing.expect_value(t, inserted, dstore.Status.Ok) {return}
		healthy := id == "healthy"
		unwritable := id == "unwritable"
		state := Copy_Refusal{refuse = -1 if healthy else (0 if unwritable else i)}
		if unwritable {
			sealed, uncloned := strings.clone_to_cstring(h.path, context.temp_allocator)
			if !testing.expect(t, uncloned == nil) {return}
			state.seal = sealed
		}

		slot: Slot
		claimed := claim_refusing(s, h, &slot, id, &state)
		if unwritable {
			testing.expect(t, state.sealed)
			if !testing.expect(t, posix.chmod(state.seal, transmute(posix.mode_t)u16(0o700)) == .OK) {
				discard_launch(&slot)
				return
			}
		}
		// Before anything reads or reuses the slot.
		if !testing.expectf(t, !discard_launch(&slot), "%s: a worker was started", id) {return}

		testing.expectf(t, claimed == (.Unrecorded if unwritable else .Settled), "%s: %v", id, claimed)
		testing.expectf(t, state.fired == !healthy, "%s: the refusal fired %v", id, state.fired)
		testing.expectf(t, state.seen == (TURN_COPIES if healthy else state.refuse + 1), "%s: %d copies", id, state.seen)
		testing.expectf(t, !slot.used && slot.worker == nil && !slot.lock.held, "%s: the slot is not free", id)
		testing.expectf(t, slot.turn.id == "" && slot.turn.scratch == "", "%s: the turn keeps copies", id)
		testing.expectf(t, work_is_blocked(work), "%s: the work path changed", id)

		r, _ := dstore.get(s, id)
		if unwritable {
			testing.expect_value(t, r.state, delegate.State.Starting)
		} else {
			testing.expect_value(t, r.state, delegate.State.Failed_Error)
			testing.expect_value(t, r.reason, "launch_paths_refused" if healthy else "out_of_memory")
		}
		buffer: [64]u8
		name, _ := dstore.run_lock_name(&buffer, id)
		again: dstore.Lock
		testing.expect_value(t, dstore.lock_acquire(&again, h.fd, name, false), dstore.Lock_State.Free)
		dstore.lock_release(&again)
	}
}
