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
import codexturn "../codexturn"
import policy "../agentpolicy"
import agentusage "../agentusage"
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

Run_Codex_Proc :: #type proc(
	ctx: rawptr,
	profile: codexturn.Profile,
	input: codexturn.Input,
	hooks: codexturn.Hooks,
	a: mem.Allocator,
) -> codexturn.Result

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
	// Codex route; nil selects codexturn.run directly (production host sets
	// it, tests inject a fake that counts entries).
	run_codex:         Run_Codex_Proc,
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

// --- Typed usage ledger (agentusage design, host contract) -----------------
// Single-turn private channel: run/serial/generation/route 1, step/wave/item
// zero. Allocated for every turn; released with the same allocator.

@(private)
ai_key :: proc "contextless" (p: agentusage.Provider, tr: agentusage.Transport) -> agentusage.Key {
	return agentusage.Key{run = 1, generation = 1, route_id = 1, serial = 1, provider = p, transport = tr}
}

@(private)
make_ai_ledger :: proc(a: mem.Allocator, p: agentusage.Provider, tr: agentusage.Transport) -> (^agentusage.Ledger, agentusage.Key) {
	key := ai_key(p, tr)
	l, err := new(agentusage.Ledger, a)
	if err != nil || l == nil {
		return nil, key
	}
	l^ = {}
	if agentusage.init(l, 1) != .Applied || agentusage.reserve(l, key) != .Applied {
		free(l, a)
		return nil, key
	}
	return l, key
}

@(private)
free_ai_ledger :: proc(l: ^agentusage.Ledger, a: mem.Allocator) {
	if l != nil {
		mem.zero_explicit(l, size_of(agentusage.Ledger))
		free(l, a)
	}
}

@(private)
ai_seal :: proc(l: ^agentusage.Ledger, key: agentusage.Key, disp: agentusage.Disposition, mode: agentusage.Final_Mode, u: agent.Usage) -> bool {
	st := agentusage.finish(l, key, agentusage.Receipt{sequence = 1, epoch = 1, disposition = disp, mode = mode, usage = u})
	return st == .Applied || st == .Duplicate
}

// --- Codex branch (codexturn design.md) -------------------------------------
// Distinct checked branch before any Claude authorization. Exactly one
// codexturn.run entry, no retry, usage line before final output, fixed
// `noko: ai run: CODE` diagnostic.

@(private)
cx_report :: proc(host: Host, code: codexturn.Code) -> int {
	buf: [128]u8
	n := copy(buf[:], "noko: ai run: ")
	n += copy(buf[n:], codexturn.code_text(code))
	buf[n] = '\n'
	_ = host.write(host.ctx, .Err, string(buf[:n + 1]))
	return codexturn.code_exit(code)
}

@(private)
cx_cancelled :: proc(ctx: rawptr) -> bool {
	h := (^Host)(ctx)
	return h.cancel.requested != nil && h.cancel.requested(h.cancel.ctx)
}

@(private)
cx_now :: proc(ctx: rawptr) -> u64 {
	h := (^Host)(ctx)
	return h.now_ms(h.ctx)
}

execute_codex :: proc(d: Decision, host_in: Host, a: mem.Allocator) -> int {
	host := host_in
	req := d.request
	if !host.arm(host.ctx) {
		host.disarm(host.ctx)
		return cx_report(host, .Internal)
	}
	t0 := host.now_ms(host.ctx)
	// Static+filesystem authority BEFORE any stdin check/read (design.md
	// failure order item 1): a denied profile with oversized stdin must
	// report denied, not prompt_too_large.
	profile := codexturn.Profile {
		executable         = req.executable,
		cwd                = req.working_dir,
		home               = req.home,
		codex_home         = req.codex_home,
		model              = req.model,
		consent            = req.consent == .Granted,
		restricted_profile = req.restricted,
	}
	mode: policy.Output_Mode = .Approved if req.approved else .Text
	if pre := codexturn.preflight(profile, mode, codexturn.MAX_RESULT_BYTES_AI); pre != .None {
		host.disarm(host.ctx)
		return cx_report(host, pre)
	}
	prompt := req.prompt
	stdin_data: []u8
	if req.source == .Stdin {
		if host.stdin_is_terminal(host.ctx) {
			host.disarm(host.ctx)
			return cx_report(host, .Io)
		}
		data, err := make([]u8, codexturn.MAX_PROMPT_BYTES + 1, a)
		if err != nil {
			host.disarm(host.ctx)
			return cx_report(host, .Out_Of_Memory)
		}
		stdin_data = data
		n := 0
		status: codexturn.Code = .None
		loop: for {
			if cancel_requested(host) {
				status = .Cancelled
				break loop
			}
			now := host.now_ms(host.ctx)
			if now < t0 {
				status = .Timeout
				break loop
			}
			if now - t0 >= req.deadline_ms {
				status = .Timeout
				break loop
			}
			got, st := host.read_stdin(host.ctx, data[n:], STDIN_SLICE_MS)
			switch st {
			case .Data:
				if got < 0 || got > len(data) - n {
					status = .Io
					break loop
				}
				n += got
				if n > codexturn.MAX_PROMPT_BYTES {
					status = .Prompt_Too_Large
					break loop
				}
			case .Again:
			case .Eof:
				break loop
			case .Failed:
				status = .Io
				break loop
			}
		}
		if status != .None {
			mem.zero_explicit(raw_data(data), len(data))
			delete(data, a)
			host.disarm(host.ctx)
			return cx_report(host, status)
		}
		prompt = string(data[:n])
	}
	now := host.now_ms(host.ctx)
	if now < t0 || now - t0 >= req.deadline_ms {
		if stdin_data != nil {
			mem.zero_explicit(raw_data(stdin_data), len(stdin_data))
			delete(stdin_data, a)
		}
		host.disarm(host.ctx)
		return cx_report(host, .Timeout)
	}
	remaining := req.deadline_ms - (now - t0)
	input := codexturn.Input {
		ticket       = codexturn.ai_ticket(),
		prompt       = prompt,
		mode         = mode,
		result_cap   = codexturn.MAX_RESULT_BYTES_AI,
		remaining_ms = remaining,
	}
	// Reserve the usage row before launch (agentusage design). A failed
	// reservation under --usage never launches: no unaccounted turn.
	ledger: ^agentusage.Ledger
	lkey := ai_key(.Codex, .Codex_App_Server)
	{
		ledger, lkey = make_ai_ledger(a, .Codex, .Codex_App_Server)
		if ledger == nil {
			if stdin_data != nil {
				mem.zero_explicit(raw_data(stdin_data), len(stdin_data))
				delete(stdin_data, a)
			}
			host.disarm(host.ctx)
			return cx_report(host, .Out_Of_Memory)
		}
	}
	defer free_ai_ledger(ledger, a)
	hooks := codexturn.Hooks{ctx = &host, cancelled = cx_cancelled, now_ms = cx_now}
	res: codexturn.Result
	if host.run_codex != nil {
		res = host.run_codex(host.ctx, profile, input, hooks, a)
	} else {
		res = codexturn.run(profile, input, hooks, a)
	}
	defer codexturn.release(&res)
	if stdin_data != nil {
		mem.zero_explicit(raw_data(stdin_data), len(stdin_data))
		delete(stdin_data, a)
		stdin_data = nil
	}
	// Seal after final cancellation and verification, before any output.
	// A seal refusal on an otherwise verified turn withholds the output
	// as Unverified below (render cannot succeed on an open row).
	host.disarm(host.ctx)
	// Late cancel withholds a completion (mirror Claude R1).
	if res.code == .None && cancel_requested(host) {
		res.code = .Cancelled
	}
	if ledger != nil {
		sealed := false
		#partial switch res.code {
		case .None:      sealed = ai_seal(ledger, lkey, .Success, .Replace, res.usage)
		case .Cancelled: sealed = ai_seal(ledger, lkey, .Cancelled, .Discard, agent.Usage{})
		case .Timeout:   sealed = ai_seal(ledger, lkey, .Timed_Out, .Discard, agent.Usage{})
		case .Ambiguous: sealed = ai_seal(ledger, lkey, .Unknown, .Discard, agent.Usage{})
		case:
			sealed = ai_seal(ledger, lkey, .Failed, .Discard, agent.Usage{})
		}
		if !sealed && res.code == .None {
			_ = ai_seal(ledger, lkey, .Unknown, .Discard, agent.Usage{})
			res.code = .Unverified
		}
	}
	if res.code != .None {
		return cx_report(host, res.code)
	}
	if req.usage {
		ubuf: [512]u8
		line, st := agentusage.render(ubuf[:], ledger, 1)
		if st != .Applied {
			return cx_report(host, .Unverified)
		}
		if !host.write(host.ctx, .Err, line) || !host.write(host.ctx, .Err, "\n") {
			// Best-effort stderr: usage writes never alter settlement.
		}
	}
	if req.approved {
		line := "{\"approved\":false}\n"
		if res.approved {
			line = "{\"approved\":true}\n"
		}
		if !host.write(host.ctx, .Out, line) {
			return cx_report(host, .Write_Failed)
		}
	} else {
		if !host.write(host.ctx, .Out, res.text) || !host.write(host.ctx, .Out, "\n") {
			return cx_report(host, .Write_Failed)
		}
	}
	return 0
}

execute :: proc(args: []string, host: Host, a: mem.Allocator) -> int {
	items: [CODEX_RUN_ITEMS]cliargs.Item
	d0 := decide(args, items[:])
	if d0.kind == .Codex_Help {
		if !host.write(host.ctx, .Out, CODEX_HELP_TEXT) {
			return cx_report(host, .Write_Failed)
		}
		return 0
	}
	if d0.kind == .Codex_Run {
		return execute_codex(d0, host, a)
	}
	if d0.codex && d0.kind == .Usage {
		return cx_report(host, .Usage)
	}
	m := machine_init()
	d := d0
	_ = machine_decide(&m, d)

	stdin_data: []u8
	outcome: adapter.Step_Outcome
	detail: Detail
	acct: ^agentusage.Ledger
	acct_key := ai_key(.Claude_Code, .Claude_Stream)
	acct_failed := false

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
				// Reserve the usage row before dispatch (agentusage
				// design): a failed reservation under --usage fails
				// the machine before any launch, like stdin OOM.
				{
					acct, acct_key = make_ai_ledger(a, .Claude_Code, .Claude_Stream)
					if acct == nil {
						_ = machine_fail(&m)
					}
				}
				now := host.now_ms(host.ctx)
				elapsed: u64 = 0
				if now > t0 {
					elapsed = now - t0
				}
				limit: u64
				go := false
				if m.phase == .Ready {
					limit, go = machine_dispatch(&m, cancel_requested(host), d.request.deadline_ms, elapsed)
				}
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
					view := view_of(outcome)
					// Seal after final cancellation and verification,
					// before writing the answer. An accounting failure
					// on a verified turn rewrites the view so the
					// machine withholds output as Unverified.
					verified := classify(view) == .Completed && !late
					if acct != nil {
						sealed := false
						if verified {
							sealed = ai_seal(acct, acct_key, .Success, .Replace, outcome.usage)
						} else if late {
							sealed = ai_seal(acct, acct_key, .Cancelled, .Discard, agent.Usage{})
						} else if outcome.unknown_outcome {
							sealed = ai_seal(acct, acct_key, .Unknown, .Discard, agent.Usage{})
						} else if classify(view) == .Timed_Out {
							sealed = ai_seal(acct, acct_key, .Timed_Out, .Discard, agent.Usage{})
						} else {
							sealed = ai_seal(acct, acct_key, .Failed, .Discard, agent.Usage{})
						}
						if !sealed && verified {
							_ = ai_seal(acct, acct_key, .Unknown, .Discard, agent.Usage{})
							acct_failed = true
						}
					}
					if acct_failed && verified {
						view.evidence_all = false
					}
					_ = machine_outcome(&m, view, late)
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
		if d.request.usage && acct != nil {
			ubuf: [512]u8
			if line, st := agentusage.render(ubuf[:], acct, 1); st == .Applied {
				// Best-effort stderr: stop usage writes on failure,
				// never repeat a row or alter settlement.
				if host.write(host.ctx, .Err, line) {
					_ = host.write(host.ctx, .Err, "\n")
				}
			}
		}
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
	free_ai_ledger(acct, a)

	code, done := machine_exit(&m)
	if !done {
		return 1
	}
	return code
}
