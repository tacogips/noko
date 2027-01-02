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
import "core:fmt"
import "../adapter"
import "../agentusage"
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

// One HTTP provider turn. The host builds the sealed grant from the command's
// independent grant fields, never from the prompt. The prompt is borrowed.
Http_Run_Proc :: #type proc(
	ctx: rawptr,
	req: Request,
	prompt: string,
	limits: adapter.Limits,
	cancel: agent.Cancel,
	a: mem.Allocator,
) -> (adapter.Step_Outcome, Http_Facts)

Host :: struct {
	ctx:               rawptr,
	arm:               proc(ctx: rawptr) -> bool, // install signal handlers
	disarm:            proc(ctx: rawptr), // restore default dispositions; idempotent
	cancel:            agent.Cancel, // reads the signal flag
	now_ms:            proc(ctx: rawptr) -> u64, // monotonic
	stdin_is_terminal: proc(ctx: rawptr) -> bool,
	read_stdin:        proc(ctx: rawptr, buf: []u8, deadline_ms: u64) -> (n: int, status: Read_Status),
	write:             proc(ctx: rawptr, stream: Stream, data: string) -> bool, // all bytes or false
	publish:           proc(ctx: rawptr, data: string) -> (int, bool),
	run:               Run_Proc,
	validate_codex:    proc(executable, workdir, home: string) -> bool,
	partial_progress: proc(ctx: rawptr) -> bool,
	// Local protocol routes: the filesystem must be what the launcher grant
	// names. Inspects only. A nil proc refuses every protocol run.
	validate_protocol: proc(executable, workdir, scratch_root: string) -> bool,
	// Standalone Cursor route: launcher reviewed and the three directories empty
	// and private. Inspects only. A nil proc refuses every Cursor run.
	validate_cursor: proc(executable, workdir, home, tmp_dir: string) -> bool,
	// HTTP provider routes: classify the binding before the prompt is read. A nil
	// proc refuses every HTTP run, as does a nil run_http.
	validate_http: proc(ctx: rawptr, req: Request) -> Http_Check,
	run_http:      Http_Run_Proc,
	decision_io:   Decision_IO,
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
// Compute the poll slice from the original command cutoff after fd setup.
@(private)
stdin_poll_wait :: proc(deadline_ms, now: u64) -> (u64, bool) {
	if now >= deadline_ms { return 0, false }
	return min(STDIN_SLICE_MS, deadline_ms - now), true
}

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
		_, within := remaining_ms(budget_ms, elapsed)
		if !within {
			res.status = .Timed_Out
			break loop
		}
		deadline := t0 + min(budget_ms, max(u64) - t0)
		got, st := host.read_stdin(host.ctx, data[res.n:], deadline)
		// A read can finish after the cutoff, including when it returns EOF.
		if cancel_requested(host) {
			res.status = .Cancelled
			break loop
		}
		if host.now_ms(host.ctx) >= deadline {
			res.status = .Timed_Out
			break loop
		}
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

// Explicit mapping of the admitted AI routes. Antigravity is library only.
// On failure the vendor is meaningless.
@(private)
route_vendor :: proc(route: adapter.Route) -> (agent.Vendor, bool) {
	switch route {
	case .Claude_Code:  return .ClaudeCode, true
	case .Codex:        return .Codex, true
	case .Pi_Rpc:       return .PiRpc, true
	case .Cursor_Acp:   return .CursorAcp, true
	case .Kiro_Acp:     return .KiroAcp, true
	case .OpenCode_Acp: return .OpenCodeAcp, true
	case .Muse_Acp:     return .MuseAcp, true
	case .Cursor:       return .Cursor, true
	case .Cursor_Api:   return .CursorApi, true
	case .OpenAi:       return .OpenAi, true
	case .Anthropic:    return .Anthropic, true
	case .Gemini:       return .Gemini, true
	case .OpenRouter:   return .OpenRouter, true
	case .Unspecified, .Antigravity:
	}
	return {}, false
}

// A settlement accepts only the first delivery of a dispatched outcome.
settle :: proc(m: ^Machine, ledger: ^agentusage.Ledger, route: adapter.Route, usage: bool, outcome: adapter.Step_Outcome, late: bool, buf: []u8) -> string {
	if m.phase != .Running || m.launches != 1 { return "" }
	_ = machine_outcome(m, view_of(outcome), late)
	if m.stop != .Completed { return "" }
	// Every route settles through the one ledger, with or without --usage. The
	// route ordinal is the fixed nonzero route ID of its binding.
	vendor, admitted := route_vendor(route)
	key, bound := agentusage.bind(vendor, 1, u64(route), {serial = 1})
	if !admitted || !bound || agentusage.init(ledger, 1) != .Applied || agentusage.settle_success(ledger, key, outcome.usage) != .Applied {
		m.stop = .Unverified
		m.stdout = .None
		return ""
	}
	if usage {
		if len(buf) < USAGE_BUF_LEN { m.stop = .Unverified; m.stdout = .None; return "" }
		line, status := agentusage.render(usage_payload(buf), ledger, 1)
		if status != .Applied { m.stop = .Unverified; m.stdout = .None; return "" }
		return usage_framed(buf, line)
	}
	return ""
}

// Usage line framing: byte 0 is reserved for usage_report's leading newline,
// the line occupies USAGE_LINE_MAX bytes after it, then one trailing newline.
USAGE_LINE_MAX :: 512
USAGE_BUF_LEN  :: USAGE_LINE_MAX + 2

usage_payload :: proc(buf: []u8) -> []u8 {
	return buf[1:1+USAGE_LINE_MAX]
}

usage_framed :: proc(buf: []u8, line: string) -> string {
	buf[1+len(line)] = '\n'
	return string(buf[1:2+len(line)])
}

usage_report :: proc(host: Host, m: ^Machine, line: string, usage_buf: []u8) {
	if m.phase != .Report || m.usage_report_started || line == "" { return }
	m.usage_report_started = true
	usage_line := line
	if usage_line != "" {
		if host.partial_progress != nil && host.partial_progress(host.ctx) {
			usage_buf[0] = '\n'
			usage_line = string(usage_buf[:len(usage_line)+1])
		}
		_ = host.write(host.ctx, .Err, usage_line)
	}
}

answer_report :: proc(host: Host, m: ^Machine, route: adapter.Route, outcome: adapter.Step_Outcome) -> string {
	if m.phase != .Report || m.publication_started { return "skipped" }
	m.publication_started = true
	stdout_ok := true
	publication := "skipped"
	switch m.stdout {
	case .None:
	case .Help:
		stdout_ok = host.write(host.ctx, .Out, HELP_TEXT)
	case .Version:
		vbuf: [128]u8
		stdout_ok = host.write(host.ctx, .Out, render_version(vbuf[:]))
	case .Result:
		if (route == .Codex || route == .Cursor) && host.publish != nil {
			accepted, ok := host.publish(host.ctx, outcome.result_text)
			stdout_ok = ok
			publication = "complete" if ok else ("partial" if accepted > 0 else "failed")
		} else {
			stdout_ok = host.write(host.ctx, .Out, outcome.result_text) && host.write(host.ctx, .Out, "\n")
		}
	}
	_ = machine_written(m, stdout_ok)

	return publication
}

execute :: proc(args: []string, host: Host, a: mem.Allocator) -> int {
	if len(args) >= 2 && args[0] == "ai" {
		switch args[1] {
		case "decide": return execute_decision(args[2:], host, a)
		case "decide-public": return execute_decision(args[2:], host, a, .Public)
		}
	}
	m := machine_init()
	items: [RUN_ITEMS]cliargs.Item
	d := decide(args, items[:])
	_ = machine_decide(&m, d)

	stdin_data: []u8
	outcome: adapter.Step_Outcome
	detail: Detail
	ledger: agentusage.Ledger
	usage_buf: [USAGE_BUF_LEN]u8
	usage_line: string
	armed := false
	protocol := adapter.is_protocol_route(d.request.route)
	protocol_auth: adapter.Authorization
	protocol_ok: bool
	cursor := d.request.route == .Cursor
	cursor_auth: adapter.Authorization
	cursor_ok: bool
	http := adapter.is_http_route(d.request.route)
	http_facts: Http_Facts

	// An HTTP binding is classified before stdin is read, a descriptor is read
	// or anything is armed, so a denied endpoint costs no input and no effect.
	if http && (m.phase == .Need_Stdin || m.phase == .Ready) {
		check := Http_Check.Invalid
		if host.validate_http != nil && host.run_http != nil {
			check = host.validate_http(host.ctx, d.request)
		}
		if check != .Ok {
			_ = machine_http_refused(&m, check)
		}
	}

	// The grant must match the filesystem before stdin is read or anything is
	// armed, so a mismatched launcher costs no input and no resource.
	if protocol && (m.phase == .Need_Stdin || m.phase == .Ready) {
		if host.validate_protocol == nil || !host.validate_protocol(d.request.executable, d.request.working_dir, d.request.scratch_root) {
			_ = machine_host_invalid(&m)
		}
	}
	if cursor && (m.phase == .Need_Stdin || m.phase == .Ready) {
		if host.validate_cursor == nil || !host.validate_cursor(d.request.executable, d.request.working_dir, d.request.home, d.request.tmp_dir) {
			_ = machine_host_invalid(&m)
		}
	}

	if m.phase == .Need_Stdin || m.phase == .Ready {
		armed = true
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
				if d.request.route == .Codex && (!adapter.prompt_valid(prompt, "") || (host.validate_codex != nil && !host.validate_codex(d.request.executable, d.request.working_dir, d.request.home))) {
					host.disarm(host.ctx)
					if stdin_data != nil {
						_ = mem.zero_explicit(raw_data(stdin_data), len(stdin_data))
						delete(stdin_data, a)
					}
					_ = host.write(host.ctx, .Err, "noko: invalid Codex input\n")
					return 2
				}
				if protocol {
					// Identity is checked again right before launch, then the grant
					// is frozen into owned copies that outlive every later step.
					if !host.validate_protocol(d.request.executable, d.request.working_dir, d.request.scratch_root) {
						_ = machine_host_invalid(&m)
					} else {
						protocol_auth, protocol_ok = adapter.authorize_protocol(
							identity(), d.request.route, d.request.executable, d.request.working_dir,
							d.request.scratch_root, d.request.model, a,
						)
						if !protocol_ok {
							_ = machine_fail(&m)
						}
					}
				}
			}
			if cursor && m.phase == .Ready {
				// Identity is checked again after stdin, then the grant is frozen into
				// owned copies that outlive every later step.
				if host.validate_cursor == nil || !host.validate_cursor(d.request.executable, d.request.working_dir, d.request.home, d.request.tmp_dir) {
					_ = machine_host_invalid(&m)
				} else {
					cursor_auth, cursor_ok = adapter.authorize_cursor(
						identity(), d.request.executable, d.request.working_dir, d.request.home,
						d.request.tmp_dir, d.request.model, a,
					)
					if !cursor_ok {
						_ = machine_fail(&m)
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
					if http {
						// One sealed turn: the host copies the grant, binds the one
						// destination and returns a settled outcome. No local launch.
						hl := adapter.Limits {
							deadline_ms          = limit,
							absolute_deadline_ms = t0 + min(d.request.deadline_ms, max(u64) - t0),
							clock                = adapter.Clock{ctx = host.ctx, now_ms = host.now_ms},
						}
						outcome, http_facts = host.run_http(host.ctx, d.request, prompt, hl, host.cancel, a)
					} else {
						step := adapter.Step {
							identity   = identity(),
							route      = d.request.route,
							permission = .Deny_All,
							model      = d.request.model,
							effort     = d.request.effort,
							prompt     = prompt,
							tools      = .NoTools,
						}
						auth: adapter.Authorization
						env: [2]agent.Env_Entry
						launch: adapter.Launch
						limits := adapter.Limits{deadline_ms = limit}
						auth_ptr: ^adapter.Authorization
						if protocol {
							// The launcher, directories and model come from the frozen
							// grant only: no environment, home, trust or effort exists.
							launch = adapter.Launch {
								executable   = d.request.executable,
								working_dir  = d.request.working_dir,
								scratch_root = d.request.scratch_root,
							}
							auth_ptr = &protocol_auth
						} else if cursor {
							// Launcher, directories and model come from the frozen grant only.
							// One monotonic deadline runs from before stdin.
							launch = adapter.Launch {
								executable      = d.request.executable,
								working_dir     = d.request.working_dir,
								home            = d.request.home,
								tmp_dir         = d.request.tmp_dir,
								trusted_profile = true,
							}
							limits.absolute_deadline_ms = t0 + min(d.request.deadline_ms, max(u64) - t0)
							limits.clock = adapter.Clock{ctx = host.ctx, now_ms = host.now_ms}
							auth_ptr = &cursor_auth
						} else {
							auth = adapter.authorize(identity(), d.request.route, .Deny_All)
							env = [2]agent.Env_Entry{{"HOME", d.request.home}, {"PATH", CHILD_PATH}}
							if d.request.route == .Codex {
								env[1] = agent.Env_Entry{"CODEX_HOME", d.request.home}
								limits.absolute_deadline_ms = t0 + min(d.request.deadline_ms, max(u64) - t0)
								limits.clock = adapter.Clock{ctx = host.ctx, now_ms = host.now_ms}
							}
							launch = adapter.Launch {
								executable      = d.request.executable,
								working_dir     = d.request.working_dir,
								env             = env[:],
								trusted_profile = d.request.trusted_profile,
							}
							auth_ptr = &auth
						}
						outcome = host.run(host.ctx, step, auth_ptr, launch, limits, host.cancel, a)
					}
					// Keep handlers installed through reporting.
					late := cancel_requested(host)
					detail = Detail {
						kind            = outcome.miko_kind,
						code            = outcome.code,
						unknown_outcome = outcome.unknown_outcome,
						retry_safe      = outcome.retry_safe,
					}
					usage_line = settle(&m, &ledger, d.request.route, d.request.usage, outcome, late, usage_buf[:])
				}
			}
		}
	}

	usage_report(host, &m, usage_line, usage_buf[:])
	publication := answer_report(host, &m, d.request.route, outcome)

	if d.request.route == .Codex && (m.launches > 0 || m.stop == .Cancelled || m.stop == .Timed_Out) {
		status_buf: [1024]u8
		turn := "none"
		turn_buf: [128]u8
		if outcome.turn_ran {
			turn = fmt.bprintf(turn_buf[:], "%v", outcome.stop)
			if outcome.turn_kind != .None {
				turn = fmt.bprintf(turn_buf[:], "%v", outcome.turn_kind)
			}
		}
		status := fmt.bprintf(status_buf[:], "\nnoko codex status stop=%v turn=%s publication=%s reason=%v kind=%v code=%d unknown_outcome=%v cleanup=%v cleanup_kind=%v cleanup_code=%d cleanup_failed=%v\n", m.stop, turn, publication, outcome.reason, outcome.miko_kind, outcome.code, outcome.unknown_outcome, outcome.cleanup, outcome.cleanup_kind, outcome.cleanup_code, outcome.cleanup_failed)
		_ = host.write(host.ctx, .Err, status)
	} else if exit_code(m.stop) != 0 {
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

	// One fixed status line for a dispatched protocol turn: enum names and
	// numbers only, never a peer diagnostic, prompt, path, model or secret.
	// `partial` is exposure of events to the host before the final verdict.
	if protocol && m.launches > 0 {
		sbuf: [512]u8
		status := fmt.bprintf(
			sbuf[:],
			"noko protocol status profile=%s stop=%v publication=%s reason=%v kind=%v code=%d partial=%v unknown_outcome=%v cleanup=%v cleanup_kind=%v cleanup_code=%d cleanup_failed=%v\n",
			adapter.protocol_profile_name(d.request.route), m.stop, publication, outcome.reason, outcome.miko_kind,
			outcome.code, outcome.counts.delivered > 0, outcome.unknown_outcome, outcome.cleanup,
			outcome.cleanup_kind, outcome.cleanup_code, outcome.cleanup_failed,
		)
		_ = host.write(host.ctx, .Err, status)
	}

	// One fixed status line for a dispatched Cursor turn: enum names and numbers
	// only, never a path, model, prompt, ID, raw frame, child stderr or provider text.
	if cursor && m.launches > 0 {
		sbuf: [640]u8
		turn := "none"
		turn_buf: [128]u8
		if outcome.turn_ran {
			turn = fmt.bprintf(turn_buf[:], "%v", outcome.stop)
			if outcome.turn_kind != .None {
				turn = fmt.bprintf(turn_buf[:], "%v", outcome.turn_kind)
			}
		}
		status := fmt.bprintf(
			sbuf[:],
			"noko cursor status stop=%v turn=%s reason=%v kind=%v code=%d unknown_outcome=%v cleanup=%v cleanup_kind=%v cleanup_code=%d cleanup_failed=%v publication=%s\n",
			m.stop, turn, outcome.reason, outcome.miko_kind, outcome.code, outcome.unknown_outcome,
			outcome.cleanup, outcome.cleanup_kind, outcome.cleanup_code, outcome.cleanup_failed, publication,
		)
		_ = host.write(host.ctx, .Err, status)
	}

	// One fixed status line for a dispatched HTTP turn: static labels, enum names
	// and numbers only. Never a URL, header, credential, prompt, body or raw
	// provider error. `partial` is exposure of events before the final verdict.
	if http && m.launches > 0 {
		hbuf: [768]u8
		fault := http_facts.fault
		if fault == "" {
			fault = "None"
		}
		status := fmt.bprintf(
			hbuf[:],
			"noko http status provider=%s stop=%v publication=%s reason=%v kind=%v code=%d http_status=%d fault=%s client_error=%d client_phase=%d possible_write=%v partial=%v unknown_outcome=%v retry_safe=%v sends=%d dials=%d writes=%d heads=%d chunks=%d cleanup=%v cleanup_kind=%v cleanup_code=%d cleanup_failed=%v\n",
			adapter.http_provider_name(d.request.route), m.stop, publication, outcome.reason, outcome.miko_kind,
			outcome.code, http_facts.status, fault, http_facts.client_error, http_facts.client_phase,
			http_facts.possible_write, outcome.counts.delivered > 0, outcome.unknown_outcome, outcome.retry_safe,
			http_facts.sends, http_facts.dials, http_facts.writes, http_facts.heads, http_facts.chunks,
			outcome.cleanup, outcome.cleanup_kind, outcome.cleanup_code, outcome.cleanup_failed,
		)
		_ = host.write(host.ctx, .Err, status)
	}

	if armed {
		host.disarm(host.ctx)
	}
	adapter.free_cursor_authorization(&cursor_auth, a)
	adapter.free_protocol_authorization(&protocol_auth, a)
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
