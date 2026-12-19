package flowrun

// The effect sequence of `noko workflow run`. Everything that touches the
// outside goes through Cli_Host, so package tests inject read, signal, write
// and worker failures without a process. Order, as in design.md:
//   usage -> read once -> scan and compile the whole plan -> release the input
//   -> authority check -> arm signals -> run -> disarm -> report.
// No file is opened for --help or a syntax error, and no worker starts before
// the whole plan and the caller's authority have been accepted.

import "core:mem"
import codexturn "../codexturn"
import agentusage "../agentusage"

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

// Returns the process exit code. Reporting never changes the decision.
execute :: proc(args: []string, h: Cli_Host, a: mem.Allocator) -> int {
	req, code := decide(args)
	if code != .None {
		_ = report(h, code)
		return exit_code(code)
	}
	if req.help {
		help_text := CODEX_HELP_TEXT if req.codex_help else HELP_TEXT
		if !h.write(h.ctx, .Out, help_text) {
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
	cx_profile: codexturn.Profile
	if plan.agents > 0 && !req.has_grant && !req.codex {
		// Missing authority is decided before any signal or worker exists.
		code = .Denied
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
		if req.codex {
			cx_profile = codexturn.Profile {
				executable         = req.codex_exe,
				cwd                = req.grant.working_dir,
				home               = req.grant.home,
				codex_home         = req.codex_home,
				model              = req.codex_model,
				consent            = true,
				restricted_profile = true,
			}
			cfg.codex = &cx_profile
			cfg.grant = nil
		}
		res = run(plan, cfg, h.run, a)
		h.disarm(h.ctx)
		code = res.code
	}
	plan_release(&plan)

	// One usage line per sealed success, in issue order, before
	// output/diagnostic (both routes; best-effort stderr, never repeated).
	if req.usage_flag {
		for serial in u32(1) ..= res.acct_max_serial {
			ubuf: [512]u8
			line, st := agentusage.render(ubuf[:], &res.acct, serial)
			if st == .Applied {
				if !h.write(h.ctx, .Err, line) || !h.write(h.ctx, .Err, "\n") {
					break
				}
			}
		}
	}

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
