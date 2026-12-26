#+build darwin
#+test
package flowrun

// The flag handling around the write loop: with injected flags and an injected
// write, then two real writers overlapping on one pipe.

import "core:c"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

// The flag lock is package wide. These tests take this one first, so that one
// test's holding of it is never what another observes.
@(private = "file")
g_serial: sync.Mutex

@(private = "file") APPEND :: c.int(0x0008) // an unrelated status flag that must survive

// XNU marks a descriptor that carried bytes in the flags GETFL answers, and
// SETFL cannot clear the mark. Every other bit is compared.
@(private = "file")
FD_WAS_WRITTEN :: c.int(0x10000)

@(private = "file")
Fake :: struct {
	flags:       c.int,
	gets:        int,
	sets:        int,
	writes:      int,
	fail_get:    bool,
	fail_set:    int, // 1-based number of the set that fails, 0 = none
	write_errno: int, // 0 accepts every byte
	unlocked:    int, // calls that found the flag lock free
}

// The lock is not recursive, so a free lock can be taken here and a held one
// cannot, also by its holder.
@(private = "file")
check_locked :: proc(f: ^Fake) {
	if sync.mutex_try_lock(&g_write_flags_lock) {
		f.unlocked += 1
		sync.mutex_unlock(&g_write_flags_lock)
	}
}

@(private = "file")
fake_get :: proc(ctx: rawptr, fd: c.int) -> (c.int, bool) {
	f := (^Fake)(ctx)
	check_locked(f)
	f.gets += 1
	return f.flags, !f.fail_get
}

@(private = "file")
fake_set :: proc(ctx: rawptr, fd: c.int, flags: c.int) -> bool {
	f := (^Fake)(ctx)
	check_locked(f)
	f.sets += 1
	if f.sets == f.fail_set {
		return false
	}
	f.flags = flags
	return true
}

@(private = "file")
fake_write :: proc(ctx: rawptr, src: []u8) -> (int, int) {
	f := (^Fake)(ctx)
	check_locked(f)
	f.writes += 1
	if f.flags & O_NONBLOCK == 0 {
		return -1, 5 // EIO: a blocking write is the defect
	}
	if f.write_errno != 0 {
		return -1, f.write_errno
	}
	return len(src), 0
}

@(private = "file")
fake_now :: proc(ctx: rawptr) -> (u64, bool) {
	return 1, true
}

@(private = "file")
run :: proc(f: ^Fake, text: string) -> bool {
	data := transmute([]u8)text
	return write_nonblocking({ctx = f, get = fake_get, set = fake_set}, f, 1, fake_write, nil, fake_now, 100, data)
}

@(test)
write_sets_nonblocking_and_restores_the_flags_under_the_lock :: proc(t: ^testing.T) {
	sync.guard(&g_serial)
	blocking := Fake{flags = APPEND}
	testing.expect(t, run(&blocking, "abc"))
	testing.expect_value(t, blocking.flags, APPEND)
	testing.expect_value(t, blocking.sets, 2)
	testing.expect_value(t, blocking.unlocked, 0)

	already := Fake{flags = APPEND | O_NONBLOCK}
	testing.expect(t, run(&already, "abc"))
	testing.expect_value(t, already.sets, 0)
	testing.expect_value(t, already.flags, APPEND | O_NONBLOCK)

	broken := Fake{flags = APPEND, write_errno = 32} // EPIPE
	testing.expect(t, !run(&broken, "abc"))
	testing.expect_value(t, broken.flags, APPEND)
	testing.expect_value(t, broken.sets, 2)

	empty := Fake{flags = APPEND, fail_get = true}
	testing.expect(t, run(&empty, ""))
	testing.expect_value(t, empty.gets, 0)

	// Every path released the lock.
	free := sync.mutex_try_lock(&g_write_flags_lock)
	testing.expect(t, free)
	if free {
		sync.mutex_unlock(&g_write_flags_lock)
	}
}

@(test)
write_fails_when_the_flags_cannot_be_read_set_or_restored :: proc(t: ^testing.T) {
	sync.guard(&g_serial)
	unread := Fake{flags = APPEND, fail_get = true}
	testing.expect(t, !run(&unread, "abc"))
	testing.expect_value(t, unread.sets, 0)
	testing.expect_value(t, unread.writes, 0)

	unset := Fake{flags = APPEND, fail_set = 1}
	testing.expect(t, !run(&unset, "abc"))
	testing.expect_value(t, unset.writes, 0)
	testing.expect_value(t, unset.sets, 1)

	unrestored := Fake{flags = APPEND, fail_set = 2}
	testing.expect(t, !run(&unrestored, "abc"))
	testing.expect_value(t, unrestored.writes, 1)
	testing.expect_value(t, unrestored.sets, 2)
}

// The longest any step of the overlap is waited for.
@(private = "file") STEP_LIMIT :: 5 * time.Second

// What the two writers and the test share. Every field is atomic, also when a
// broken lock lets both writers run at once.
@(private = "file")
Overlap :: struct {
	events:    i32, // numbers what happened, in order
	held:      i32, // the first writer is in its transfer
	contended: i32, // the second writer's probe: 1 found the lock held, 2 free
	release:   i32, // the first writer may go on
}

// One writer's record, written by its own thread and read after the join. The
// *_at fields hold event numbers, zero while the step has not happened.
@(private = "file")
Writer :: struct {
	shared:    ^Overlap, // lifetime: the test's local, outlives the joined writer
	fd:        c.int,
	data:      string,
	holds:     bool, // the first writer, which waits inside its transfer
	ok:        bool,
	timed_out: bool,
	original:  c.int, // the flags its snapshot read
	at_write:  c.int, // the flags at its transfer, -1 when unreadable
	probe_at, snapshot_at, setup_at, transfer_at, restored_at: i32,
}

@(private = "file")
mark :: proc(o: ^Overlap) -> i32 {
	return sync.atomic_add(&o.events, 1) + 1
}

@(private = "file")
await :: proc(flag: ^i32) -> bool {
	start := time.tick_now()
	for sync.atomic_load(flag) == 0 {
		if time.tick_since(start) >= STEP_LIMIT {
			return false
		}
		time.sleep(time.Millisecond)
	}
	return true
}

// Only the second writer probes: the first arrives at a free lock.
@(private = "file")
overlap_entering :: proc(ctx: rawptr) {
	w := (^Writer)(ctx)
	if w.holds {
		return
	}
	found := i32(1)
	if sync.mutex_try_lock(&g_write_flags_lock) {
		sync.mutex_unlock(&g_write_flags_lock)
		found = 2
	}
	w.probe_at = mark(w.shared)
	sync.atomic_store(&w.shared.contended, found)
}

@(private = "file")
overlap_get :: proc(ctx: rawptr, fd: c.int) -> (c.int, bool) {
	w := (^Writer)(ctx)
	held, got := fd_get_flags(nil, fd)
	w.original = held
	w.snapshot_at = mark(w.shared)
	return held, got
}

@(private = "file")
overlap_set :: proc(ctx: rawptr, fd: c.int, flags: c.int) -> bool {
	w := (^Writer)(ctx)
	if !fd_set_flags(nil, fd, flags) {
		return false
	}
	if flags & O_NONBLOCK != 0 {
		w.setup_at = mark(w.shared)
	} else {
		w.restored_at = mark(w.shared)
	}
	return true
}

@(private = "file")
overlap_transfer :: proc(ctx: rawptr, src: []u8) -> (int, int) {
	w := (^Writer)(ctx)
	if w.holds {
		sync.atomic_store(&w.shared.held, 1)
		if !await(&w.shared.release) {
			w.timed_out = true
		}
	}
	flags, got := fd_get_flags(nil, w.fd)
	w.at_write = got ? flags : -1
	w.transfer_at = mark(w.shared)
	return fd_write(&w.fd, src)
}

@(private = "file")
overlap_write :: proc(w: ^Writer) {
	flags := Write_Flags{ctx = w, get = overlap_get, set = overlap_set, entering = overlap_entering}
	w.ok = write_nonblocking(flags, w, w.fd, overlap_transfer, nil, write_now, 1000, transmute([]u8)w.data)
}

// A pipe writer and its duplicate share one open file description. The second
// write arrives while the first holds the temporary O_NONBLOCK: it must wait,
// read the original blocking flags and set its own.
@(test)
overlapping_writers_on_one_description_take_turns :: proc(t: ^testing.T) {
	sync.guard(&g_serial)
	fds: [2]posix.FD
	if !testing.expect_value(t, posix.pipe(&fds), posix.result.OK) {
		return
	}
	defer posix.close(fds[0])
	defer posix.close(fds[1])
	alias := posix.dup(fds[1])
	if !testing.expect(t, alias >= 0) {
		return
	}
	defer posix.close(alias)
	original, got := fd_get_flags(nil, c.int(fds[1]))
	if !testing.expect(t, got && original & O_NONBLOCK == 0) {
		return
	}

	shared: Overlap
	first := Writer{shared = &shared, fd = c.int(fds[1]), data = "AAAA", holds = true}
	second := Writer{shared = &shared, fd = c.int(alias), data = "BBBB"}
	// lifetime: shared and both records are locals above; each thread is destroyed, which joins, before return.
	a := thread.create_and_start_with_poly_data(&first, overlap_write)
	if !testing.expect(t, a != nil) {
		return
	}
	b: ^thread.Thread
	if await(&shared.held) {
		// lifetime: as for a; shared and second outlive the join below.
		b = thread.create_and_start_with_poly_data(&second, overlap_write)
	}
	arrived := b != nil && await(&shared.contended)
	sync.atomic_store(&shared.release, 1)
	if b != nil {
		thread.destroy(b)
	}
	thread.destroy(a)

	if !testing.expect(t, arrived, "the second writer never arrived while the first was held") {
		return
	}
	testing.expect_value(t, shared.contended, 1)
	testing.expect(t, first.ok && second.ok)
	testing.expect(t, !first.timed_out)
	testing.expect_value(t, second.original &~ FD_WAS_WRITTEN, original &~ FD_WAS_WRITTEN)
	testing.expect(t, first.at_write >= 0 && first.at_write & O_NONBLOCK != 0)
	testing.expect(t, second.at_write >= 0 && second.at_write & O_NONBLOCK != 0)
	order := [?]i32{
		first.setup_at, second.probe_at, first.transfer_at, first.restored_at,
		second.snapshot_at, second.setup_at, second.transfer_at, second.restored_at,
	}
	previous: i32
	for at, step in order {
		testing.expectf(t, at > previous, "step %d happened out of order: %v", step, order)
		previous = at
	}
	for fd in ([2]posix.FD{fds[1], alias}) {
		after, read := fd_get_flags(nil, c.int(fd))
		testing.expect(t, read)
		testing.expect_value(t, after &~ FD_WAS_WRITTEN, original &~ FD_WAS_WRITTEN)
	}
	// Both writes are in the pipe's buffer; a nonblocking read cannot wait.
	if !testing.expect(t, fd_set_flags(nil, c.int(fds[0]), O_NONBLOCK)) {
		return
	}
	out: [16]u8
	n := posix.read(fds[0], raw_data(out[:]), len(out))
	if testing.expect_value(t, n, 8) {
		testing.expect_value(t, string(out[:8]), "AAAABBBB")
	}
}
