#+build darwin
#+test
package connector_host

// The bounded process sink. The pipe of each case belongs to a Fixture that cannot
// block: both ends are nonblocking and read back before any I/O, and filling and
// draining stop at a call budget, a byte budget and a deadline.

import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

@(private = "file")
FIXTURE_CALLS :: 1 << 16
@(private = "file")
FILL_BYTES :: 1 << 20
@(private = "file")
FIXTURE_TIME :: 40 * time.Second
// XNU marks a descriptor that carried bytes in the flags GETFL answers, and SETFL
// cannot clear the mark. Every other bit is compared.
@(private = "file")
FD_WAS_WRITTEN :: c.int(0x10000)

// The native calls of a fixture, so each one can fail without a real pipe.
@(private = "file")
Pipe_Native :: struct {
	ctx:       rawptr, // lifetime: the case's, which outlives its fixture
	pipe:      proc(ctx: rawptr) -> (ends: [2]c.int, ok: bool),
	get_flags: proc(ctx: rawptr, fd: c.int) -> c.int,
	set_flags: proc(ctx: rawptr, fd, flags: c.int) -> bool,
	write:     proc(ctx: rawptr, fd: c.int, data: []u8) -> (int, posix.Errno),
	read:      proc(ctx: rawptr, fd: c.int, buf: []u8) -> (int, posix.Errno),
	close:     proc(ctx: rawptr, fd: c.int) -> bool,
}

@(private = "file")
Fixture :: struct {
	native: Pipe_Native,
	ends:   [2]c.int, // reader, writer; owned, -1 is none and 0 is a real descriptor
	start:  time.Tick,
	got:    []u8, // lifetime: the case's buffer, everything read from the pipe
	len:    int,
	reads:  int,
	filler: int,
}

@(private = "file")
Fixture_Step :: enum u8 {
	None,
	Pipe,
	Get_Flags,
	Set_Flags,
	Readback,
	Missing_Bit,
	Fill,
	Restore,
}

@(private = "file")
real_pipe :: proc() -> Pipe_Native {
	return {
		pipe = proc(_: rawptr) -> ([2]c.int, bool) {
			p: [2]posix.FD
			if posix.pipe(&p) != .OK {return {-1, -1}, false}
			return {c.int(p[0]), c.int(p[1])}, true
		},
		get_flags = proc(_: rawptr, fd: c.int) -> c.int {
			return c.int(posix.fcntl(posix.FD(fd), .GETFL))
		},
		set_flags = proc(_: rawptr, fd, flags: c.int) -> bool {
			return posix.fcntl(posix.FD(fd), .SETFL, flags) >= 0
		},
		write = proc(_: rawptr, fd: c.int, data: []u8) -> (int, posix.Errno) {
			n := posix.write(posix.FD(fd), raw_data(data), uint(len(data)))
			return int(n), n < 0 ? posix.errno() : .NONE
		},
		read = proc(_: rawptr, fd: c.int, buf: []u8) -> (int, posix.Errno) {
			n := posix.read(posix.FD(fd), raw_data(buf), uint(len(buf)))
			return int(n), n < 0 ? posix.errno() : .NONE
		},
		close = proc(_: rawptr, fd: c.int) -> bool {return posix.close(posix.FD(fd)) == .OK},
	}
}

// Full means the smallest write would block. A large one that would says nothing.
@(private = "file")
fixture_fill :: proc(f: ^Fixture) -> bool {
	filler: [4096]u8
	size := len(filler)
	for _ in 0 ..< FIXTURE_CALLS {
		if time.tick_since(f.start) >= FIXTURE_TIME {return false}
		n, err := f.native.write(f.native.ctx, f.ends[1], filler[:size])
		if n > 0 {
			f.filler += n
			if f.filler > FILL_BYTES {return false}
			continue
		}
		if n == 0 {return false}
		#partial switch err {
		case .EINTR:
		case .EAGAIN:
			if size == 1 {return true}
			size /= 2
		case:
			return false
		}
	}
	return false
}

// Reads until the pipe is empty with its writer open. An end of file, another error,
// a full capture or a spent budget is a failure, never an empty or complete read.
@(private = "file")
fixture_drain :: proc(f: ^Fixture) -> bool {
	for f.reads < FIXTURE_CALLS && f.len < len(f.got) {
		if time.tick_since(f.start) >= FIXTURE_TIME {return false}
		f.reads += 1
		room := f.got[f.len:]
		n, err := f.native.read(f.native.ctx, f.ends[0], room[:min(len(room), 4096)])
		if n > 0 {
			f.len += n
			continue
		}
		if n == 0 {return false}
		#partial switch err {
		case .EINTR:
		case .EAGAIN:
			return true
		case:
			return false
		}
	}
	return false
}

// Makes both ends nonblocking and confirms it, fills the pipe if asked, and hands the
// writer back with its own flags. The reader stays nonblocking.
@(private = "file")
fixture_prepare :: proc(f: ^Fixture, full: bool) -> Fixture_Step {
	f.ends = {-1, -1}
	f.start = time.tick_now()
	ends, ok := f.native.pipe(f.native.ctx)
	if !ok {return .Pipe}
	f.ends = ends
	original: c.int
	for fd, i in ends {
		flags := f.native.get_flags(f.native.ctx, fd)
		if flags < 0 {return .Get_Flags}
		if !f.native.set_flags(f.native.ctx, fd, flags | O_NONBLOCK) {return .Set_Flags}
		seen := f.native.get_flags(f.native.ctx, fd)
		if seen < 0 {return .Readback}
		if seen & O_NONBLOCK == 0 {return .Missing_Bit}
		if i == 1 {original = flags}
	}
	if full && !fixture_fill(f) {return .Fill}
	if !f.native.set_flags(f.native.ctx, ends[1], original) {return .Restore}
	restored := f.native.get_flags(f.native.ctx, ends[1])
	if restored < 0 || restored &~ FD_WAS_WRITTEN != original &~ FD_WAS_WRITTEN {return .Restore}
	return .None
}

// Takes one end out of its slot and closes it. The slot is cleared first, so a refused
// close is never tried again on a number that may by then name something else.
@(private = "file")
fixture_close_end :: proc(f: ^Fixture, i: int) -> bool {
	fd := f.ends[i]
	if fd < 0 {return true}
	f.ends[i] = -1
	return f.native.close(f.native.ctx, fd)
}

// Closes each owned end once. Both are tried.
@(private = "file")
fixture_close :: proc(f: ^Fixture) -> bool {
	reader := fixture_close_end(f, 0)
	writer := fixture_close_end(f, 1)
	return reader && writer
}

// Gives up the reader, then runs `write` on the writer, which the fixture still owns and
// closes. Nothing is written when the reader could not be closed.
@(private = "file")
lose_reader :: proc(f: ^Fixture, ctx: rawptr, write: proc(ctx: rawptr, f: ^Fixture)) -> bool {
	if !fixture_close_end(f, 0) {return false}
	write(ctx, f)
	return true
}

// Runs body only on a prepared pipe, and closes what was acquired either way.
@(private = "file")
on_pipe :: proc(f: ^Fixture, full: bool, ctx: rawptr, body: proc(ctx: rawptr, f: ^Fixture)) -> (step: Fixture_Step, closed: bool) {
	step = fixture_prepare(f, full)
	if step == .None {body(ctx, f)}
	closed = fixture_close(f)
	return
}

// The scripted calls of one bounded write.
@(private = "file")
Pipe_Script :: struct {
	fix:         ^Fixture, // lifetime: the case's, for one bounded write
	writes:      int,
	waits:       int,
	eintr:       int, // interrupted answers still to give
	short:       int, // bytes the first write accepts, 0 for all
	cut:         int, // as short, and the reader is lost after it
	drain:       bool, // a wait empties the pipe
	latch_write: bool, // the first write latches the stop
	latch_wait:  bool, // a wait latches the stop
	stopped:     bool,
	broken:      bool, // a drain failed, so every later write does
}

@(private = "file")
pipe_ops :: proc(x: ^Pipe_Script) -> Write_Ops {
	return {
		ctx = x,
		write = proc(ctx: rawptr, fd: c.int, data: []u8) -> (int, posix.Errno) {
			x := (^Pipe_Script)(ctx)
			x.writes += 1
			if x.broken {return -1, .EIO}
			if x.latch_write {x.stopped = true}
			if x.eintr > 0 {
				x.eintr -= 1
				return -1, .EINTR
			}
			if x.cut > 0 && x.writes > 1 {return -1, .EPIPE}
			limit := len(data)
			if x.writes == 1 && x.short > 0 {limit = min(limit, x.short)}
			if x.cut > 0 {limit = min(limit, x.cut)}
			return x.fix.native.write(x.fix.native.ctx, fd, data[:limit])
		},
		wait = proc(ctx: rawptr, fd: c.int, ms: int) {
			x := (^Pipe_Script)(ctx)
			x.waits += 1
			if x.latch_wait {x.stopped = true}
			// A stalled reader is waited for with the real poll.
			if !x.drain {
				output_wait({}, fd, ms)
			} else if !fixture_drain(x.fix) {
				x.broken = true
			}
		},
		stopped = proc(ctx: rawptr) -> bool {return (^Pipe_Script)(ctx).stopped},
	}
}

// Held by a test while it reads or changes the real dispositions of the process. Every
// test call of execute takes it, since execute installs the process's real SIGINT handler.
@(private)
real_dispositions: sync.Mutex

// execute with the real process share, under real_dispositions. The mutex covers the
// writes made from inside execute; a sink must not take it again.
@(private)
execute_guarded :: proc(argv: []string, sink: Sink, env: Env) -> int {
	sync.mutex_lock(&real_dispositions)
	defer sync.mutex_unlock(&real_dispositions)
	return execute(argv, sink, env)
}

@(private = "file")
dispositions :: proc() -> (d: [3]Sigaction, ok: bool) {
	ok = true
	for sig, i in ([3]c.int{SIGPIPE, SIGINT, SIGTERM}) {
		if cli_sigaction(sig, nil, &d[i]) != 0 {ok = false}
	}
	return
}

@(private = "file")
Output_Row :: struct {
	name:          string,
	kind:          Output_Kind,
	bytes:         int,
	full:          bool,
	script:        Pipe_Script,
	budget:        time.Duration,
	ok:            bool,
	sent:          int, // bytes of data the reader ends up with
	writes, waits: int, // -1 where the pipe decides
}

@(private = "file")
Output_Case :: struct {
	t:    ^testing.T,
	row:  Output_Row,
	data: []u8, // lifetime: the test's
	ran:  bool,
}

@(private = "file")
output_case :: proc(ctx: rawptr, f: ^Fixture) {
	k := (^Output_Case)(ctx) // lifetime: the test's, for one on_pipe call
	t, row := k.t, k.row
	k.ran = true
	x := row.script
	x.fix = f
	flags := f.native.get_flags(f.native.ctx, f.ends[1])
	sync.mutex_lock(&real_dispositions)
	defer sync.mutex_unlock(&real_dispositions)
	before, asked := dispositions()
	if !testing.expectf(t, flags >= 0 && asked, "%s: baseline", row.name) {return}
	start := time.tick_now()
	ok := write_bounded(f.ends[1], k.data[:row.bytes], row.budget, row.kind, pipe_ops(&x))
	testing.expectf(t, ok == row.ok, "%s: %v", row.name, ok)
	testing.expectf(t, time.tick_since(start) < FIXTURE_TIME, "%s: unbounded", row.name)
	now := f.native.get_flags(f.native.ctx, f.ends[1])
	testing.expectf(t, now >= 0 && now &~ FD_WAS_WRITTEN == flags &~ FD_WAS_WRITTEN, "%s: flags %x, were %x", row.name, now, flags)
	after, asked_again := dispositions()
	testing.expectf(t, asked_again && after == before, "%s: dispositions", row.name)
	testing.expectf(t, row.writes < 0 || x.writes == row.writes, "%s: %d writes", row.name, x.writes)
	testing.expectf(t, row.waits < 0 || x.waits == row.waits, "%s: %d waits", row.name, x.waits)
	if !testing.expectf(t, !x.broken && fixture_drain(f) && f.len >= f.filler, "%s: capture", row.name) {return}
	for b in f.got[:f.filler] {
		if !testing.expectf(t, b == 0, "%s: result inside the filler", row.name) {break}
	}
	sent := f.got[f.filler:f.len]
	testing.expectf(t, string(sent) == string(k.data[:row.sent]), "%s: %d bytes", row.name, len(sent))
	if row.name == "a reader that resumes" {testing.expect(t, x.waits > 0, "200000 bytes fit no pipe")}
	if row.name == "stalled" {testing.expect(t, x.waits > 0, "an idle full pipe was not waited for")}
}

@(test)
output_is_bounded_and_restores_what_it_borrows :: proc(t: ^testing.T) {
	data, data_err := make([]u8, 200_000)
	if !testing.expect(t, data_err == nil, "payload") {return}
	defer delete(data)
	for &b, i in data {b = u8('a' + i % 26)}
	got, got_err := make([]u8, FILL_BYTES)
	if !testing.expect(t, got_err == nil, "capture") {return}
	defer delete(got)
	SECONDS :: time.Second * 10
	for row in ([]Output_Row {
		{name = "a live reader", bytes = 100, budget = SECONDS, ok = true, sent = 100, writes = 1},
		{name = "a reader that resumes", bytes = len(data), script = {drain = true}, budget = time.Second * 30, ok = true, sent = len(data), writes = -1, waits = -1},
		{name = "interrupted", bytes = 100, script = {eintr = 3}, budget = SECONDS, ok = true, sent = 100, writes = 4},
		{name = "stopped with room", bytes = 100, script = {stopped = true}, budget = SECONDS},
		{name = "stopped by an interrupted write", bytes = 100, script = {eintr = 1, latch_write = true}, budget = SECONDS, writes = 1},
		{name = "stopped after a part", bytes = 100, script = {short = 5, latch_write = true}, budget = SECONDS, sent = 5, writes = 1},
		{name = "stopped during a wait", bytes = 100, full = true, script = {drain = true, latch_wait = true}, budget = SECONDS, writes = 1, waits = 1},
		{name = "stalled", bytes = 100, full = true, budget = time.Millisecond * 100, writes = -1, waits = -1},
		{name = "stopped while stalled", bytes = 100, full = true, script = {stopped = true}, budget = time.Second * 30},
		{name = "a stopped diagnostic with a reader", kind = .Diagnostic, bytes = 100, script = {stopped = true}, budget = SECONDS, ok = true, sent = 100, writes = 1},
		{name = "a stopped diagnostic without room", kind = .Diagnostic, bytes = 100, full = true, script = {stopped = true}, budget = time.Second * 30, writes = 1},
		{name = "lost after a part", bytes = 100, script = {cut = 5}, budget = SECONDS, sent = 5, writes = 2},
	}) {
		k := Output_Case{t = t, row = row, data = data}
		f := Fixture{native = real_pipe(), got = got}
		step, closed := on_pipe(&f, row.full, &k, output_case)
		testing.expectf(t, step == .None && k.ran, "%s: setup %v", row.name, step)
		testing.expectf(t, closed, "%s: close", row.name)
	}
	// A reader that is gone is a failure, not the end of the process.
	Gone :: struct {
		t:    ^testing.T,
		data: []u8, // lifetime: the test's
	}
	gone := Gone{t, data}
	f := Fixture{native = real_pipe(), got = got}
	step, closed := on_pipe(&f, false, &gone, proc(ctx: rawptr, f: ^Fixture) {
		g := (^Gone)(ctx) // lifetime: the test's, for one on_pipe call
		closed := lose_reader(f, g, proc(ctx: rawptr, f: ^Fixture) {
			g := (^Gone)(ctx) // lifetime: the test's, for one lose_reader call
			flags := f.native.get_flags(f.native.ctx, f.ends[1])
			sync.mutex_lock(&real_dispositions)
			defer sync.mutex_unlock(&real_dispositions)
			before, asked := dispositions()
			running := Write_Ops{stopped = proc(_: rawptr) -> bool {return false}}
			testing.expect(g.t, !write_bounded(f.ends[1], g.data[:100], time.Second, .Result, running))
			now := f.native.get_flags(f.native.ctx, f.ends[1])
			testing.expectf(g.t, flags >= 0 && now >= 0 && now &~ FD_WAS_WRITTEN == flags &~ FD_WAS_WRITTEN, "flags %x, were %x", now, flags)
			after, asked_again := dispositions()
			testing.expect(g.t, asked && asked_again && after == before)
		})
		testing.expect(g.t, closed, "close the reader")
	})
	testing.expect(t, step == .None && closed, "the closed reader case")
}

@(private = "file")
Pipe_Fault :: enum u8 {
	None,
	Pipe,
	Get,
	Set,
	Readback,
	Missing_Bit,
	Restore_Set,
	Restore_Readback,
	Close,
}

@(private = "file")
Fill_Mode :: enum u8 {
	Block, // one byte goes in, then every size would block
	Large_Block_Only, // as Block, but the one byte request fails otherwise
	Error,
	Zero,
	Interrupted,
	Endless,
}

@(private = "file")
Drain_Mode :: enum u8 {
	Data, // five bytes, then empty
	Error,
	Eof,
	Interrupted,
	Endless,
}

// Recording answers of one pipe, never a system call. Descriptor 0 is its reader.
@(private = "file")
Double :: struct {
	fault:                Pipe_Fault,
	at:                   int, // the end that fails
	fill:                 Fill_Mode,
	drain:                Drain_Mode,
	flags:                [2]c.int,
	gets, sets, closes:   [2]int,
	reads, writes, stray: int,
	last_size:            int,
}

@(private = "file")
DOUBLE_ENDS :: [2]c.int{0, 7}
@(private = "file")
DOUBLE_FLAGS :: [2]c.int{0x8, 0x9}

@(private = "file")
double_end :: proc(d: ^Double, fd: c.int) -> int {
	if fd == 0 {return 0}
	if fd != 7 {d.stray += 1}
	return 1
}

@(private = "file")
double_pipe :: proc(d: ^Double) -> Pipe_Native {
	d.flags = DOUBLE_FLAGS
	return {
		ctx = d,
		pipe = proc(ctx: rawptr) -> ([2]c.int, bool) {
			if (^Double)(ctx).fault == .Pipe {return {-1, -1}, false}
			return DOUBLE_ENDS, true
		},
		get_flags = proc(ctx: rawptr, fd: c.int) -> c.int {
			d := (^Double)(ctx)
			i := double_end(d, fd)
			d.gets[i] += 1
			here := i == d.at
			if here && d.fault == .Get && d.gets[i] == 1 {return -1}
			if here && d.fault == .Readback && d.gets[i] == 2 {return -1}
			if here && d.fault == .Missing_Bit && d.gets[i] == 2 {return d.flags[i] &~ O_NONBLOCK}
			if i == 1 && d.fault == .Restore_Readback && d.gets[i] == 3 {return d.flags[i] | O_NONBLOCK}
			return d.flags[i]
		},
		set_flags = proc(ctx: rawptr, fd, flags: c.int) -> bool {
			d := (^Double)(ctx)
			i := double_end(d, fd)
			d.sets[i] += 1
			if i == d.at && d.fault == .Set && d.sets[i] == 1 {return false}
			if i == 1 && d.fault == .Restore_Set && d.sets[i] == 2 {return false}
			d.flags[i] = flags
			return true
		},
		write = proc(ctx: rawptr, fd: c.int, data: []u8) -> (int, posix.Errno) {
			d := (^Double)(ctx)
			if double_end(d, fd) != 1 {d.stray += 1}
			d.writes += 1
			d.last_size = len(data)
			switch d.fill {
			case .Block:
				if d.writes == 1 {return 1, .NONE}
				return -1, .EAGAIN
			case .Large_Block_Only:
				if d.writes == 1 {return 1, .NONE}
				return -1, len(data) > 1 ? posix.Errno.EAGAIN : posix.Errno.EIO
			case .Error: return -1, .EIO
			case .Zero: return 0, .NONE
			case .Interrupted: return -1, .EINTR
			case .Endless: return len(data), .NONE
			}
			return -1, .EIO
		},
		read = proc(ctx: rawptr, fd: c.int, buf: []u8) -> (int, posix.Errno) {
			d := (^Double)(ctx)
			if double_end(d, fd) != 0 {d.stray += 1}
			d.reads += 1
			switch d.drain {
			case .Data:
				if d.reads == 1 {return min(5, len(buf)), .NONE}
				return -1, .EAGAIN
			case .Error: return -1, .EIO
			case .Eof: return 0, .NONE
			case .Interrupted: return -1, .EINTR
			case .Endless: return 1, .NONE
			}
			return -1, .EIO
		},
		close = proc(ctx: rawptr, fd: c.int) -> bool {
			d := (^Double)(ctx)
			i := double_end(d, fd)
			d.closes[i] += 1
			return !(i == d.at && d.fault == .Close)
		},
	}
}

@(private = "file")
enter :: proc(ctx: rawptr, _: ^Fixture) {
	(^int)(ctx)^ += 1 // lifetime: the test's counter, for one on_pipe call
}

@(test)
a_pipe_that_cannot_be_prepared_is_never_used :: proc(t: ^testing.T) {
	got: [16]u8
	for fault in ([]Pipe_Fault{.Get, .Set, .Readback, .Missing_Bit}) {
		for at in 0 ..< 2 {
			d := Double{fault = fault, at = at}
			f := Fixture{native = double_pipe(&d), got = got[:]}
			entered := 0
			step, closed := on_pipe(&f, true, &entered, enter)
			want: Fixture_Step
			#partial switch fault {
			case .Get: want = .Get_Flags
			case .Set: want = .Set_Flags
			case .Readback: want = .Readback
			case .Missing_Bit: want = .Missing_Bit
			}
			testing.expectf(t, step == want, "%v at %d: %v", fault, at, step)
			testing.expectf(t, entered == 0 && d.reads == 0 && d.writes == 0, "%v at %d: used", fault, at)
			testing.expectf(t, closed && d.closes == [2]int{1, 1} && d.stray == 0, "%v at %d: closes %v", fault, at, d.closes)
		}
	}
	for fault in ([]Pipe_Fault{.Pipe, .Restore_Set, .Restore_Readback}) {
		d := Double{fault = fault}
		f := Fixture{native = double_pipe(&d), got = got[:]}
		entered := 0
		step, closed := on_pipe(&f, true, &entered, enter)
		testing.expectf(t, step == (fault == .Pipe ? Fixture_Step.Pipe : .Restore), "%v: %v", fault, step)
		testing.expectf(t, entered == 0 && d.reads == 0 && closed, "%v: used", fault)
		testing.expectf(t, d.closes == (fault == .Pipe ? [2]int{} : [2]int{1, 1}), "%v: closes %v", fault, d.closes)
	}
	// A close that fails is reported beside a setup that passed, and both are tried.
	for at in 0 ..< 2 {
		d := Double{fault = .Close, at = at}
		f := Fixture{native = double_pipe(&d), got = got[:]}
		entered := 0
		step, closed := on_pipe(&f, false, &entered, enter)
		testing.expect(t, step == .None && entered == 1 && !closed && d.closes == [2]int{1, 1})
		testing.expect_value(t, d.flags, [2]c.int{DOUBLE_FLAGS[0] | O_NONBLOCK, DOUBLE_FLAGS[1]})
	}
}

@(test)
a_refused_reader_close_is_tried_once_and_nothing_is_written :: proc(t: ^testing.T) {
	got: [16]u8
	d := Double{fault = .Close, at = 0} // the reader is descriptor 0
	f := Fixture{native = double_pipe(&d), got = got[:]}
	Attempt :: struct {
		writes:   int,
		reported: bool,
	}
	a: Attempt
	step, closed := on_pipe(&f, false, &a, proc(ctx: rawptr, f: ^Fixture) {
		a := (^Attempt)(ctx) // lifetime: the test's, for one on_pipe call
		a.reported = !lose_reader(f, a, proc(ctx: rawptr, _: ^Fixture) {(^Attempt)(ctx).writes += 1})
	})
	testing.expect(t, step == .None && a.reported && a.writes == 0, "a refused close was not reported")
	// Only the writer is left for the fixture, and its close succeeds.
	testing.expect(t, closed)
	testing.expect_value(t, d.closes, [2]int{1, 1})
	testing.expect(t, d.writes == 0 && d.stray == 0)
}

// The handlers of a fake process, in the order of SIGPIPE, SIGINT and SIGTERM. Calls
// arrive under the share's mutex.
@(private = "file")
Fake_Signals :: struct {
	now:          [3]uintptr,
	fail_install: c.int, // signal whose next install is refused, 0 for none
	fail_restore: c.int, // signal whose next restoration is refused
	refused:      int, // restorations refused
}

@(private = "file")
ORIGINAL_HANDLERS :: [3]uintptr{0x10, 0x20, 0x30}

@(private = "file")
fake_index :: proc(sig: c.int) -> int {
	return sig == SIGPIPE ? 0 : sig == SIGINT ? 1 : 2
}

@(private = "file")
fake_set :: proc(ctx: rawptr, sig: c.int, act: ^Sigaction, old: ^Sigaction) -> bool {
	s := (^Fake_Signals)(ctx) // lifetime: the test's
	i := fake_index(sig)
	// Only a restoration asks for no old value.
	if old == nil {
		if s.fail_restore == sig {
			s.fail_restore = 0
			s.refused += 1
			return false
		}
	} else {
		if s.fail_install == sig {
			s.fail_install = 0
			return false
		}
		old^ = Sigaction{handler = s.now[i]}
	}
	s.now[i] = act.handler
	return true
}

@(test)
a_failed_signal_setup_or_restoration_leaves_no_holder_and_keeps_the_original :: proc(t: ^testing.T) {
	fake := Fake_Signals{now = ORIGINAL_HANDLERS, fail_install = SIGTERM}
	share := Signal_Share{set = fake_set, ctx = &fake}
	held, ok := signals_acquire(&share, GUARDED_ALL)
	testing.expect(t, !ok && held == {})
	testing.expect_value(t, fake.now, ORIGINAL_HANDLERS)
	testing.expect_value(t, share.holders, [Guarded_Signal]int{})

	// Nothing is written without the protection.
	got: [16]u8
	f := Fixture{native = real_pipe(), got = got[:]}
	defer testing.expect(t, fixture_close(&f), "close")
	if !testing.expect_value(t, fixture_prepare(&f, false), Fixture_Step.None) {return}
	fake.fail_install = SIGINT
	data := [3]u8{'a', 'b', 'c'}
	gate: Stream_Gate
	ops := Write_Ops{signals = &share, streams = &gate}
	testing.expect(t, !write_bounded(f.ends[1], data[:], time.Second, .Result, ops))
	testing.expect(t, fixture_drain(&f) && f.len == 0)
	testing.expect_value(t, fake.now, ORIGINAL_HANDLERS)

	// A restoration that fails is a failed write, and the next write still puts the
	// original back, not the temporary handler it found.
	fake.fail_restore = SIGINT
	testing.expect(t, !write_bounded(f.ends[1], data[:], time.Second, .Result, ops))
	testing.expect(t, fake.now[1] != ORIGINAL_HANDLERS[1], "the refused restoration changed it")
	testing.expect(t, write_bounded(f.ends[1], data[:], time.Second, .Result, ops))
	testing.expect_value(t, fake.now, ORIGINAL_HANDLERS)
	testing.expect_value(t, share.holders, [Guarded_Signal]int{})
}

// Two writes on one open file description under two numbers. A is held inside its write
// until B has found the gate taken.
@(private = "file")
Aliased :: struct {
	fd:                            [2]c.int,
	share:                         Signal_Share,
	gate:                          Stream_Gate,
	a_inside, a_go, b_waiting:     sync.Sema,
	ok:                            [2]bool,
	nonblocking:                   [2]bool, // at each write
	holders_at_b:                  int, // shares of SIGINT while B waited
	data:                          [4]u8,
}

@(private = "file")
ALIAS_WAIT :: 30 * time.Second

@(private = "file")
alias_write :: proc(x: ^Aliased, who: int, fd: c.int, data: []u8) -> (int, posix.Errno) {
	flags := c.int(posix.fcntl(posix.FD(fd), .GETFL))
	x.nonblocking[who] = flags >= 0 && flags & O_NONBLOCK != 0
	if who == 0 {
		sync.sema_post(&x.a_inside)
		_ = sync.sema_wait_with_timeout(&x.a_go, ALIAS_WAIT)
	}
	n := cli_write(fd, raw_data(data), c.size_t(len(data)))
	return int(n), n < 0 ? posix.errno() : .NONE
}

@(private = "file")
alias_run :: proc(x: ^Aliased, who: int) {
	ops := Write_Ops {
		ctx = x,
		signals = &x.share,
		streams = &x.gate,
		stopped = proc(_: rawptr) -> bool {return false},
	}
	if who == 0 {
		ops.write = proc(ctx: rawptr, fd: c.int, data: []u8) -> (int, posix.Errno) {return alias_write((^Aliased)(ctx), 0, fd, data)}
	} else {
		ops.write = proc(ctx: rawptr, fd: c.int, data: []u8) -> (int, posix.Errno) {return alias_write((^Aliased)(ctx), 1, fd, data)}
		ops.blocked = proc(ctx: rawptr) {
			x := (^Aliased)(ctx) // lifetime: the test's, joined before it ends
			sync.mutex_lock(&x.share.mu)
			x.holders_at_b = x.share.holders[.Int]
			sync.mutex_unlock(&x.share.mu)
			sync.sema_post(&x.b_waiting)
		}
	}
	x.ok[who] = write_bounded(x.fd[who], x.data[:], ALIAS_WAIT, .Result, ops)
}

@(test)
overlapping_writes_on_one_stream_restore_the_original_flags_and_handlers :: proc(t: ^testing.T) {
	got: [64]u8
	f := Fixture{native = real_pipe(), got = got[:]}
	defer testing.expect(t, fixture_close(&f), "close")
	if !testing.expect_value(t, fixture_prepare(&f, false), Fixture_Step.None) {return}
	alias := c.int(posix.dup(posix.FD(f.ends[1])))
	if !testing.expect(t, alias >= 0, "dup") {return}
	defer posix.close(posix.FD(alias))
	before := f.native.get_flags(f.native.ctx, f.ends[1])

	fake := Fake_Signals{now = ORIGINAL_HANDLERS}
	x := Aliased{fd = {f.ends[1], alias}, data = {'w', 'x', 'y', 'z'}}
	x.share = Signal_Share{set = fake_set, ctx = &fake}
	// lifetime: x and fake are this test's; both threads are joined below before it ends.
	a := thread.create_and_start_with_poly_data2(&x, 0, alias_run)
	if !testing.expect(t, a != nil, "thread") {return}
	inside := sync.sema_wait_with_timeout(&x.a_inside, ALIAS_WAIT)
	// lifetime: as for A; b is destroyed, which joins it, before x ends.
	b := thread.create_and_start_with_poly_data2(&x, 1, alias_run)
	waited := b != nil && sync.sema_wait_with_timeout(&x.b_waiting, ALIAS_WAIT)
	sync.sema_post(&x.a_go)
	thread.destroy(a)
	if b != nil {thread.destroy(b)}

	testing.expect(t, inside && waited, "B did not wait for A")
	testing.expect_value(t, x.ok, [2]bool{true, true})
	testing.expect(t, x.nonblocking[0] && x.nonblocking[1], "a write with a blocking stream")
	testing.expect_value(t, x.holders_at_b, 2)
	testing.expect_value(t, fake.now, ORIGINAL_HANDLERS)
	testing.expect_value(t, x.share.holders, [Guarded_Signal]int{})
	after := f.native.get_flags(f.native.ctx, f.ends[1])
	testing.expectf(t, after &~ FD_WAS_WRITTEN == before &~ FD_WAS_WRITTEN, "flags %x, were %x", after, before)
	testing.expect(t, fixture_drain(&f))
	testing.expect_value(t, string(got[:f.len]), "wxyzwxyz")
}

@(test)
a_pipe_fill_needs_one_byte_to_block_and_is_bounded :: proc(t: ^testing.T) {
	Row :: struct {
		mode:   Fill_Mode,
		step:   Fixture_Step,
		writes: int,
	}
	got: [16]u8
	for row in ([]Row {
		// 4096 takes one byte, then 4096, 2048 and so on down to 1 would block.
		{.Block, .None, 14},
		{.Large_Block_Only, .Fill, 14},
		{.Error, .Fill, 1},
		{.Zero, .Fill, 1},
		{.Interrupted, .Fill, FIXTURE_CALLS},
		// The byte after the last allowed one ends it.
		{.Endless, .Fill, FILL_BYTES / 4096 + 1},
	}) {
		d := Double{fill = row.mode}
		f := Fixture{native = double_pipe(&d), got = got[:]}
		entered := 0
		step, closed := on_pipe(&f, true, &entered, enter)
		testing.expectf(t, step == row.step && d.writes == row.writes, "%v: %v after %d", row.mode, step, d.writes)
		testing.expectf(t, entered == (row.step == .None ? 1 : 0), "%v: entered %d", row.mode, entered)
		testing.expectf(t, closed && d.closes == [2]int{1, 1} && d.stray == 0, "%v: closes %v", row.mode, d.closes)
		if row.mode == .Block {testing.expect(t, d.last_size == 1 && f.filler == 1)}
	}
}

@(test)
a_pipe_drain_reports_what_it_could_not_read :: proc(t: ^testing.T) {
	got, got_err := make([]u8, 2 * FIXTURE_CALLS)
	if !testing.expect(t, got_err == nil, "capture") {return}
	defer delete(got)
	Row :: struct {
		mode:  Drain_Mode,
		room:  int,
		ok:    bool,
		reads: int,
	}
	for row in ([]Row {
		{.Data, 16, true, 2},
		{.Data, 0, false, 0},
		{.Data, 5, false, 1},
		{.Error, 16, false, 1},
		{.Eof, 16, false, 1},
		{.Interrupted, 16, false, FIXTURE_CALLS},
		{.Endless, 2 * FIXTURE_CALLS, false, FIXTURE_CALLS},
	}) {
		d := Double{drain = row.mode}
		f := Fixture{native = double_pipe(&d), got = got[:row.room]}
		if !testing.expect_value(t, fixture_prepare(&f, false), Fixture_Step.None) {return}
		ok := fixture_drain(&f)
		testing.expectf(t, ok == row.ok && d.reads == row.reads, "%v in %d: %v after %d", row.mode, row.room, ok, d.reads)
		testing.expect(t, fixture_close(&f) && d.stray == 0)
	}
	// A drain that fails inside a wait ends the write at its next step.
	d := Double{drain = .Error, fill = .Error}
	f := Fixture{native = double_pipe(&d), got = got}
	if !testing.expect_value(t, fixture_prepare(&f, false), Fixture_Step.None) {return}
	x := Pipe_Script{fix = &f, drain = true}
	ops := pipe_ops(&x)
	ops.wait(ops.ctx, f.ends[1], 1)
	data: [10]u8
	testing.expect(t, x.broken)
	testing.expect(t, !write_until(f.ends[1], data[:], time.Second, .Result, ops))
	testing.expect(t, x.writes == 1 && d.writes == 0 && d.reads == 1)
	testing.expect(t, fixture_close(&f))
}

// A sink whose result side is the bounded writer of a run that was stopped.
@(private = "file")
Stopped_Run :: struct {
	script:    Pipe_Script,
	out, errs: int,
}

@(test)
a_stopped_run_delivers_no_result_and_dispatches_once :: proc(t: ^testing.T) {
	lab: Lab
	lab_make(t, &lab)
	csv := "name,value\nalpha,42\n"
	testing.expect(t, write_file(lab.input, "a.csv", transmute([]u8)csv, 0o600))
	fake := new_fake()
	env := fake_env(&fake, context.allocator)
	a := bring_up(t, &lab, 1, 2, "a.csv", transmute([]u8)csv, BASE_TIME + 3600, env)
	id, pin := hex_of(lab.id), hex_of(a.pin)
	argv := []string{"invoke", "--store", lab.store, "--store-id", id, "--operation", route_id(1), "--generation", fmt.tprint(a.generation), "--pin", pin, "--directory", lab.input, "--file", "a.csv"}

	got: [256]u8
	f := Fixture{native = real_pipe(), got = got[:]}
	defer testing.expect(t, fixture_close(&f), "close")
	if !testing.expect_value(t, fixture_prepare(&f, false), Fixture_Step.None) {return}
	run := Stopped_Run{script = {fix = &f, stopped = true}}
	sink := Sink {
		ctx = &run, // lifetime: this test's, for the one execute call
		write_out = proc(ctx: rawptr, data: []u8) -> bool {
			r := (^Stopped_Run)(ctx)
			r.out += 1
			return write_bounded(r.script.fix.ends[1], data, time.Second, .Result, pipe_ops(&r.script))
		},
		write_err = proc(ctx: rawptr, data: []u8) -> bool {
			r := (^Stopped_Run)(ctx)
			r.errs += 1
			return write_bounded(r.script.fix.ends[1], data, time.Second, .Diagnostic, pipe_ops(&r.script))
		},
	}
	probe: Handler_Probe
	outer := observe(&probe)
	code := execute_guarded(argv, sink, env)
	observe(outer)
	testing.expect_value(t, code, 1)
	testing.expect_value(t, probe.calls[.Anydoc_Convert], u32(1))
	testing.expect(t, run.out == 1 && run.errs == 1)
	// The one write is the diagnostic's; the result never reached the descriptor.
	testing.expect_value(t, run.script.writes, 1)
	testing.expect(t, fixture_drain(&f))
	testing.expect_value(t, string(got[:f.len]), "noko: connector: output: io\n")
}

@(private = "file")
Captured :: struct {
	bytes: [8192]u8,
	n:     int,
	calls: int,
}

@(private = "file")
captured_write :: proc(ctx: rawptr, data: []u8) -> bool {
	c := (^Captured)(ctx) // lifetime: the test's
	c.calls += 1
	c.n += copy(c.bytes[c.n:], data)
	return true
}

// The entry point itself leaves the caller's SIGPIPE disposition as it found it. A
// handler of our own stands for the caller's, so an installed SIG_IGN shows. The process
// share is locked while it has no holder, so no other test changes a handler meanwhile;
// help and list take no share.
@(test)
the_entry_point_keeps_the_callers_pipe_disposition :: proc(t: ^testing.T) {
	sync.mutex_lock(&real_dispositions)
	defer sync.mutex_unlock(&real_dispositions)
	start := time.tick_now()
	nobody: [Guarded_Signal]int
	for {
		sync.mutex_lock(&process_signals.mu)
		if process_signals.holders == nobody {break}
		sync.mutex_unlock(&process_signals.mu)
		if !testing.expect(t, time.tick_since(start) < FIXTURE_TIME, "the share stayed held") {return}
		time.sleep(time.Millisecond)
	}
	defer sync.mutex_unlock(&process_signals.mu)

	known := Sigaction{handler = transmute(uintptr)on_caller_pipe}
	original: Sigaction
	if !testing.expect(t, cli_sigaction(SIGPIPE, &known, &original) == 0, "install") {return}
	defer testing.expect(t, cli_sigaction(SIGPIPE, &original, nil) == 0, "restore")
	before, asked := dispositions()
	if !testing.expect(t, asked && before[0].handler == known.handler, "baseline") {return}

	out, errs: Captured
	sink := Sink {
		ctx = &out, // lifetime: this test's, for the calls below
		write_out = captured_write,
		write_err = proc(_: rawptr, _: []u8) -> bool {return false},
	}
	entry_sink = &sink
	defer entry_sink = nil
	for argv in ([][]string{{"--help"}, {"list"}}) {
		out, errs = {}, {}
		testing.expectf(t, process_main(argv) == 0, "%s", argv[0])
		testing.expectf(t, out.calls == 1 && out.n > 0, "%s was not captured", argv[0])
		after, asked_again := dispositions()
		testing.expectf(t, asked_again && after == before, "%s changed a disposition", argv[0])
	}
}

@(private = "file")
on_caller_pipe :: proc "c" (_: c.int) {}

// An invocation whose sink is the bounded writer, sharing the handlers of its caller.
@(private = "file")
Shared_Run :: struct {
	fake:            Fake_Signals,
	share:           Signal_Share,
	gate:            Stream_Gate,
	fd:              c.int,
	out, errs:       int,
	int_at_error:    uintptr, // SIGINT's handler when a diagnostic was submitted
}

@(private = "file")
shared_ops :: proc(r: ^Shared_Run) -> Write_Ops {
	return {signals = &r.share, streams = &r.gate, stopped = proc(_: rawptr) -> bool {return false}}
}

@(private = "file")
shared_sink :: proc(r: ^Shared_Run) -> Sink {
	return {
		ctx = r, // lifetime: the test's
		write_out = proc(ctx: rawptr, data: []u8) -> bool {
			r := (^Shared_Run)(ctx)
			r.out += 1
			return write_bounded(r.fd, data, time.Second, .Result, shared_ops(r))
		},
		write_err = proc(ctx: rawptr, data: []u8) -> bool {
			r := (^Shared_Run)(ctx)
			r.errs += 1
			r.int_at_error = r.fake.now[1]
			return write_bounded(r.fd, data, time.Second, .Diagnostic, shared_ops(r))
		},
	}
}

@(test)
a_refused_interrupt_handler_stops_the_invocation_and_its_restoration_is_checked :: proc(t: ^testing.T) {
	lab: Lab
	lab_make(t, &lab)
	csv := "name,value\nalpha,42\n"
	testing.expect(t, write_file(lab.input, "a.csv", transmute([]u8)csv, 0o600))
	fake_time := new_fake()
	env := fake_env(&fake_time, context.allocator)
	a := bring_up(t, &lab, 1, 2, "a.csv", transmute([]u8)csv, BASE_TIME + 3600, env)
	id, pin := hex_of(lab.id), hex_of(a.pin)
	invoke := []string{"invoke", "--store", lab.store, "--store-id", id, "--operation", route_id(1), "--generation", fmt.tprint(a.generation), "--pin", pin, "--directory", lab.input, "--file", "a.csv"}
	stale := []string{"invoke", "--store", lab.store, "--store-id", id, "--operation", route_id(1), "--generation", "1", "--pin", pin, "--directory", lab.input, "--file", "a.csv"}
	fresh := fmt.tprintf("%s/unmade", lab.input)
	create := []string{"create", "--store", fresh}

	got: [8192]u8
	f := Fixture{native = real_pipe(), got = got[:]}
	defer testing.expect(t, fixture_close(&f), "close")
	if !testing.expect_value(t, fixture_prepare(&f, false), Fixture_Step.None) {return}

	// lifetime: r outlives every share and sink made from it below.
	r: Shared_Run
	sink := shared_sink(&r)
	begin :: proc(r: ^Shared_Run, fd: c.int, fail_install, fail_restore: c.int) {
		r^ = {fake = {now = ORIGINAL_HANDLERS, fail_install = fail_install, fail_restore = fail_restore}, fd = fd}
		r.share = {set = fake_set, ctx = &r.fake}
	}
	probe: Handler_Probe
	outer := observe(&probe)
	defer observe(outer)

	// Refused setup: no dispatch, no result, no store. The diagnostic's own install succeeds.
	for argv in ([][]string{invoke, create}) {
		begin(&r, f.ends[1], SIGINT, 0)
		f.len = 0
		testing.expectf(t, execute_shared(argv, sink, env, &r.share) == 1, "%s", argv[0])
		testing.expectf(t, r.out == 0 && r.errs == 1, "%s: %d out, %d err", argv[0], r.out, r.errs)
		testing.expect(t, fixture_drain(&f))
		testing.expect_value(t, string(got[:f.len]), "noko: connector: signals: io\n")
		testing.expect_value(t, r.share.holders, [Guarded_Signal]int{})
		testing.expect_value(t, r.fake.now, ORIGINAL_HANDLERS)
	}
	testing.expect_value(t, probe.calls[.Anydoc_Convert], u32(0))
	testing.expect(t, !os.exists(fresh), "a store was created")

	// Refused last restoration after a delivered result.
	probe = {}
	begin(&r, f.ends[1], 0, SIGINT)
	f.len = 0
	testing.expect_value(t, execute_shared(invoke, sink, env, &r.share), 1)
	testing.expect_value(t, r.fake.refused, 1)
	testing.expect_value(t, probe.calls[.Anydoc_Convert], u32(1))
	testing.expect(t, r.out == 1 && r.errs == 1)
	// The diagnostic found our handler still installed, and its release put the original back.
	testing.expect(t, r.int_at_error != ORIGINAL_HANDLERS[1], "the refused restoration changed it")
	testing.expect_value(t, r.fake.now, ORIGINAL_HANDLERS)
	testing.expect_value(t, r.share.holders, [Guarded_Signal]int{})
	testing.expect(t, fixture_drain(&f))
	testing.expect(t, strings.has_prefix(string(got[:f.len]), "{"), "no result")
	testing.expect(t, strings.has_suffix(string(got[:f.len]), "noko: connector: signals: io\n"), "no diagnostic")

	// An earlier failure keeps its own code and says nothing more.
	begin(&r, f.ends[1], 0, SIGINT)
	f.len = 0
	testing.expect_value(t, execute_shared(stale, sink, env, &r.share), 3)
	testing.expect(t, r.fake.refused == 1 && r.out == 0 && r.errs == 1)
	testing.expect_value(t, r.share.holders, [Guarded_Signal]int{})
	testing.expect(t, fixture_drain(&f))
}
