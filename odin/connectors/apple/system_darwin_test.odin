#+build darwin
#+test
// The child's pipes and flags, each refused in turn. Called from change_memory, so
// that the package keeps its registrations. No process is started.
package connector_apple

import "core:os"
import "core:sys/posix"
import "core:testing"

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
		status := native_run_with(&n, setup_ops(&d), "1", {1, 16}, &out)
		testing.expectf(t, status == row.status, "pipe %d, %v: %v", row.fail_pipe, row.fail_step, status)
		testing.expect_value(t, d.starts, row.starts)
		testing.expect_value(t, d.acquired, row.acquired)
		for i in 0 ..< d.acquired {testing.expectf(t, d.closes[i] == 1, "end %d closed %d times", i, d.closes[i])}
		testing.expect_value(t, d.stray, 0)
	}
}
