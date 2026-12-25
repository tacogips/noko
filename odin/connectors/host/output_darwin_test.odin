#+build darwin
#+test
package connector_host

// The bounded process sink. The pipe of each case belongs to a Fixture that cannot
// block: both ends are nonblocking and read back before any I/O, and filling and
// draining stop at a call budget, a byte budget and a deadline.

import "core:c"
import "core:fmt"
import "core:sys/posix"
import "core:testing"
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

// Closes each owned end once. Both are tried.
@(private = "file")
fixture_close :: proc(f: ^Fixture) -> bool {
	ok := true
	for &fd in f.ends {
		if fd >= 0 && !f.native.close(f.native.ctx, fd) {ok = false}
		fd = -1
	}
	return ok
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
		if !testing.expect(g.t, f.native.close(f.native.ctx, f.ends[0]), "close the reader") {return}
		f.ends[0] = -1
		before, asked := dispositions()
		running := Write_Ops{stopped = proc(_: rawptr) -> bool {return false}}
		testing.expect(g.t, !write_bounded(f.ends[1], g.data[:100], time.Second, .Result, running))
		after, asked_again := dispositions()
		testing.expect(g.t, asked && asked_again && after == before)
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
	code := execute(argv, sink, env)
	observe(outer)
	testing.expect_value(t, code, 1)
	testing.expect_value(t, probe.calls[.Anydoc_Convert], u32(1))
	testing.expect(t, run.out == 1 && run.errs == 1)
	// The one write is the diagnostic's; the result never reached the descriptor.
	testing.expect_value(t, run.script.writes, 1)
	testing.expect(t, fixture_drain(&f))
	testing.expect_value(t, string(got[:f.len]), "noko: connector: output: io\n")
}
