#+build darwin
#+test
// The child's pipes and flags, each refused in turn, and its cleanup. Called
// from change_memory, so that the package keeps its registrations. No process is
// started.
package connector_apple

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
	stream_cases(t)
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
