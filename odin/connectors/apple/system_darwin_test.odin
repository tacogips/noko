#+build darwin
#+test
// The child's pipes and flags, each refused in turn, its deadline and cleanup,
// and the loading of a body. Called from change_memory, so that the package keeps
// its registrations. No process is started.
package connector_apple

import "core:c"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"

@(private = "file")
Setup_Double :: struct {
	fail_pipe: int, // which pipe call fails, 0 for none
	fail_step: Maybe(Flag_Step),
	pipes:     int,
	starts:    int,
	ends:      [4]^os.File, // acquired, in order
	closes:    [4]int,
	acquired:  int,
	stray:     int, // closes of something never acquired

	// For a child that the double starts.
	output:                              string, // what it writes before the run reads
	waits, kills, eintr, unbounded:      int,
	kill_refused, ends_after_kill, gone: bool,

	// The clock double of the deadline rows.
	clock, at_poll, at_wait: time.Duration,
	not_yet:                 int, // waits that answer Timeout before the exit
	child_in:                posix.FD, // a duplicate of the child's end of its input
}

@(private = "file")
setup_ops :: proc(d: ^Setup_Double) -> Child_Ops {
	return {
		ctx = d, // lifetime: the case's, for one run
		pipe = proc(ctx: rawptr) -> (^os.File, ^os.File, os.Error) {
			d := (^Setup_Double)(ctx)
			d.pipes += 1
			if d.pipes == d.fail_pipe {return nil, nil, os.General_Error.Timeout}
			r, w, err := os.pipe()
			if err == nil {
				d.ends[d.acquired], d.ends[d.acquired + 1] = r, w
				d.acquired += 2
			}
			return r, w, err
		},
		flags = proc(ctx: rawptr, step: Flag_Step, _: posix.FD) -> bool {
			failing, set := (^Setup_Double)(ctx).fail_step.?
			return !set || failing != step
		},
		close = proc(ctx: rawptr, f: ^os.File) {
			d := (^Setup_Double)(ctx)
			for i in 0 ..< d.acquired {
				if d.ends[i] == f {
					d.closes[i] += 1
					if d.closes[i] == 1 {os.close(f)}
					return
				}
			}
			d.stray += 1
		},
		start = proc(ctx: rawptr, _: os.Process_Desc) -> (os.Process, os.Error) {
			(^Setup_Double)(ctx).starts += 1
			return {}, os.General_Error.Timeout
		},
	}
}

@(private)
setup_refusals :: proc(t: ^testing.T) {
	Row :: struct {
		fail_pipe: int,
		fail_step: Maybe(Flag_Step),
		status:    Run_Status,
		acquired:  int,
		starts:    int,
	}
	for row in ([]Row {
		{1, nil, .Setup, 0, 0},
		{2, nil, .Setup, 2, 0},
		{0, Flag_Step.No_Sigpipe, .Setup, 4, 0},
		{0, Flag_Step.Nonblocking_Write, .Setup, 4, 0},
		{0, Flag_Step.Nonblocking_Read, .Setup, 4, 0},
		// With everything prepared, a refused launch keeps its own code.
		{0, nil, .Launch, 4, 1},
	}) {
		d := Setup_Double{fail_pipe = row.fail_pipe, fail_step = row.fail_step}
		n := Native{program = "/nonexistent"}
		out := make([dynamic]u8, context.temp_allocator)
		status, unreaped := native_run_with(&n, setup_ops(&d), "1", {time.Hour, 16}, &out)
		testing.expect(t, !unreaped)
		testing.expectf(t, status == row.status, "pipe %d, %v: %v", row.fail_pipe, row.fail_step, status)
		testing.expect_value(t, d.starts, row.starts)
		testing.expect_value(t, d.acquired, row.acquired)
		for i in 0 ..< d.acquired {testing.expectf(t, d.closes[i] == 1, "end %d closed %d times", i, d.closes[i])}
		testing.expect_value(t, d.stray, 0)
	}
	child_cleanup(t)
	child_deadline(t)
	load_cases(t)
	load_refuses_dispatch(t)
	load_close(t)
	stream_cases(t)
}

// A child that takes the whole script and closes its output, with a clock that
// the poll and wait doubles set.
@(private = "file")
timed_ops :: proc(d: ^Setup_Double) -> Child_Ops {
	ops := cleanup_ops(d)
	ops.start = proc(ctx: rawptr, desc: os.Process_Desc) -> (os.Process, os.Error) {
		d := (^Setup_Double)(ctx)
		d.starts += 1
		d.child_in = posix.dup(posix.FD(os.fd(desc.stdin)))
		if d.child_in < 0 {return {}, os.General_Error.Invalid_File}
		return {}, nil
	}
	ops.now = proc(ctx: rawptr) -> time.Tick {
		return time.tick_add(time.Tick{}, (^Setup_Double)(ctx).clock)
	}
	ops.poll = proc(ctx: rawptr, fds: []posix.pollfd, ms: c.int) -> c.int {
		d := (^Setup_Double)(ctx)
		ready := posix.poll(raw_data(fds), posix.nfds_t(len(fds)), ms)
		d.clock = d.at_poll
		return ready
	}
	ops.wait = proc(ctx: rawptr, _: os.Process, _: time.Duration) -> (os.Process_State, os.Error) {
		d := (^Setup_Double)(ctx)
		d.waits += 1
		if d.not_yet > 0 {
			d.not_yet -= 1
			return {}, os.General_Error.Timeout
		}
		d.clock = d.at_wait
		return {success = true}, nil
	}
	return ops
}

// What fd holds, without waiting. ended is true when the end of the stream
// follows: a would-block or a failed read is not an end. The text is temporary.
@(private = "file")
drain :: proc(fd: posix.FD) -> (text: string, ended: bool) {
	flags := posix.fcntl(fd, .GETFL)
	if flags == -1 || posix.fcntl(fd, .SETFL, flags | c.int(posix.O_NONBLOCK)) == -1 {return}
	buf: [8]u8
	got := 0
	for got < len(buf) {
		n := posix.read(fd, raw_data(buf[got:]), uint(len(buf) - got))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n <= 0 {
			ended = n == 0
			break
		}
		got += int(n)
	}
	kept, err := strings.clone(string(buf[:got]), context.temp_allocator)
	return kept, ended && err == nil
}

// Success needs readiness and the confirmed exit before the deadline, also after
// a wait that had to be repeated. A reaped child is never signalled.
@(private = "file")
child_deadline :: proc(t: ^testing.T) {
	DEADLINE :: time.Minute
	JUST :: DEADLINE - time.Nanosecond
	Row :: struct {
		name:             string,
		at_poll, at_wait: time.Duration,
		not_yet, waits:   int,
		status:           Run_Status,
	}
	for row in ([]Row {
		{"in time", JUST, JUST, 0, 1, .Ok},
		{"ready too late", DEADLINE, DEADLINE, 0, 1, .Timeout},
		{"exit too late", JUST, DEADLINE, 0, 1, .Timeout},
		{"in time after a retry", JUST, JUST, 1, 2, .Ok},
		{"late after a retry", JUST, DEADLINE, 1, 2, .Timeout},
	}) {
		d := Setup_Double{at_poll = row.at_poll, at_wait = row.at_wait, not_yet = row.not_yet, child_in = -1}
		n := Native{program = "/nonexistent"}
		out := make([dynamic]u8, context.temp_allocator)
		status, unreaped := native_run_with(&n, timed_ops(&d), "1", {DEADLINE, 16}, &out)
		if d.child_in >= 0 {
			// Late readiness transfers nothing. In time, the script is all of it.
			sent, ended := drain(d.child_in)
			testing.expectf(t, ended && sent == ("" if row.at_poll >= DEADLINE else "1"), "%s: the child got %q, end %v", row.name, sent, ended)
			testing.expect(t, posix.close(d.child_in) == .OK)
		}
		testing.expectf(t, d.child_in >= 0, "%s: no copy of the child's input", row.name)
		testing.expectf(t, status == row.status && !unreaped, "%s: %v %v", row.name, status, unreaped)
		testing.expectf(t, d.waits == row.waits && d.kills == 0 && d.starts == 1, "%s: %d waits, %d kills", row.name, d.waits, d.kills)
		for i in 0 ..< d.acquired {testing.expectf(t, d.closes[i] == 1, "%s: end %d closed %d times", row.name, i, d.closes[i])}
		testing.expect_value(t, d.stray, 0)
	}
}

// One scripted read: an error, or the data, where "" is the end of the input.
@(private = "file")
Read_Step :: struct {
	data: string,
	err:  posix.Errno,
}

// Scripted reads over a real pipe. The last step repeats. refuse is the flag call
// that fails: 1 reads them, 2 sets nonblocking, 3 confirms it, 4 restores.
@(private = "file")
Load_Double :: struct {
	steps:                    []Read_Step,
	at, reads, controls:      int,
	refuse:                   int,
	clock, per_call:          time.Duration,
	// The time that the read of the end takes the clock to.
	eof_at:                   time.Duration,
}

@(private = "file")
load_double_ops :: proc(d: ^Load_Double, input: posix.FD, budget: time.Duration) -> Load_Ops {
	ops := Load_Ops {
		input  = input,
		budget = budget,
		stream = {
			ctx = d, // lifetime: the row's, for one load
			ctl = proc(ctx: rawptr, fd: posix.FD, cmd: posix.FCNTL_Cmd, arg: c.int) -> (c.int, posix.Errno) {
				d := (^Load_Double)(ctx)
				d.controls += 1
				if d.controls == d.refuse {return -1, .EPERM}
				value := posix.fcntl(fd, cmd, arg)
				return value, value == -1 ? posix.errno() : .NONE
			},
		},
	}
	if d.steps != nil {
		ops.read = proc(ctx: rawptr, _: posix.FD, into: []u8) -> (int, posix.Errno) {
			d := (^Load_Double)(ctx)
			d.reads += 1
			if d.reads > 1000 {return 0, .NONE} // a runaway loop ends, and the row fails
			step := d.steps[min(d.at, len(d.steps) - 1)]
			d.at += 1
			if step.err != .NONE {return -1, step.err}
			if step.data == "" && d.eof_at > 0 {d.clock = d.eof_at}
			return copy(into, step.data), .NONE
		}
	}
	if d.per_call > 0 || d.eof_at > 0 {
		ops.now = proc(ctx: rawptr) -> time.Tick {
			d := (^Load_Double)(ctx)
			d.clock += d.per_call
			return time.tick_add(time.Tick{}, d.clock)
		}
	}
	return ops
}

// Standard input under one budget: short reads, interruptions, a writer that
// sends nothing more, the cap, and every flag call refused. The descriptor stays
// open and has its flags again.
@(private = "file")
load_cases :: proc(t: ^testing.T) {
	Row :: struct {
		name:     string,
		sent:     string, // written to the real pipe
		open:     bool, // the writer stays open
		steps:    []Read_Step,
		refuse:   int,
		budget:   time.Duration,
		per_call: time.Duration,
		eof_at:   time.Duration,
		reads:    int, // 0 is not counted
		status:   Run_Status,
		loaded:   string,
	}
	for row in ([]Row {
		{name = "exact cap", sent = "12345678", budget = time.Hour, status = .Ok, loaded = "12345678"},
		{name = "one byte over", sent = "123456789", budget = time.Hour, status = .Too_Large},
		{name = "no end", sent = "abc", open = true, budget = 50 * time.Millisecond, status = .Timeout, loaded = "abc"},
		{
			name = "short reads",
			steps = {{data = "ab"}, {err = .EINTR}, {err = .EAGAIN}, {data = "c"}, {}},
			budget = time.Hour,
			status = .Ok,
			loaded = "abc",
		},
		// The read of the end itself takes the time: one tick before, at and after expiry.
		{name = "end in time", steps = {{data = "abc"}, {}}, budget = time.Second, eof_at = time.Second - time.Nanosecond, reads = 2, status = .Ok, loaded = "abc"},
		{name = "end at expiry", steps = {{data = "abc"}, {}}, budget = time.Second, eof_at = time.Second, reads = 2, status = .Timeout, loaded = "abc"},
		{name = "end after expiry", steps = {{data = "abc"}, {}}, budget = time.Second, eof_at = time.Second + time.Nanosecond, reads = 2, status = .Timeout, loaded = "abc"},
		{name = "only interrupted", steps = {{err = .EINTR}}, budget = 100 * time.Millisecond, per_call = time.Millisecond, status = .Timeout},
		{name = "only empty", steps = {{err = .EAGAIN}}, budget = 100 * time.Millisecond, per_call = time.Millisecond, status = .Timeout},
		{name = "broken", steps = {{data = "ab"}, {err = .EIO}}, budget = time.Hour, status = .Failed, loaded = "ab"},
		{name = "flags unread", sent = "a", refuse = 1, budget = time.Hour, status = .Setup},
		{name = "stays blocking", sent = "a", refuse = 2, budget = time.Hour, status = .Setup},
		{name = "not confirmed", sent = "a", refuse = 3, budget = time.Hour, status = .Setup},
		{name = "not restored", sent = "a", refuse = 4, budget = time.Hour, status = .Failed, loaded = "a"},
	}) {
		ends: [2]posix.FD
		if posix.pipe(&ends) != .OK {
			testing.expect(t, false, "no pipe")
			return
		}
		if row.sent != "" {testing.expect(t, int(posix.write(ends[1], raw_data(row.sent), uint(len(row.sent)))) == len(row.sent))}
		if !row.open {testing.expect(t, posix.close(ends[1]) == .OK)}
		before := posix.fcntl(ends[0], .GETFL)
		d := Load_Double{steps = row.steps, refuse = row.refuse, per_call = row.per_call, eof_at = row.eof_at}
		out := make([dynamic]u8, context.temp_allocator)
		started := time.tick_now()
		status := native_load_with(load_double_ops(&d, ends[0], row.budget), "-", 8, &out)
		testing.expectf(t, time.tick_since(started) < 30 * time.Second, "%s: the load did not end", row.name)
		testing.expectf(t, status == row.status, "%s: %v", row.name, status)
		testing.expectf(t, string(out[:]) == row.loaded, "%s: %q", row.name, string(out[:]))
		testing.expectf(t, d.reads <= 1000, "%s: %d reads", row.name, d.reads)
		testing.expectf(t, row.reads == 0 || d.reads == row.reads, "%s: %d reads", row.name, d.reads)
		after := posix.fcntl(ends[0], .GETFL)
		want := before
		if row.refuse == 4 {want |= c.int(posix.O_NONBLOCK)}
		// -1 would be a descriptor that the load closed.
		testing.expectf(t, after == want, "%s: flags %d, not %d", row.name, after, want)
		testing.expect(t, posix.close(ends[0]) == .OK)
		if row.open {testing.expect(t, posix.close(ends[1]) == .OK)}
	}
}

// A body that does not end, or that ends too late, starts no process.
@(private = "file")
load_refuses_dispatch :: proc(t: ^testing.T) {
	Held :: struct {
		fake:   Fake, // first, so that run can read ctx as a Fake
		input:  posix.FD,
		double: Load_Double,
	}
	ends: [2]posix.FD
	if posix.pipe(&ends) != .OK {
		testing.expect(t, false, "no pipe")
		return
	}
	defer {
		testing.expect(t, posix.close(ends[0]) == .OK)
		testing.expect(t, posix.close(ends[1]) == .OK)
	}
	testing.expect(t, posix.write(ends[1], raw_data(string("<div>")), 5) == 5)
	// lifetime: h outlives the one run that borrows it.
	h := Held{input = ends[0]}
	system := fake_system(&h.fake)
	system.ctx = &h
	system.load = proc(ctx: rawptr, path: string, limit: int, out: ^[dynamic]u8) -> Run_Status {
		h := (^Held)(ctx)
		h.fake.loads += 1
		return native_load_with({input = h.input, budget = 20 * time.Millisecond}, path, limit, out)
	}
	line := strings.builder_make(context.temp_allocator)
	code := run(&system, {"notes", "create", "--folder", "F", "--name", "n", "--body-file", "-"}, &line)
	testing.expect_value(t, code, 2)
	testing.expect_value(t, strings.to_string(line), `{"ok":false,"code":"INVALID_ARGUMENT","message":"The body file cannot be read."}` + "\n")
	testing.expect_value(t, h.fake.loads, 1)
	testing.expect_value(t, h.fake.calls, 0)

	// A valid beginning, then an end that arrives when the time is up.
	h.fake = {}
	steps := [?]Read_Step{{data = "<div>"}, {}}
	h.double = {steps = steps[:], eof_at = time.Second}
	system.load = proc(ctx: rawptr, path: string, limit: int, out: ^[dynamic]u8) -> Run_Status {
		h := (^Held)(ctx)
		h.fake.loads += 1
		// The stream calls of the double read ctx as the Load_Double.
		return native_load_with(load_double_ops(&h.double, h.input, time.Second), path, limit, out)
	}
	strings.builder_reset(&line)
	code = run(&system, {"notes", "create", "--folder", "F", "--name", "n", "--body-file", "-"}, &line)
	testing.expect_value(t, code, 2)
	testing.expect_value(t, strings.to_string(line), `{"ok":false,"code":"INVALID_ARGUMENT","message":"The body file cannot be read."}` + "\n")
	testing.expect_value(t, h.double.reads, 2)
	testing.expect_value(t, h.fake.loads, 1)
	testing.expect_value(t, h.fake.calls, 0)
}

// The owned descriptor of a named file is closed once on every way out. A refused
// close turns a success into a failure and keeps an earlier one.
@(private = "file")
load_close :: proc(t: ^testing.T) {
	Closer :: struct {
		fake:   Fake, // first, so that run can read ctx as a Fake
		refuse: bool,
		closes: int,
		broken: bool, // the read fails
		path:   string,
		last:   Run_Status,
	}
	close_ops :: proc(d: ^Closer, input: posix.FD) -> Load_Ops {
		ops := Load_Ops {
			input  = input,
			stream = {ctx = d}, // lifetime: the caller's, for one load
			close = proc(ctx: rawptr, fd: posix.FD) -> bool {
				d := (^Closer)(ctx)
				d.closes += 1
				// The descriptor is released also when the close is reported as refused.
				return posix.close(fd) == .OK && !d.refuse
			},
		}
		if d.broken {
			ops.read = proc(_: rawptr, _: posix.FD, _: []u8) -> (int, posix.Errno) {return -1, .EIO}
		}
		return ops
	}
	dir, dir_err := os.make_directory_temp("", "noko-apple-load-*", context.temp_allocator)
	if dir_err != nil {
		testing.expect(t, false, "no directory")
		return
	}
	defer os.remove_all(dir)
	path, path_err := strings.concatenate({dir, "/body"}, context.temp_allocator)
	if path_err != nil || os.write_entire_file(path, "12345678") != nil {
		testing.expect(t, false, "no fixture")
		return
	}
	Row :: struct {
		name:           string,
		path:           string,
		limit:          int,
		refuse, broken: bool,
		status:         Run_Status,
		closes:         int,
	}
	for row in ([]Row {
		{"closed", path, 8, false, false, .Ok, 1},
		{"close refused", path, 8, true, false, .Failed, 1},
		{"read failed", path, 8, false, true, .Failed, 1},
		{"read failed, close refused", path, 8, true, true, .Failed, 1},
		{"too large, close refused", path, 7, true, false, .Too_Large, 1},
		{"not a regular file", dir, 8, false, false, .Failed, 1},
		{"not opened", "/nonexistent/body", 8, true, false, .Failed, 0},
	}) {
		d := Closer{refuse = row.refuse, broken = row.broken}
		out := make([dynamic]u8, context.temp_allocator)
		status := native_load_with(close_ops(&d, -1), row.path, row.limit, &out)
		testing.expectf(t, status == row.status && d.closes == row.closes, "%s: %v, %d closes", row.name, status, d.closes)
	}

	// Standard input is borrowed: it is not closed.
	ends: [2]posix.FD
	if posix.pipe(&ends) != .OK {
		testing.expect(t, false, "no pipe")
		return
	}
	testing.expect(t, posix.close(ends[1]) == .OK)
	d := Closer{refuse = true}
	out := make([dynamic]u8, context.temp_allocator)
	testing.expect_value(t, native_load_with(close_ops(&d, ends[0]), "-", 8, &out), Run_Status.Ok)
	testing.expect_value(t, d.closes, 0)
	testing.expect(t, posix.close(ends[0]) == .OK)

	// A refused close starts no process.
	d = {refuse = true, path = path}
	system := fake_system(&d.fake)
	system.ctx = &d // lifetime: d outlives the one run that borrows it.
	system.load = proc(ctx: rawptr, _: string, limit: int, out: ^[dynamic]u8) -> Run_Status {
		d := (^Closer)(ctx)
		d.fake.loads += 1
		d.last = native_load_with(close_ops(d, -1), d.path, limit, out)
		return d.last
	}
	line := strings.builder_make(context.temp_allocator)
	code := run(&system, {"notes", "create", "--folder", "F", "--name", "n", "--body-file", "body"}, &line)
	testing.expect_value(t, d.last, Run_Status.Failed)
	testing.expect_value(t, code, 2)
	testing.expect_value(t, strings.to_string(line), `{"ok":false,"code":"INVALID_ARGUMENT","message":"The body file cannot be read."}` + "\n")
	testing.expect_value(t, d.closes, 1)
	testing.expect_value(t, d.fake.calls, 0)
}

@(private = "file")
cleanup_ops :: proc(d: ^Setup_Double) -> Child_Ops {
	ops := setup_ops(d)
	ops.flags = nil // real flags: the script meets a closed pipe without a signal
	ops.reap_time = 20 * time.Millisecond
	ops.start = proc(ctx: rawptr, desc: os.Process_Desc) -> (os.Process, os.Error) {
		d := (^Setup_Double)(ctx)
		d.starts += 1
		if d.output != "" {os.write_string(desc.stdout, d.output)}
		return {}, nil
	}
	ops.wait = proc(ctx: rawptr, _: os.Process, timeout: time.Duration) -> (os.Process_State, os.Error) {
		d := (^Setup_Double)(ctx)
		d.waits += 1
		if timeout != 0 {d.unbounded += 1}
		if d.gone {return {}, os.Platform_Error(posix.Errno.ECHILD)}
		if d.waits > 500 {return {}, nil} // a runaway loop ends, and the row fails
		if d.kills > 0 && d.eintr > 0 {
			d.eintr -= 1
			return {}, os.Platform_Error(posix.Errno.EINTR)
		}
		if d.kills > 0 && d.ends_after_kill {return {}, nil}
		return {}, os.General_Error.Timeout
	}
	ops.kill = proc(ctx: rawptr, _: os.Process) -> os.Error {
		d := (^Setup_Double)(ctx)
		d.kills += 1
		return os.Platform_Error(posix.Errno.EPERM) if d.kill_refused else nil
	}
	return ops
}

// Every way the end of a child can go: each pipe end closed once, one start, no
// signal to a child that is gone and only bounded waits.
@(private = "file")
child_cleanup :: proc(t: ^testing.T) {
	Row :: struct {
		name:                                string,
		script, output:                      string,
		limits:                              Run_Limits,
		kill_refused, ends_after_kill, gone: bool,
		eintr:                               int,
		status:                              Run_Status,
		unreaped:                            bool,
		kills:                               int,
	}
	LATE :: Run_Limits{0, 16} // already past its deadline
	SMALL :: Run_Limits{time.Hour, 4}
	for row in ([]Row {
		{name = "killed", script = "1", limits = LATE, ends_after_kill = true, status = .Timeout, kills = 1},
		{name = "kill refused", script = "1", limits = LATE, kill_refused = true, status = .Timeout, unreaped = true, kills = 1},
		{name = "refused but ends", script = "1", limits = LATE, kill_refused = true, ends_after_kill = true, status = .Timeout, kills = 1},
		{name = "interrupted", script = "1", limits = LATE, ends_after_kill = true, eintr = 2, status = .Timeout, kills = 1},
		{name = "exhausted", script = "1", limits = LATE, status = .Timeout, unreaped = true, kills = 1},
		{name = "reaped before the kill", script = "1", limits = LATE, gone = true, status = .Timeout},
		{name = "too large", script = "1", output = "0123456789", limits = SMALL, ends_after_kill = true, status = .Too_Large, kills = 1},
		{name = "too large, unconfirmed", script = "1", output = "0123456789", limits = SMALL, status = .Too_Large, unreaped = true, kills = 1},
		{name = "reaped elsewhere", limits = {time.Hour, 16}, gone = true, status = .Failed},
	}) {
		d := Setup_Double {
			output          = row.output,
			kill_refused    = row.kill_refused,
			ends_after_kill = row.ends_after_kill,
			gone            = row.gone,
			eintr           = row.eintr,
		}
		n := Native{program = "/nonexistent"}
		out := make([dynamic]u8, context.temp_allocator)
		status, unreaped := native_run_with(&n, cleanup_ops(&d), row.script, row.limits, &out)
		testing.expectf(t, status == row.status && unreaped == row.unreaped, "%s: %v %v", row.name, status, unreaped)
		testing.expectf(t, d.kills == row.kills && d.starts == 1 && d.unbounded == 0, "%s: %d kills, %d starts", row.name, d.kills, d.starts)
		testing.expectf(t, d.waits <= 500, "%s: the wait did not end", row.name)
		testing.expect_value(t, d.acquired, 4)
		for i in 0 ..< d.acquired {testing.expectf(t, d.closes[i] == 1, "%s: end %d closed %d times", row.name, i, d.closes[i])}
		testing.expect_value(t, d.stray, 0)
	}

	short_output(t)

	// The exit that is not confirmed is reported beside the first failure.
	r, problem := parse_arguments({"notes", "delete", "--id", "n"}, NOW, context.temp_allocator)
	testing.expect_value(t, problem, "")
	r.runner = proc(ctx: rawptr, _: string, _: Run_Limits, _: ^[dynamic]u8) -> (Run_Status, bool) {
		(^Fake)(ctx).calls += 1
		return .Timeout, true
	}
	f := Fake{}
	system := fake_system(&f)
	out := strings.builder_make(context.temp_allocator)
	result := read(&system, &r, &out, context.temp_allocator)
	testing.expect_value(t, STATUS_ROWS[result.status].exit, 6)
	line := strings.builder_make(context.temp_allocator)
	render_failure(&line, result, true)
	testing.expect_value(t, strings.to_string(line), `{"ok":false,"code":"TIMEOUT","message":"` + MAYBE_AFTER_DIALOG + `","write_outcome":"unknown","process_exit":"unconfirmed"}` + "\n")
	testing.expect_value(t, f.calls, 1)
}

// The child of one run, and the allocator that the run is given: it refuses every
// growth from the moment the script exists, so that the first output fails.
@(private = "file")
Short_Run :: struct {
	child:  Setup_Double,
	memory: Flaky,
	native: Native,
	runs:   int,
}

@(private = "file")
short_run :: proc(ctx: rawptr, script: string, limits: Run_Limits, out: ^[dynamic]u8) -> (Run_Status, bool) {
	s := (^Short_Run)(ctx)
	s.runs += 1
	s.memory.fail_at = s.memory.calls + 1
	return native_run_with(&s.native, cleanup_ops(&s.child), script, limits, out)
}

// Running out of memory for the output does not hide a child that may still run.
@(private = "file")
short_output :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect_value(t, virtual.arena_init_growing(&arena), nil)
	defer virtual.arena_destroy(&arena)
	r, problem := parse_arguments({"notes", "delete", "--id", "n"}, NOW, context.temp_allocator)
	testing.expect_value(t, problem, "")

	PREFIX :: `{"ok":false,"code":"INTERNAL_ERROR","message":"` + MAYBE_CHANGED + `","write_outcome":"unknown`
	for row in ([]struct {
		ends: bool,
		line: string,
	}{{false, PREFIX + `","process_exit":"unconfirmed"}` + "\n"}, {true, PREFIX + "\"}\n"}}) {
		// lifetime: s outlives the one run that borrows it.
		s := Short_Run {
			child = {output = "0123456789", ends_after_kill = row.ends},
			memory = {virtual.arena_allocator(&arena), 0, max(int)},
			native = {program = "/nonexistent"},
		}
		system := System{probe = fake_probe, load = fake_load, ctx = &s, decode = fake_decode, now = NOW}
		r.runner = short_run
		out := strings.builder_make(context.temp_allocator)
		f := read(&system, &r, &out, {flaky_proc, &s.memory})
		testing.expectf(t, s.memory.calls >= s.memory.fail_at, "no growth was refused")
		testing.expect_value(t, f.status, Status.Memory)
		testing.expect_value(t, STATUS_ROWS[f.status].exit, 1)
		testing.expect(t, !f.untouched)
		testing.expect_value(t, f.unreaped, !row.ends)
		testing.expect_value(t, len(out.buf), 0)
		line := strings.builder_make(context.temp_allocator)
		render_failure(&line, f, true)
		testing.expect_value(t, strings.to_string(line), row.line)
		testing.expectf(t, s.runs == 1 && s.child.starts == 1 && s.child.kills == 1, "%d runs, %d starts, %d kills", s.runs, s.child.starts, s.child.kills)
		testing.expect(t, s.child.unbounded == 0 && s.child.waits <= 500)
		testing.expect_value(t, s.child.acquired, 4)
		for i in 0 ..< s.child.acquired {testing.expectf(t, s.child.closes[i] == 1, "end %d closed %d times", i, s.child.closes[i])}
		testing.expect_value(t, s.child.stray, 0)
	}
}
