#+test
#+build darwin
package webcli

import "core:c"
import "core:sys/posix"
import "core:testing"
import "core:time"

// XNU marks a descriptor that carried bytes in the flags GETFL answers, and
// SETFL cannot clear the mark. Every other bit is compared.
@(private = "file")
FD_WAS_WRITTEN :: c.int(0x10000)

// One write result. A positive n takes that many bytes of what was offered.
@(private)
Step :: struct {
	n:   int,
	err: posix.Errno,
}

// A recording descriptor over a clock that only the double moves.
@(private)
Recorded :: struct {
	steps:                  []Step, // the last one repeats
	now, per_write:         time.Duration,
	flags:                  c.int,
	fail_get, fail_wait:    bool,
	fail_set:               int, // the set call, from one, that fails
	restore_interrupts:     int, // set calls after the first that are interrupted
	writes, sets, waits:    int,
	fd:                     i32, // of the last write
	offered:                time.Duration, // to the last wait, before the clip
	taken:                  [256]u8,
	length:                 int,
}

@(private)
recorded_ops :: proc(r: ^Recorded) -> Output_Ops {
	return {
		user = r,
		get_flags = proc(user: rawptr, fd: i32) -> (c.int, bool) {
			r := (^Recorded)(user)
			return r.flags, !r.fail_get
		},
		set_flags = proc(user: rawptr, fd: i32, flags: c.int) -> posix.Errno {
			r := (^Recorded)(user)
			r.sets += 1
			if r.sets == r.fail_set {return .EIO}
			if r.sets > 1 && r.restore_interrupts > 0 {
				r.restore_interrupts -= 1
				return .EINTR
			}
			r.flags = flags
			return .NONE
		},
		write = proc(user: rawptr, fd: i32, data: []u8) -> (int, posix.Errno) {
			r := (^Recorded)(user)
			step := r.steps[min(r.writes, len(r.steps) - 1)]
			r.writes += 1
			r.fd = fd
			r.now += r.per_write
			if step.n <= 0 {return step.n, step.err}
			n := min(step.n, len(data))
			r.length += copy(r.taken[r.length:], data[:n])
			return n, .NONE
		},
		ready = proc(user: rawptr, fd: i32, left: time.Duration) -> bool {
			r := (^Recorded)(user)
			r.waits += 1
			r.offered = left
			r.now += min(left, time.Second)
			return !r.fail_wait
		},
		elapsed = proc(user: rawptr) -> time.Duration {return (^Recorded)(user).now},
	}
}

@(test)
output_stalls_and_setup_failures_are_bounded :: proc(t: ^testing.T) {
	text := "synthetic line\n"
	nonblock := transmute(c.int)posix.O_Flags{.NONBLOCK}
	data := transmute([]u8)text

	// A pipe that never has room: the waits use the budget up, one second each.
	stalled := Recorded{steps = {{-1, .EAGAIN}}, flags = 1}
	testing.expect(t, !write_bounded(recorded_ops(&stalled), 1, data))
	testing.expect_value(t, stalled.writes, 5)
	testing.expect_value(t, stalled.waits, 5)
	testing.expect_value(t, stalled.length, 0)
	testing.expect_value(t, stalled.flags, c.int(1))

	// Endless interrupts end with the budget too.
	interrupted := Recorded{steps = {{-1, .EINTR}}, per_write = time.Second, flags = 1}
	testing.expect(t, !write_bounded(recorded_ops(&interrupted), 1, data))
	testing.expect_value(t, interrupted.writes, 5)

	// The budget is read again after a refused write: one that used it all up is
	// followed by no wait, and a slow one leaves the wait only the rest.
	spent := Recorded{steps = {{-1, .EAGAIN}}, per_write = 5 * time.Second, flags = 1}
	testing.expect(t, !write_bounded(recorded_ops(&spent), 1, data))
	testing.expect_value(t, spent.writes, 1)
	testing.expect_value(t, spent.waits, 0)
	testing.expect_value(t, spent.flags, c.int(1))
	slow := Recorded{steps = {{-1, .EAGAIN}}, per_write = 4 * time.Second, flags = 1}
	testing.expect(t, !write_bounded(recorded_ops(&slow), 1, data))
	testing.expect_value(t, slow.writes, 1)
	testing.expect_value(t, slow.waits, 1)
	testing.expect_value(t, slow.offered, time.Second)
	testing.expect_value(t, slow.flags, c.int(1))

	// Bytes that were taken after the budget are not a success.
	overdue := Recorded{steps = {{64, .NONE}}, per_write = 6 * time.Second, flags = 1}
	testing.expect(t, !write_bounded(recorded_ops(&overdue), 1, data))
	testing.expect_value(t, overdue.length, len(text))
	testing.expect_value(t, overdue.flags, c.int(1))

	// Less than a millisecond cannot be waited for and is not spun on.
	sliver := Recorded{steps = {{-1, .EAGAIN}}, per_write = 5 * time.Second - 500 * time.Microsecond, flags = 1}
	testing.expect(t, !write_bounded(recorded_ops(&sliver), 1, data))
	testing.expect_value(t, sliver.writes, 1)
	testing.expect_value(t, sliver.waits, 0)

	// Short writes, an interrupt and a stall on the way keep the exact bytes.
	progress := Recorded{steps = {{3, .NONE}, {-1, .EINTR}, {-1, .EAGAIN}, {4, .NONE}, {64, .NONE}}, flags = 1}
	testing.expect(t, write_bounded(recorded_ops(&progress), 1, data))
	testing.expect_value(t, string(progress.taken[:progress.length]), text)
	testing.expect_value(t, progress.sets, 2)
	testing.expect_value(t, progress.flags, c.int(1))

	// Nothing is written when the flags cannot be read or set.
	for setup in ([?]Recorded{{steps = {{64, .NONE}}, fail_get = true}, {steps = {{64, .NONE}}, fail_set = 1}}) {
		refused := setup
		testing.expect(t, !write_bounded(recorded_ops(&refused), 1, data))
		testing.expect_value(t, refused.writes, 0)
	}

	// A failed restoration or wait and a broken pipe are failures.
	restore := Recorded{steps = {{64, .NONE}}, fail_set = 2}
	testing.expect(t, !write_bounded(recorded_ops(&restore), 1, data))
	testing.expect_value(t, restore.length, len(text))
	// Both writers put the flags back through interrupts, without writing again.
	// Three interrupts and a success are four attempts, and no more are made.
	for now in ([?]bool{false, true}) {
		for interrupts in ([?]int{1, 3}) {
			again := Recorded{steps = {{64, .NONE}}, flags = 1, restore_interrupts = interrupts}
			ok := write_now(recorded_ops(&again), 1, data) if now else write_bounded(recorded_ops(&again), 1, data)
			testing.expect(t, ok)
			testing.expect_value(t, again.flags, c.int(1))
			testing.expect_value(t, again.sets, 2 + interrupts)
			testing.expect_value(t, again.writes, 1)
			testing.expect_value(t, again.waits, 0)
			testing.expect_value(t, string(again.taken[:again.length]), text)
		}
		stuck := Recorded{steps = {{64, .NONE}}, flags = 1, restore_interrupts = 1000}
		ok := write_now(recorded_ops(&stuck), 1, data) if now else write_bounded(recorded_ops(&stuck), 1, data)
		testing.expect(t, !ok)
		// The change and then four attempts to undo it.
		testing.expect_value(t, stuck.sets, 5)
		testing.expect_value(t, stuck.writes, 1)
		testing.expect_value(t, stuck.length, len(text))
		hard := Recorded{steps = {{64, .NONE}}, flags = 1, fail_set = 2}
		ok = write_now(recorded_ops(&hard), 1, data) if now else write_bounded(recorded_ops(&hard), 1, data)
		testing.expect(t, !ok)
		testing.expect_value(t, hard.sets, 2)
	}
	waiting := Recorded{steps = {{-1, .EAGAIN}}, fail_wait = true}
	testing.expect(t, !write_bounded(recorded_ops(&waiting), 1, data))
	testing.expect_value(t, waiting.writes, 1)
	broken := Recorded{steps = {{-1, .EPIPE}}}
	testing.expect(t, !write_bounded(recorded_ops(&broken), 1, data))
	testing.expect_value(t, broken.writes, 1)

	// A descriptor that already does not block is left alone.
	already := Recorded{steps = {{64, .NONE}}, flags = nonblock}
	testing.expect(t, write_bounded(recorded_ops(&already), 1, data))
	testing.expect_value(t, already.sets, 0)
}

// Closes the writing end, then reads once. The read ends even when nothing was
// written: with no writer left it returns zero instead of waiting.
@(private = "file")
drain_pipe :: proc(t: ^testing.T, ends: ^[2]posix.FD, out: []u8) -> int {
	closed := posix.close(ends[1])
	ends[1] = -1
	if !testing.expect(t, closed == .OK) {return -1}
	return int(posix.read(ends[0], raw_data(out), uint(len(out))))
}

@(test)
output_reaches_a_real_pipe_and_restores_its_flags :: proc(t: ^testing.T) {
	ends: [2]posix.FD
	if !testing.expect(t, posix.pipe(&ends) == .OK) {return}
	defer posix.close(ends[0])
	defer if ends[1] >= 0 {posix.close(ends[1])}
	before := posix.fcntl(ends[1], .GETFL)
	text := "synthetic line\n"
	testing.expect(t, write_all(i32(ends[1]), text))
	testing.expect_value(t, posix.fcntl(ends[1], .GETFL) &~ FD_WAS_WRITTEN, before &~ FD_WAS_WRITTEN)
	read: [64]u8
	got := drain_pipe(t, &ends, read[:])
	if testing.expect_value(t, got, len(text)) {testing.expect_value(t, string(read[:got]), text)}
	testing.expect(t, !write_all(-1, text))

	// A refused write leaves the pipe empty and the read reports its end.
	empty: [2]posix.FD
	if !testing.expect(t, posix.pipe(&empty) == .OK) {return}
	defer posix.close(empty[0])
	defer if empty[1] >= 0 {posix.close(empty[1])}
	refused := Recorded{steps = {{-1, .EPIPE}}}
	testing.expect(t, !write_bounded(recorded_ops(&refused), i32(empty[1]), transmute([]u8)text))
	testing.expect_value(t, drain_pipe(t, &empty, read[:]), 0)
}
