package flowrun

// The effect sequence of `noko workflow run`. Everything that touches the
// outside goes through Cli_Host, so package tests inject read, signal, write
// and worker failures without a process. Order, as in design.md:
//   usage -> read once -> scan and compile the whole plan -> release the input
//   -> authority check -> arm signals -> run -> disarm -> report.
// No file is opened for --help or a syntax error, and no worker starts before
// the whole plan and the caller's authority have been accepted.

import "core:mem"

Stream :: enum u8 {
	Out,
	Err,
}

Snapshot_Status :: enum u8 {
	Ok,
	Io,
	Limit,
	Out_Of_Memory,
}

// `bytes` is the input. `backing` is the exact allocation to release.
Snapshot :: struct {
	status:  Snapshot_Status,
	bytes:   []u8,
	backing: []u8,
}

Cli_Host :: struct {
	ctx:      rawptr,
	snapshot: proc(ctx: rawptr, path: string, a: mem.Allocator) -> Snapshot,
	write:    proc(ctx: rawptr, stream: Stream, data: string) -> bool, // all bytes or false
	arm:      proc(ctx: rawptr) -> bool, // install signal handlers
	disarm:   proc(ctx: rawptr), // restore dispositions; idempotent
	run:      Host,
}

PREFIX :: "noko: workflow run: "

@(private)
report :: proc(h: Cli_Host, code: Code) -> bool {
	buf: [64]u8
	n := copy(buf[:], PREFIX)
	n += copy(buf[n:], code_text(code))
	buf[n] = '\n'
	return h.write(h.ctx, .Err, string(buf[:n + 1]))
}

@(private)
report_access :: proc(h: Cli_Host, r: Access_Refusal) {
	buf: [512]u8
	n := copy(buf[:], PREFIX)
	text := access_refusal_text(buf[n:len(buf) - 1], r)
	if text == "" {
		_ = report(h, .Access_Unsupported)
		return
	}
	n += len(text)
	buf[n] = '\n'
	_ = h.write(h.ctx, .Err, string(buf[:n + 1]))
}

// Returns the process exit code. Reporting never changes the decision.
execute :: proc(args: []string, h: Cli_Host, a: mem.Allocator) -> int {
	req, code := decide(args)
	if code != .None {
		_ = report(h, code)
		return exit_code(code)
	}
	if req.help {
		if !h.write(h.ctx, .Out, HELP_TEXT) {
			_ = report(h, .Write_Failed)
			return exit_code(.Write_Failed)
		}
		return 0
	}

	snap := h.snapshot(h.ctx, req.path, a)
	switch snap.status {
	case .Ok:
	case .Io:
		code = .Io
	case .Limit:
		code = .Limit
	case .Out_Of_Memory:
		code = .Out_Of_Memory
	}
	if code != .None {
		_ = report(h, code)
		return exit_code(code)
	}
	plan, pcode := plan_compile(snap.bytes, a)
	// The input is released immediately after compile, on every path.
	if snap.backing != nil {
		mem.zero_explicit(raw_data(snap.backing), len(snap.backing))
		delete(snap.backing, a)
	}
	if pcode != .None {
		_ = report(h, pcode)
		return exit_code(pcode)
	}

	res: Run_Result
	refusal: Access_Refusal
	if req.has_grant {
		refusal = grant_access_check(plan, &req.grant)
	}
	if plan.agents > 0 && !req.has_grant {
		// Missing authority is decided before any signal or worker exists.
		code = .Denied
	} else if refusal.refused {
		// Reported while the plan still owns the node ID.
		code = .Access_Unsupported
		report_access(h, refusal)
		plan_release(&plan)
		return exit_code(code)
	} else if !h.arm(h.ctx) {
		code = .Io
	} else {
		gp: ^Grant
		if req.has_grant {
			gp = &req.grant
		}
		cfg := Run_Config {
			run_id      = 1,
			max_steps   = req.max_steps,
			deadline_ms = req.deadline_ms,
			grant       = gp,
		}
		res = run(plan, cfg, h.run, a)
		h.disarm(h.ctx)
		code = res.code
	}
	plan_release(&plan)

	if code != .None {
		run_result_release(&res)
		_ = report(h, code)
		return exit_code(code)
	}
	out := string(result_bytes(&res))
	ok := h.write(h.ctx, .Out, out) && h.write(h.ctx, .Out, "\n")
	run_result_release(&res)
	if !ok {
		_ = report(h, .Write_Failed)
		return exit_code(.Write_Failed)
	}
	return 0
}
