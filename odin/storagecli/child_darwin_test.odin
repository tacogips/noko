#+build darwin
#+test
package storagecli

// Worker setup with recording doubles: each system call fails once, and no
// descriptor and no child is left behind.

import "core:sys/posix"
import "core:testing"

@(private = "file")
Step :: enum {
	Pipe,
	Lift,
	Spawn,
	Nonblock,
}

// Descriptors are indices into open; nothing real is opened.
@(private = "file")
Recorder :: struct {
	failing: Step,
	nth:     int, // which call of failing fails, 0 for none
	calls:   [Step]int,
	open:    [64]bool,
	next:    int,
	bad:     int, // closes of a descriptor that was not open
	spawned: int,
	reaped:  int,
	slots:   [5]posix.FD,
}

@(private = "file")
refuses :: proc(r: ^Recorder, step: Step) -> bool {
	r.calls[step] += 1
	return r.failing == step && r.calls[step] == r.nth
}

@(private = "file")
make_fd :: proc(r: ^Recorder) -> posix.FD {
	fd := r.next
	r.next += 1
	r.open[fd] = true
	return posix.FD(fd)
}

@(private = "file")
recording :: proc(r: ^Recorder) -> Spawn_System {
	// lifetime: the Recorder of the test outlives every call, all synchronous.
	return {
		ctx = r,
		pipe = proc(ctx: rawptr, ends: ^[2]posix.FD) -> bool {
			r := (^Recorder)(ctx)
			if refuses(r, .Pipe) {
				return false
			}
			ends^ = {make_fd(r), make_fd(r)}
			return true
		},
		lift = proc(ctx: rawptr, _: posix.FD) -> posix.FD {
			r := (^Recorder)(ctx)
			if refuses(r, .Lift) {
				return -1
			}
			return make_fd(r)
		},
		spawn = proc(ctx: rawptr, _: cstring, slots: [5]posix.FD) -> (posix.pid_t, bool) {
			r := (^Recorder)(ctx)
			if refuses(r, .Spawn) {
				return 0, false
			}
			r.spawned += 1
			r.slots = slots
			return 4242, true
		},
		nonblock = proc(ctx: rawptr, _: posix.FD) -> bool {
			return !refuses((^Recorder)(ctx), .Nonblock)
		},
		close = proc(ctx: rawptr, fd: posix.FD) {
			r := (^Recorder)(ctx)
			if fd < 0 || int(fd) >= len(r.open) || !r.open[fd] {
				r.bad += 1
				return
			}
			r.open[fd] = false
		},
		reap = proc(ctx: rawptr, ch: ^Child) {
			(^Recorder)(ctx).reaped += 1
			ch.live = false
		},
	}
}

@(private = "file")
open_count :: proc(r: ^Recorder) -> (n: int) {
	for open in r.open {
		if open {
			n += 1
		}
	}
	return
}

a_failed_spawn_leaves_nothing :: proc(t: ^testing.T) {
	// Four pipes, five lifted sources, one spawn and four host ends.
	calls := [Step]int{.Pipe = 4, .Lift = 5, .Spawn = 1, .Nonblock = 4}
	for step in Step {
		for nth in 1 ..= calls[step] {
			r := Recorder{failing = step, nth = nth}
			ch, ok := spawn_worker_with(recording(&r), "/synthetic/worker", 0)
			testing.expectf(t, !ok, "%v %d: succeeded", step, nth)
			testing.expect_value(t, open_count(&r), 0)
			testing.expect_value(t, r.bad, 0)
			testing.expect_value(t, r.reaped, r.spawned)
			testing.expect_value(t, r.spawned, step == .Nonblock ? 1 : 0)
			testing.expect(t, !ch.live && ch.in_fd == -1 && ch.out_fd == -1 && ch.err_fd == -1 && ch.chan_fd == -1)
		}
	}
	r := Recorder{}
	ch, ok := spawn_worker_with(recording(&r), "/synthetic/worker", 0)
	if !testing.expect(t, ok) {
		return
	}
	// Only the four host ends stay open. The pipes are 0 to 7 in order and the
	// lifted child ends 8 to 12 in slot order.
	testing.expect_value(t, open_count(&r), 4)
	testing.expect_value(t, [4]posix.FD{ch.in_fd, ch.out_fd, ch.err_fd, ch.chan_fd}, [4]posix.FD{1, 2, 4, 7})
	testing.expect_value(t, r.slots, [5]posix.FD{8, 9, 10, 11, 12})
	testing.expect(t, r.reaped == 0 && r.bad == 0 && ch.live && ch.pid == 4242)
}
