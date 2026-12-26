#+test
#+build darwin
package main

// The warning line of the Matrix lanes over private pipes. A thread stands for
// the lane, and a bounded rescue ends it if it ever blocks. tests/matrix/note.py
// runs this test once for each value of NOTE_MODE, each in its own process: only
// that way can a closed reader meet a SIGPIPE that is neither ignored nor blocked.

import "base:intrinsics"
import "core:c"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

// "" the live readers and the controls, "closed" a reader that has gone away,
// "unprotected" the control that must die by SIGPIPE.
@(private = "file")
NOTE_MODE :: "NOKO_TEST_MATRIX_NOTE"

@(private = "file")
NOTE_RESCUE :: 5 * time.Second
// How long the control waits for a lane that cannot end while the lock is held.
@(private = "file")
NOTE_HELD_WAIT :: 200 * time.Millisecond
// The bound of every fill and drain loop.
@(private = "file")
NOTE_TRIES :: 100_000

@(private = "file")
NOTE_ARMED :: "matrix-note: unprotected write armed\n"
@(private = "file")
NOTE_CLOSED :: "matrix-note: closed reader refused\n"

@(private = "file")
Note_Call :: enum u8 {
	Protect,
	Nonblock,
	Write,
	Restore_Flags,
	Restore_Quiet,
}

// The real calls with a record of each change, and the refusals a control asks for.
@(private = "file")
Note_Fake :: struct {
	refuse_protect:  bool,
	refuse_nonblock: bool,
	refuse_flags:    bool, // every restoration of the flags fails
	refuse_quiet:    bool, // every restoration of the protection fails
	unprotected:     bool, // the protection reports success and does nothing
	interrupts:      int, // restorations of the flags still answered EINTR
	calls:           [16]Note_Call,
	count:           int,
	writes:          int,
	write_error:     posix.Errno,
}

@(private = "file")
note_record :: proc(f: ^Note_Fake, call: Note_Call) {
	if f.count < len(f.calls) {f.calls[f.count] = call}
	f.count += 1
}

@(private = "file")
note_bit :: proc() -> c.int {
	return transmute(c.int)posix.O_Flags{.NONBLOCK}
}

@(private = "file")
note_fake_ctl :: proc(ctx: rawptr, fd: posix.FD, cmd: posix.FCNTL_Cmd, arg: c.int) -> (c.int, posix.Errno) {
	f := (^Note_Fake)(ctx)
	switch {
	case cmd == NOTE_SET_NOSIGPIPE && arg == 1:
		note_record(f, .Protect)
		if f.refuse_protect {return -1, .EINVAL}
		if f.unprotected {return 0, .NONE}
	case cmd == NOTE_SET_NOSIGPIPE:
		note_record(f, .Restore_Quiet)
		if f.refuse_quiet {return -1, .EIO}
	case cmd == .SETFL && arg & note_bit() != 0:
		note_record(f, .Nonblock)
		if f.refuse_nonblock {return -1, .EINVAL}
	case cmd == .SETFL:
		note_record(f, .Restore_Flags)
		if f.interrupts > 0 {
			f.interrupts -= 1
			return -1, .EINTR
		}
		if f.refuse_flags {return -1, .EIO}
	}
	value := posix.fcntl(fd, cmd, arg)
	return value, value == -1 ? posix.errno() : .NONE
}

@(private = "file")
note_fake_write :: proc(ctx: rawptr, fd: posix.FD, data: []u8) -> (int, posix.Errno) {
	f := (^Note_Fake)(ctx)
	note_record(f, .Write)
	f.writes += 1
	if f.unprotected {
		// Printed by the call itself: everything before the write has happened.
		armed := NOTE_ARMED
		posix.write(posix.STDOUT_FILENO, raw_data(armed), len(armed))
	}
	wrote := int(posix.write(fd, raw_data(data), uint(len(data))))
	f.write_error = wrote < 0 ? posix.errno() : .NONE
	return wrote, f.write_error
}

// lifetime: f outlives every call that gets the result.
@(private = "file")
note_ops :: proc(f: ^Note_Fake) -> Note_Ops {
	return {ctx = f, ctl = note_fake_ctl, write = note_fake_write}
}

@(private = "file")
note_nonblock :: proc(fd: posix.FD, on: bool) -> bool {
	flags := posix.fcntl(fd, .GETFL)
	if flags < 0 {return false}
	return posix.fcntl(fd, .SETFL, on ? flags | note_bit() : flags &~ note_bit()) == 0
}

// The flags were read and say what blocking says.
@(private = "file")
note_is :: proc(fd: posix.FD, blocking: bool) -> bool {
	flags := posix.fcntl(fd, .GETFL)
	return flags >= 0 && (flags & note_bit() == 0) == blocking
}

// Both settings that a line may change.
@(private = "file")
note_settings :: proc(fd: posix.FD) -> [2]c.int {
	return {posix.fcntl(fd, .GETFL), posix.fcntl(fd, NOTE_GET_NOSIGPIPE)}
}

// One byte through the pipe. macOS adds a flag to a descriptor at its first
// write, so settings are compared only after one.
@(private = "file")
note_prime :: proc(ends: [2]posix.FD) -> bool {
	byte := [1]u8{'.'}
	if posix.write(ends[1], raw_data(byte[:]), 1) != 1 {return false}
	return posix.read(ends[0], raw_data(byte[:]), 1) == 1
}

// Takes what is in the pipe now and counts the bytes that are 'y'. ok means that
// it ended at an empty pipe, not at an error or at the bound.
@(private = "file")
note_drain :: proc(fd: posix.FD) -> (total, marks: int, ok: bool) {
	if !note_nonblock(fd, true) {return}
	buffer: [4096]u8
	for _ in 0 ..< NOTE_TRIES {
		got := int(posix.read(fd, raw_data(buffer[:]), len(buffer)))
		if got > 0 {
			total += got
			for byte in buffer[:got] {
				if byte == 'y' {marks += 1}
			}
			continue
		}
		ok = got == 0 || posix.errno() == .EAGAIN
		return
	}
	return
}

@(private = "file")
Note_Write :: proc(fd: posix.FD, data: []u8) -> (int, posix.Errno)

@(private = "file")
note_write :: proc(fd: posix.FD, data: []u8) -> (int, posix.Errno) {
	wrote := int(posix.write(fd, raw_data(data), uint(len(data))))
	return wrote, wrote < 0 ? posix.errno() : .NONE
}

// Fills the pipe to its last byte: true only when a one-byte write would block
// and the flags of fd are back as they were.
@(private = "file")
note_fill :: proc(fd: posix.FD, write: Note_Write) -> bool {
	flags := posix.fcntl(fd, .GETFL)
	if flags < 0 || posix.fcntl(fd, .SETFL, flags | note_bit()) != 0 {return false}
	filled := false
	if note_is(fd, false) {
		block: [4096]u8
		sizes := [2]int{len(block), 1}
		tries, count, interrupted := 0, 0, 0
		for size in sizes {
			filled = false
			for tries < NOTE_TRIES {
				tries += 1
				wrote, err := write(fd, block[:size])
				if wrote > 0 {
					count += wrote
					continue
				}
				if wrote < 0 && err == .EINTR && interrupted < 16 {
					interrupted += 1
					continue
				}
				filled = wrote < 0 && err == .EAGAIN
				break
			}
			if !filled {break}
		}
		filled = filled && count > 0
	}
	return posix.fcntl(fd, .SETFL, flags) == 0 && filled
}

@(private = "file")
Note_Row :: struct {
	full, blocking, quiet: bool,
	room:                  int, // bytes read again from a full pipe
	text:                  string,
	taken:                 bool,
}

// Brings the pipe into the start state of row. reads counts the setup reads.
@(private = "file")
note_prepare :: proc(ends: [2]posix.FD, row: Note_Row, write: Note_Write, reads: ^int) -> bool {
	if !note_prime(ends) {return false}
	if row.full && !note_fill(ends[1], write) {return false}
	if row.room > 0 {
		// Nonblocking, so that a pipe that is not full cannot hold the setup.
		if !note_nonblock(ends[0], true) || !note_is(ends[0], false) {return false}
		buffer: [1024]u8
		if row.room > len(buffer) {return false}
		reads^ += 1
		if int(posix.read(ends[0], raw_data(buffer[:]), uint(row.room))) != row.room {return false}
	}
	if row.quiet && posix.fcntl(ends[1], NOTE_SET_NOSIGPIPE, c.int(1)) == -1 {return false}
	if posix.fcntl(ends[1], NOTE_GET_NOSIGPIPE) != c.int(row.quiet ? 1 : 0) {return false}
	return note_nonblock(ends[1], !row.blocking) && note_is(ends[1], row.blocking)
}

@(private = "file")
Note_Result :: struct {
	taken:         bool, // read after the join
	entered, done: u32, // atomic
}

@(private = "file")
Note_Job :: struct {
	fd:     posix.FD,
	waits:  bool, // a control: it waits for the lock instead of writing
	text:   string, // lifetime: the launcher's caller; joined before it returns
	ops:    Note_Ops, // lifetime: ops.ctx as text
	result: ^Note_Result, // lifetime: as text
}

@(private = "file")
note_work :: proc(job: Note_Job) {
	intrinsics.atomic_store(&job.result.entered, 1)
	if job.waits {
		sync.mutex_lock(&spec_matrix_note_lock)
		sync.mutex_unlock(&spec_matrix_note_lock)
	} else {
		job.result.taken = spec_matrix_note_to(job.fd, job.text, job.ops)
	}
	intrinsics.atomic_store(&job.result.done, 1)
}

// Waits up to limit for the job. A rescue_end that is not negative is drained
// while waiting.
@(private = "file")
note_ended :: proc(result: ^Note_Result, limit: time.Duration, rescue_end: posix.FD = -1) -> bool {
	since := time.tick_now()
	for intrinsics.atomic_load(&result.done) == 0 {
		if time.tick_since(since) >= limit {return false}
		if rescue_end >= 0 {note_drain(rescue_end)}
		time.sleep(time.Millisecond)
	}
	return true
}

// Runs job as a lane and joins it. With held the caller has locked
// spec_matrix_note_lock, and this proc unlocks it exactly once, before the join.
// prompt is false when the job did not end by itself within limit; ran is false
// without a thread. refused stands for a thread that could not be made.
@(private = "file")
note_launch :: proc(job: Note_Job, read_end: posix.FD, held: bool, limit: time.Duration, refused := false) -> (prompt, ran: bool) {
	holding := held
	worker: ^thread.Thread
	if !refused {
		// lifetime: what job points to is the caller's; the thread is joined below.
		worker = thread.create_and_start_with_poly_data(job, note_work)
	}
	if worker == nil {
		if holding {sync.mutex_unlock(&spec_matrix_note_lock)}
		return false, false
	}
	prompt = note_ended(job.result, limit)
	if !prompt {
		// The rescue: give the lock back, or else make room in the pipe.
		rescue := read_end
		if holding {
			sync.mutex_unlock(&spec_matrix_note_lock)
			holding = false
			rescue = -1
		}
		if !note_ended(job.result, NOTE_RESCUE, rescue) {
			// The thread borrows the caller's frame: it cannot be left behind.
			fmt.eprintln("matrix-note: the lane did not end after its rescue")
			posix._exit(70)
		}
	}
	if holding {sync.mutex_unlock(&spec_matrix_note_lock)}
	thread.destroy(worker)
	return prompt, true
}

@(private = "file")
note_lock_is_free :: proc(t: ^testing.T) {
	if testing.expect(t, sync.mutex_try_lock(&spec_matrix_note_lock), "the lock stayed held") {
		sync.mutex_unlock(&spec_matrix_note_lock)
	}
}

// A live reader: ready, saturated, partial and oversized streams.
@(private = "file")
note_live_readers :: proc(t: ^testing.T) {
	long := strings.repeat("y", 200_000, context.temp_allocator)
	rows := []Note_Row {
		{false, true, false, 0, "yyyy", true}, // a reader that keeps up
		{false, false, false, 0, "yyyy", true}, // the same, already nonblocking
		{false, true, true, 0, "yyyy", true}, // the protection was already on
		{true, true, false, 0, "yyyy", false}, // a full pipe whose reader is alive
		{true, false, false, 0, "yyyy", false}, // the same, already nonblocking
		{true, true, true, 0, "yyyy", false}, // full, the protection already on
		{true, true, false, 1024, long, false}, // room for a part only
		{false, true, false, 0, long, false}, // a line larger than any pipe
	}
	for row, index in rows {
		ends: [2]posix.FD
		if !testing.expect(t, posix.pipe(&ends) == .OK) {return}
		defer posix.close(ends[0])
		defer posix.close(ends[1])
		reads := 0
		if !testing.expectf(t, note_prepare(ends, row, note_write, &reads), "row %d: setup", index) {return}
		copied := posix.dup(ends[1])
		if !testing.expect(t, copied >= 0) {return}
		defer posix.close(copied)
		before := note_settings(ends[1])
		result: Note_Result
		prompt, ran := note_launch({fd = ends[1], text = row.text, result = &result}, ends[0], false, NOTE_RESCUE)
		testing.expectf(t, ran && prompt, "row %d waited for its reader", index)
		testing.expectf(t, result.taken == row.taken, "row %d: taken %v", index, result.taken)
		testing.expectf(t, note_settings(ends[1]) == before, "row %d: the settings changed", index)
		testing.expectf(t, note_settings(copied) == before, "row %d: the shared settings changed", index)
		total, marks, drained := note_drain(ends[0])
		testing.expect(t, drained)
		if row.taken {
			testing.expect_value(t, total, len(row.text) + 1)
			testing.expect_value(t, marks, len(row.text))
		} else if !row.full {
			testing.expect(t, total > 0 && total == marks && marks < len(row.text))
		} else if row.room == 0 {
			testing.expect_value(t, marks, 0)
		} else {
			testing.expect(t, marks > 0 && marks <= row.room)
		}
	}
}

// A setup that fails is refused, and a lane that only a rescue can end is
// reported, joined and leaves the lock free.
@(private = "file")
note_setup_and_lock_controls :: proc(t: ^testing.T) {
	broken: [2]posix.FD
	if !testing.expect(t, posix.pipe(&broken) == .OK) {return}
	defer posix.close(broken[0])
	defer posix.close(broken[1])
	failing: Note_Write = proc(fd: posix.FD, data: []u8) -> (int, posix.Errno) {return -1, .EIO}
	reads := 0
	testing.expect(t, !note_prepare(broken, {full = true, blocking = true, room = 1024}, failing, &reads))
	testing.expect_value(t, reads, 0)
	testing.expect(t, note_is(broken[1], true))

	ends: [2]posix.FD
	if !testing.expect(t, posix.pipe(&ends) == .OK) {return}
	defer posix.close(ends[0])
	defer posix.close(ends[1])

	// Another lane holds the stream: the line is dropped unaided.
	dropped: Note_Result
	sync.mutex_lock(&spec_matrix_note_lock)
	prompt, ran := note_launch({fd = ends[1], text = "yyyy", result = &dropped}, ends[0], true, NOTE_RESCUE)
	testing.expect(t, ran && prompt && !dropped.taken)
	note_lock_is_free(t)

	// A lane that waits for the lock is not prompt, although the rescue ends it.
	stuck: Note_Result
	sync.mutex_lock(&spec_matrix_note_lock)
	prompt, ran = note_launch({fd = ends[1], waits = true, result = &stuck}, ends[0], true, NOTE_HELD_WAIT)
	testing.expect(t, ran && !prompt)
	testing.expect_value(t, stuck.entered, u32(1))
	testing.expect_value(t, stuck.done, u32(1))
	note_lock_is_free(t)

	// No thread: the lock is given back too.
	none: Note_Result
	sync.mutex_lock(&spec_matrix_note_lock)
	_, ran = note_launch({fd = ends[1], text = "yyyy", result = &none}, ends[0], true, NOTE_RESCUE, true)
	testing.expect(t, !ran)
	note_lock_is_free(t)

	total, _, drained := note_drain(ends[0])
	testing.expect(t, drained)
	testing.expect_value(t, total, 0)
}

// Each refused or interrupted flag call: what was changed is still put back.
@(private = "file")
note_refused_calls :: proc(t: ^testing.T) {
	Row :: struct {
		fake:     Note_Fake,
		taken:    bool,
		calls:    []Note_Call,
		restored: [2]bool, // the flags, the protection
	}
	rows := []Row {
		{{refuse_protect = true}, false, {.Protect}, {true, true}},
		{{refuse_nonblock = true}, false, {.Protect, .Nonblock, .Restore_Quiet}, {true, true}},
		{{interrupts = 2}, true, {.Protect, .Nonblock, .Write, .Restore_Flags, .Restore_Flags, .Restore_Flags, .Restore_Quiet}, {true, true}},
		{{interrupts = 100}, false, {.Protect, .Nonblock, .Write, .Restore_Flags, .Restore_Flags, .Restore_Flags, .Restore_Flags, .Restore_Quiet}, {false, true}},
		{{refuse_flags = true}, false, {.Protect, .Nonblock, .Write, .Restore_Flags, .Restore_Quiet}, {false, true}},
		{{refuse_quiet = true}, false, {.Protect, .Nonblock, .Write, .Restore_Flags, .Restore_Quiet}, {true, false}},
	}
	for row, index in rows {
		ends: [2]posix.FD
		if !testing.expect(t, posix.pipe(&ends) == .OK) {return}
		defer posix.close(ends[0])
		defer posix.close(ends[1])
		if !testing.expect(t, note_prime(ends)) {return}
		before := note_settings(ends[1])
		fake := row.fake
		testing.expectf(t, spec_matrix_note_to(ends[1], "yyyy", note_ops(&fake)) == row.taken, "row %d: result", index)
		made := fake.calls[:min(fake.count, len(fake.calls))]
		testing.expectf(t, fake.count == len(row.calls) && slice.equal(made, row.calls), "row %d: calls %v", index, made)
		after := note_settings(ends[1])
		testing.expectf(t, (after[0] == before[0]) == row.restored[0], "row %d: flags", index)
		testing.expectf(t, (after[1] == before[1]) == row.restored[1], "row %d: protection", index)
		// Without the write there is nothing in the pipe, with it the whole line.
		total, _, drained := note_drain(ends[0])
		testing.expect(t, drained)
		testing.expect_value(t, total, fake.writes > 0 ? 5 : 0)
		note_lock_is_free(t)
	}
}

// A reader that has gone away, with SIGPIPE at its default and unblocked. With
// unprotected the descriptor is left as it was, and the write must end this
// process.
@(private = "file")
note_closed_reader :: proc(t: ^testing.T, unprotected: bool) {
	pipe_signal, mask: posix.sigset_t
	posix.sigemptyset(&pipe_signal)
	if !testing.expect(t, posix.sigaddset(&pipe_signal, .SIGPIPE) == .OK) {return}
	// Before the thread: it inherits the mask.
	if !testing.expect(t, posix.pthread_sigmask(.UNBLOCK, &pipe_signal, &mask) == .NONE) {return}
	defer posix.pthread_sigmask(.SETMASK, &mask, nil)
	previous := posix.signal(.SIGPIPE, auto_cast posix.SIG_DFL)
	defer posix.signal(.SIGPIPE, previous)

	ends: [2]posix.FD
	if !testing.expect(t, posix.pipe(&ends) == .OK) {return}
	defer posix.close(ends[1])
	primed := note_prime(ends)
	copied := posix.dup(ends[1])
	defer if copied >= 0 {posix.close(copied)}
	// The only read end: after this close the pipe has no reader.
	closed := posix.close(ends[0]) == .OK
	if !testing.expect(t, primed && copied >= 0 && closed) {return}
	before := note_settings(ends[1])
	if !testing.expect(t, before[0] >= 0 && before[1] == 0 && note_is(ends[1], true)) {return}

	fake := Note_Fake{unprotected = unprotected}
	result: Note_Result
	prompt, ran := note_launch({fd = ends[1], text = "yyyy", ops = note_ops(&fake), result = &result}, -1, false, NOTE_RESCUE)
	// The control does not get here: the write ended the process.
	ok := testing.expect(t, !unprotected, "the unprotected write raised no SIGPIPE")
	ok &= testing.expect(t, ran && prompt && !result.taken)
	ok &= testing.expect_value(t, fake.writes, 1)
	ok &= testing.expect_value(t, fake.write_error, posix.Errno.EPIPE)
	ok &= testing.expect(t, note_settings(ends[1]) == before && note_settings(copied) == before)
	if ok {
		line := NOTE_CLOSED
		posix.write(posix.STDOUT_FILENO, raw_data(line), len(line))
	}
}

@(test)
a_lane_note_never_waits_for_its_reader :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	mode, _ := os.lookup_env_alloc(NOTE_MODE, context.temp_allocator)
	switch mode {
	case "":
		note_live_readers(t)
		note_setup_and_lock_controls(t)
		note_refused_calls(t)
	case "closed":
		note_closed_reader(t, false)
	case "unprotected":
		note_closed_reader(t, true)
	case:
		testing.expectf(t, false, "unknown %s: %q", NOTE_MODE, mode)
	}
}
