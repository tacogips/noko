package main

import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"
import journal "../../../../odin/connectors/intentstore"
import soc "../../../../odin/connectors/soceffects"
import "../../../../odin/connectors/x"

_ :: mem
_ :: strings
_ :: posix
_ :: testing
_ :: thread
_ :: time
_ :: soc
_ :: x

when journal.RACE_AUDIT {
	Race_Test_Peer :: struct {
		ready, release, dir: posix.FD,
		deadline: time.Tick,
		leaf: cstring,
		size: i64, // -1 expects ENOENT.
		reply: string,
		observed: ^bool,
	}

	race_test_peer :: proc(peer: Race_Test_Peer) {
		if !race_poll(peer.ready, {.IN}, peer.deadline) {return}
		byte: u8
		if posix.read(peer.ready, &byte, 1) != 1 || byte != 'R' {return}
		if peer.leaf != nil {
			info: posix.stat_t
			result := posix.fstatat(peer.dir, peer.leaf, &info, {.SYMLINK_NOFOLLOW})
			peer.observed^ = (result != .OK && posix.errno() == .ENOENT) if peer.size == -1 else
				(result == .OK && i64(info.st_size) == peer.size)
		} else {
			peer.observed^ = true
		}
		// Release even if the metadata assertion failed, so the driver can
		// return its real production result and the test can report both.
		if len(peer.reply) != 0 && race_poll(peer.release, {.OUT}, peer.deadline) {
			peer.observed^ = journal.write_all(peer.release, transmute([]u8)peer.reply) && peer.observed^
		}
	}

	Race_Test_Pipes :: struct {ready, release: [2]posix.FD}

	race_test_pipes_open :: proc(t: ^testing.T, pipes: ^Race_Test_Pipes) -> bool {
		if !testing.expect(t, posix.pipe(&pipes.ready) == .OK) {return false}
		if !testing.expect(t, posix.pipe(&pipes.release) == .OK) {
			race_test_close_pipe(t, pipes.ready)
			return false
		}
		if !testing.expect(t, race_prepare_pipes(pipes.ready[1], pipes.release[0])) {
			race_test_close_pipe(t, pipes.ready)
			race_test_close_pipe(t, pipes.release)
			return false
		}
		return true
	}

	race_test_close_pipe :: proc(t: ^testing.T, pair: [2]posix.FD) {
		for fd in pair {testing.expect(t, posix.close(fd) == .OK)}
	}

	Race_Test_Hold :: struct {
		checkpoint: Race_Checkpoint,
		suffix: string,
		size: i64,
		reopen: bool,
	}

	race_test_native_hold :: proc(t: ^testing.T, fixture: ^Race_Test_Fixture, a: mem.Allocator, hold: Race_Test_Hold) {
		pipes: Race_Test_Pipes
		if !race_test_pipes_open(t, &pipes) {return}
		defer race_test_close_pipe(t, pipes.ready)
		defer race_test_close_pipe(t, pipes.release)

		stop_before_wire :: proc(_: rawptr, at: soc.Fault, _: u32) -> bool {return at != .Before_Wire}
		fixture.host.effects.fault = stop_before_wire
		output: [1024]u8
		if hold.reopen {
			code, result := x.execute(&fixture.host, fixture.apply, output[:], a)
			if !testing.expect(t, code == 1 && result.category == .Unknown && result.phase == 1) {return}
		}

		raw, joined := strings.concatenate({"social-v1-", fixture.intent, hold.suffix}, a)
		if !testing.expect(t, joined == nil) {return}
		leaf, allocated := strings.clone_to_cstring(raw, a)
		if !testing.expect(t, allocated == nil) {return}
		deadline := fixture.host.effects.deadline
		control := Race_Control{deadline = deadline, hold = hold.checkpoint}
		control.fds[.Ready], control.fds[.Release] = pipes.ready[1], pipes.release[0]
		defer journal.race_set_barrier(nil, nil)
		defer fixture.host.effects.user, fixture.host.effects.fault = nil, nil
		if hold.checkpoint == .After_Phase_Claim {
			fixture.host.effects.user = &control
			fixture.host.effects.fault = proc(user: rawptr, at: soc.Fault, ordinal: u32) -> bool {
				return race_phase_cut(user, at, ordinal) && at != .Before_Wire
			}
		} else {
			journal.race_set_barrier(race_journal_barrier, &control)
		}

		observed: bool
		// lifetime: the fixture directory, leaf arena and observed cell live
		// until the peer joins, and observed is read only after that join.
		peer := thread.create_and_start_with_poly_data(
			Race_Test_Peer{pipes.ready[0], pipes.release[1], fixture.dir, deadline, leaf, hold.size, "G", &observed},
			race_test_peer,
		)
		if !testing.expect(t, peer != nil) {return}
		code, result := x.execute(&fixture.host, fixture.apply, output[:], a)
		thread.destroy(peer)
		testing.expect(t, observed && control.arrived && control.released)
		testing.expect(t, code == 1 && result.category == .Unknown && result.phase == 1 && !result.durable)
	}

	@(test)
	x_race_control_exclusive_and_written_hold_real_consumed_publication :: proc(t: ^testing.T) {
		race_test_fixture(t, proc(t: ^testing.T, fixture: ^Race_Test_Fixture, a: mem.Allocator) {
			race_test_native_hold(t, fixture, a, {.Exclusive_Consumed, "-2", 0, false})
		})
		race_test_fixture(t, proc(t: ^testing.T, fixture: ^Race_Test_Fixture, a: mem.Allocator) {
			race_test_native_hold(t, fixture, a, {.Written_Consumed, "-2", 951, false})
		})
	}

	@(test)
	x_race_control_phase_hold_observes_durable_claim :: proc(t: ^testing.T) {
		race_test_fixture(t, proc(t: ^testing.T, fixture: ^Race_Test_Fixture, a: mem.Allocator) {
			race_test_native_hold(t, fixture, a, {.After_Phase_Claim, "-400000001", 951, false})
		})
	}

	@(test)
	x_race_control_waits_after_real_missing_reads :: proc(t: ^testing.T) {
		race_test_fixture(t, proc(t: ^testing.T, fixture: ^Race_Test_Fixture, a: mem.Allocator) {
			race_test_native_hold(t, fixture, a, {.Consumed_Missing, "-7", -1, false})
		})
		race_test_fixture(t, proc(t: ^testing.T, fixture: ^Race_Test_Fixture, a: mem.Allocator) {
			race_test_native_hold(t, fixture, a, {.Resolution_Missing, "-600000001", -1, true})
		})
	}

	@(test)
	x_race_control_rejects_wrong_and_duplicate_release :: proc(t: ^testing.T) {
		for reply in ([]string{"X", "GG", "G"}) {
			pipes: Race_Test_Pipes
			if !race_test_pipes_open(t, &pipes) {return}
			defer race_test_close_pipe(t, pipes.ready)
			defer race_test_close_pipe(t, pipes.release)
			control := Race_Control{deadline = time.tick_add(time.tick_now(), time.Second)}
			control.fds[.Ready], control.fds[.Release] = pipes.ready[1], pipes.release[0]
			observed: bool
			// lifetime: the worker owns neither pipe, and joins before the
			// pipes or observed cell leave this iteration.
			peer := thread.create_and_start_with_poly_data(
				Race_Test_Peer{ready = pipes.ready[0], release = pipes.release[1],
					deadline = control.deadline, reply = reply, observed = &observed}, race_test_peer,
			)
			if !testing.expect(t, peer != nil) {return}
			released := race_handshake(&control)
			thread.destroy(peer)
			testing.expect(t, observed && control.arrived && released == (reply == "G"))
			testing.expect(t, !race_handshake(&control))
		}
	}

	@(test)
	x_race_control_rejects_bad_descriptors_and_early_release :: proc(t: ^testing.T) {
		for text in ([]string{"", "0", "2", "-3", "+3", "3 ", "0x3", "2147483648"}) {
			_, valid := race_fd_parse(text)
			testing.expect(t, !valid)
		}
		fd, parsed := race_fd_parse("3")
		testing.expect(t, parsed && fd == 3)
		pipes: Race_Test_Pipes
		if !race_test_pipes_open(t, &pipes) {return}
		defer race_test_close_pipe(t, pipes.ready)
		defer race_test_close_pipe(t, pipes.release)
		testing.expect(t, !race_prepare_pipes(pipes.ready[0], pipes.release[1]))
		testing.expect(t, !race_prepare_pipes(pipes.ready[1], pipes.ready[1]))
		if !testing.expect(t, journal.write_all(pipes.release[1], {'G'})) {return}
		control := Race_Control{deadline = time.tick_add(time.tick_now(), time.Second)}
		control.fds[.Ready], control.fds[.Release] = pipes.ready[1], pipes.release[0]
		testing.expect(t, !race_handshake(&control))
		control.arrived = false
		control.deadline = time.tick_now()
		testing.expect(t, !race_handshake(&control))
	}

	@(test)
	x_race_control_requires_read_only_matching_directory :: proc(t: ^testing.T) {
		race_test_fixture(t, proc(t: ^testing.T, fixture: ^Race_Test_Fixture, _: mem.Allocator) {
			pin := posix.openat(fixture.dir, ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
			if !testing.expect(t, pin >= 0) {return}
			defer testing.expect(t, posix.close(pin) == .OK)
			other := posix.openat(fixture.dir, "credentials", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
			if !testing.expect(t, other >= 0) {return}
			defer testing.expect(t, posix.close(other) == .OK)
			testing.expect(t, race_pin_matches(pin, fixture.dir))
			testing.expect(t, !race_pin_matches(fixture.dir, fixture.dir))
			testing.expect(t, !race_pin_matches(pin, other))
			testing.expect(t, !race_pin_matches(posix.STDIN_FILENO, fixture.dir))
		})
	}
}
