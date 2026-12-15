package aicli

// The effect shell (design section 6). `execute` is the only effect sequence
// and every branch is taken on the return value of a machine procedure. It is
// written against `Host`, so package tests drive it without a process.
//
// Authority: `adapter.authorize` and `Host.run` are called at exactly one
// place, the `go` branch of `machine_dispatch`. The Authorization is a stack
// value passed once by pointer and never copied.
//
// Allocation: at most one buffer of MAX_PROMPT_BYTES + 1 bytes, in stdin mode,
// from `a`. It is zeroed and freed before `execute` returns. The result text
// is owned through `a` and released with adapter.free_step_outcome.

import "core:mem"
import "../adapter"
import "../cliargs"
import agent "../../vendor/miko/agent"

Stream :: enum u8 {
	Out,
	Err,
}

Read_Status :: enum u8 {
	Data,
	Again,
	Eof,
	Failed,
}

Run_Proc :: #type proc(
	ctx: rawptr,
	step: adapter.Step,
	auth: ^adapter.Authorization,
	launch: adapter.Launch,
	limits: adapter.Limits,
	cancel: agent.Cancel,
	a: mem.Allocator,
) -> adapter.Step_Outcome

Host :: struct {
	ctx:               rawptr,
	arm:               proc(ctx: rawptr) -> bool, // install signal handlers
	disarm:            proc(ctx: rawptr), // restore default dispositions; idempotent
	cancel:            agent.Cancel, // reads the signal flag
	now_ms:            proc(ctx: rawptr) -> u64, // monotonic
	stdin_is_terminal: proc(ctx: rawptr) -> bool,
	read_stdin:        proc(ctx: rawptr, buf: []u8, wait_ms: u64) -> (n: int, status: Read_Status),
	write:             proc(ctx: rawptr, stream: Stream, data: string) -> bool, // all bytes or false
	run:               Run_Proc,
}

@(private)
identity :: proc "contextless" () -> adapter.Step_Identity {
	return adapter.Step_Identity{
		workflow_execution_id = "noko-ai-run",
		step_id               = "run",
		node_id               = "cli",
		execution_index       = 1,
	}
}

@(private)
cancel_requested :: proc(host: Host) -> bool {
	return host.cancel.requested != nil && host.cancel.requested(host.cancel.ctx)
}

@(private)
Stdin_Result :: struct {
	data:         []u8, // owned; nil when nothing was allocated
	n:            int,
	status:       Stdin_Status,
	alloc_failed: bool,
}

// Section 6, stdin stage. Per pass: cancel poll, then the deadline, then one
// read of at most STDIN_SLICE_MS. The rest of an oversized stdin is not drained.
@(private)
read_prompt :: proc(host: Host, a: mem.Allocator, budget_ms, t0: u64) -> Stdin_Result {
	if host.stdin_is_terminal(host.ctx) {
		return Stdin_Result{status = .Terminal}
	}
	data, err := make([]u8, MAX_PROMPT_BYTES + 1, a)
	if err != nil {
		return Stdin_Result{alloc_failed = true}
	}
	res := Stdin_Result{data = data}
	loop: for {
		if cancel_requested(host) {
			res.status = .Cancelled
			break loop
		}
		now := host.now_ms(host.ctx)
		elapsed: u64 = 0
		if now > t0 {
			elapsed = now - t0
		}
		if _, within := remaining_ms(budget_ms, elapsed); !within {
			res.status = .Timed_Out
			break loop
		}
		got, st := host.read_stdin(host.ctx, data[res.n:], STDIN_SLICE_MS)
		switch st {
		case .Data:
			if got < 0 || got > len(data) - res.n {
				res.status = .Failed
				break loop
			}
			res.n += got
			if res.n > MAX_PROMPT_BYTES {
				res.status = .Too_Large
				break loop
			}
		case .Again:
		case .Eof:
			res.status = .Ok
			break loop
		case .Failed:
			res.status = .Failed
			break loop
		}
	}
	return res
}

execute :: proc(args: []string, host: Host, a: mem.Allocator) -> int {
	m := machine_init()
	items: [RUN_ITEMS]cliargs.Item
	d := decide(args, items[:])
	_ = machine_decide(&m, d)

	stdin_data: []u8
	outcome: adapter.Step_Outcome
	detail: Detail

	if m.phase == .Need_Stdin || m.phase == .Ready {
		if !host.arm(host.ctx) {
			_ = machine_fail(&m)
		} else {
			t0 := host.now_ms(host.ctx)
			prompt := d.request.prompt
			if m.phase == .Need_Stdin {
				got := read_prompt(host, a, d.request.deadline_ms, t0)
				stdin_data = got.data
				if got.alloc_failed {
					_ = machine_fail(&m)
				} else {
					_ = machine_stdin(&m, got.status, u64(got.n))
					if m.phase == .Ready {
						prompt = string(stdin_data[:got.n])
					}
				}
			}
			if m.phase == .Ready {
				now := host.now_ms(host.ctx)
				elapsed: u64 = 0
				if now > t0 {
					elapsed = now - t0
				}
				limit, go := machine_dispatch(&m, cancel_requested(host), d.request.deadline_ms, elapsed)
				if go {
					auth := adapter.authorize(identity(), .Claude_Code, .Deny_All)
					step := adapter.Step {
						identity   = identity(),
						route      = .Claude_Code,
						permission = .Deny_All,
						model      = d.request.model,
						prompt     = prompt,
						tools      = .NoTools,
					}
					env := [2]agent.Env_Entry{{"HOME", d.request.home}, {"PATH", CHILD_PATH}}
					launch := adapter.Launch {
						executable  = d.request.executable,
						working_dir = d.request.working_dir,
						env         = env[:],
					}
					outcome = host.run(host.ctx, step, &auth, launch, adapter.Limits{deadline_ms = limit}, host.cancel, a)
					// R1: disarm first, then read the flag once.
					host.disarm(host.ctx)
					late := cancel_requested(host)
					detail = Detail {
						kind            = outcome.miko_kind,
						code            = outcome.code,
						unknown_outcome = outcome.unknown_outcome,
						retry_safe      = outcome.retry_safe,
					}
					_ = machine_outcome(&m, view_of(outcome), late)
				}
			}
		}
		host.disarm(host.ctx)
	}

	// Report. Nothing was written before the decision became final.
	stdout_ok := true
	switch m.stdout {
	case .None:
	case .Help:
		stdout_ok = host.write(host.ctx, .Out, HELP_TEXT)
	case .Version:
		vbuf: [128]u8
		stdout_ok = host.write(host.ctx, .Out, render_version(vbuf[:]))
	case .Result:
		stdout_ok = host.write(host.ctx, .Out, outcome.result_text) && host.write(host.ctx, .Out, "\n")
	}
	_ = machine_written(&m, stdout_ok)

	if exit_code(m.stop) != 0 {
		dbuf: [512]u8
		if argv_stop(m.stop) {
			_ = host.write(host.ctx, .Err, render_usage(dbuf[:], m.stop, d.diag, d.offset))
		} else {
			_ = host.write(host.ctx, .Err, render_error(dbuf[:], m.stop, m.reason))
			// Design 7.2: after dispatch, a failing run carries the detail line.
			// Unverified is always a post-dispatch stop, even with reason None.
			if m.launches > 0 && (m.reason != .None || m.stop == .Unverified) {
				_ = host.write(host.ctx, .Err, render_detail(dbuf[:], m.reason, detail))
			}
		}
	}

	if stdin_data != nil {
		_ = mem.zero_explicit(raw_data(stdin_data), len(stdin_data))
		delete(stdin_data, a)
	}
	adapter.free_step_outcome(&outcome, a)

	code, done := machine_exit(&m)
	if !done {
		return 1
	}
	return code
}
