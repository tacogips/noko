#+test
package aicli

// Package tests (design section 14). `execute` is driven through a scripted
// Host, so no process is started and nothing is read from the real environment.

import "core:mem"
import "core:testing"
import "../adapter"
import "../agentusage"
import "../cliargs"
import agent "../../vendor/miko/agent"

// --- decide -------------------------------------------------------------------------

@(private = "file")
dec :: proc(args: []string) -> Decision {
	items: [RUN_ITEMS]cliargs.Item
	return decide(args, items[:])
}

@(private = "file")
RUN_OK := []string{"ai", "run", "--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h", "--", "hi"}

@(test)
test_decide_valid_run :: proc(t: ^testing.T) {
	d := dec(RUN_OK)
	testing.expect_value(t, d.kind, Decision_Kind.Run)
	testing.expect_value(t, d.request.consent, Consent.Granted)
	testing.expect(t, !d.request.usage)
	testing.expect_value(t, d.request.source, Prompt_Source.Literal)
	testing.expect_value(t, d.request.executable, "/c")
	testing.expect_value(t, d.request.working_dir, "/w")
	testing.expect_value(t, d.request.home, "/h")
	testing.expect_value(t, d.request.model, "")
	testing.expect_value(t, d.request.deadline_ms, u64(DEFAULT_DEADLINE_MS))
	testing.expect_value(t, d.request.prompt, "hi")

	s := dec({"ai", "run", "--prompt-stdin", "--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h", "--model", "m", "--deadline-ms", "7"})
	testing.expect_value(t, s.kind, Decision_Kind.Run)
	testing.expect_value(t, s.request.source, Prompt_Source.Stdin)
	testing.expect_value(t, s.request.model, "m")
	testing.expect_value(t, s.request.deadline_ms, u64(7))
}

@(private = "file")
expect_stop :: proc(t: ^testing.T, args: []string, kind: Decision_Kind, stop: Stop, loc := #caller_location) {
	d := dec(args)
	testing.expect_value(t, d.kind, kind, loc)
	testing.expect_value(t, d.stop, stop, loc)
}

@(test)
test_decide_rows :: proc(t: ^testing.T) {
	expect_stop(t, {"ai", "run", "--claude", "/c", "--workdir", "/w", "--home", "/h", "--", "p"}, .Usage, .Consent_Required)
	expect_stop(t, {"ai", "run", "--authorize-launch", "--workdir", "/w", "--home", "/h", "--", "p"}, .Usage, .Executable_Required)
	expect_stop(t, {"ai", "run", "--authorize-launch", "--claude", "c", "--workdir", "/w", "--home", "/h", "--", "p"}, .Usage, .Executable_Not_Absolute)
	expect_stop(t, {"ai", "run", "--authorize-launch", "--claude", "/c", "--home", "/h", "--", "p"}, .Usage, .Workdir_Required)
	expect_stop(t, {"ai", "run", "--authorize-launch", "--claude", "/c", "--workdir", "w", "--home", "/h", "--", "p"}, .Usage, .Workdir_Not_Absolute)
	expect_stop(t, {"ai", "run", "--authorize-launch", "--claude", "/c", "--workdir", "/w", "--", "p"}, .Usage, .Home_Required)
	expect_stop(t, {"ai", "run", "--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "h", "--", "p"}, .Usage, .Home_Not_Absolute)
	expect_stop(t, {"ai", "run", "--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h", "--model", "", "--", "p"}, .Usage, .Model_Empty)
	expect_stop(t, {"ai", "run", "--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h", "--deadline-ms", "0", "--", "p"}, .Usage, .Deadline_Invalid)
	expect_stop(t, {"ai", "run", "--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h", "--prompt-stdin", "--", "p"}, .Usage, .Prompt_Conflict)
	expect_stop(t, {"ai", "run", "--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h"}, .Usage, .Prompt_Required)
	expect_stop(t, {"ai", "run", "--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h", "--"}, .Usage, .Prompt_Arity)
	expect_stop(t, {"ai", "run", "--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h", "--", "a", "b"}, .Usage, .Prompt_Arity)
}

@(test)
test_decide_syntax_and_remote :: proc(t: ^testing.T) {
	expect_stop(t, {"ai", "run", "--usage", "--usage"}, .Usage, .Syntax)
	expect_stop(t, {"ai", "run", "--usage=yes"}, .Usage, .Syntax)
	expect_stop(t, {"ai", "run", "--bogus"}, .Usage, .Syntax)
	expect_stop(t, {"ai", "run", "--claude", "/a", "--claude", "/b"}, .Usage, .Syntax)
	expect_stop(t, {"ai", "run", "--remote=prod"}, .Usage, .Syntax)
	expect_stop(t, {"ai", "run", "--all-remotes"}, .Usage, .Syntax)
	expect_stop(t, {"ai", "run", "--claude"}, .Usage, .Syntax)
	expect_stop(t, {"ai", "run", "--claude", "-x"}, .Usage, .Syntax)
	expect_stop(t, {"ai", "run", "--authorize-launch=yes"}, .Usage, .Syntax)
	expect_stop(t, {"ai", "run", "--version"}, .Usage, .Syntax)
	expect_stop(t, {"ai", "run", "word"}, .Usage, .Syntax)

	d := dec({"ai", "run", "--remote=prod"})
	testing.expect_value(t, d.diag.code, cliargs.Code.Remote_Unsupported)
	testing.expect_value(t, d.offset, i32(2))
}

@(test)
test_decide_help_and_opaque_tail :: proc(t: ^testing.T) {
	expect_stop(t, {"--help"}, .Help, .Help)
	expect_stop(t, {"-h"}, .Help, .Help)
	expect_stop(t, {"ai", "--help"}, .Help, .Help)
	expect_stop(t, {"ai", "run", "--help"}, .Help, .Help)
	// Help wins over every later check but not over a syntax error.
	expect_stop(t, {"ai", "run", "--help", "--claude", "relative"}, .Help, .Help)
	expect_stop(t, {"ai", "run", "--bogus", "--help"}, .Usage, .Syntax)
	// After the first -- nothing is classified.
	d := dec({"ai", "run", "--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h", "--", "--help"})
	testing.expect_value(t, d.kind, Decision_Kind.Run)
	testing.expect_value(t, d.request.prompt, "--help")
	u := dec({"ai", "run", "--usage", "--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h", "--", "p"})
	testing.expect_value(t, u.kind, Decision_Kind.Run)
	testing.expect(t, u.request.usage)
	literal := dec({"ai", "run", "--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h", "--", "--usage"})
	testing.expect(t, !literal.request.usage)
	testing.expect_value(t, literal.request.prompt, "--usage")
	testing.expect(t, contains(HELP_TEXT, "--usage"))
	// Consent cannot come from the prompt.
	expect_stop(t, {"ai", "run", "--claude", "/c", "--workdir", "/w", "--home", "/h", "--", "--authorize-launch"}, .Usage, .Consent_Required)
	// A prompt that is not valid UTF-8 or looks like an option is just bytes.
	d2 := dec({"ai", "run", "--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h", "--", "--remote=\xff"})
	testing.expect_value(t, d2.kind, Decision_Kind.Run)
}

@(test)
test_decide_top :: proc(t: ^testing.T) {
	expect_stop(t, {"--version"}, .Version, .Version)
	expect_stop(t, {}, .Usage, .Unknown_Command)
	expect_stop(t, {"ai"}, .Usage, .Unknown_Command)
	expect_stop(t, {"--version", "ai", "run"}, .Usage, .Unknown_Command)
	expect_stop(t, {"--", "ai", "run"}, .Usage, .Unknown_Command)
	expect_stop(t, {"--version", "--"}, .Usage, .Unknown_Command)
	expect_stop(t, {"--bogus"}, .Usage, .Syntax)
	expect_stop(t, {"--remote=x"}, .Usage, .Syntax)
	expect_stop(t, {"--version", "--version"}, .Usage, .Syntax)
	expect_stop(t, {"a", "b", "c"}, .Usage, .Syntax)
}

@(test)
test_decide_prompt_cap :: proc(t: ^testing.T) {
	big := make([]u8, MAX_PROMPT_BYTES + 1)
	defer delete(big)
	for k in 0 ..< len(big) {
		big[k] = 'a'
	}
	args := []string{"ai", "run", "--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h", "--", string(big)}
	expect_stop(t, args, .Usage, .Prompt_Too_Large)
	args[10] = string(big[:MAX_PROMPT_BYTES])
	expect_stop(t, args, .Run, .None)
}

@(test)
test_parse_deadline :: proc(t: ^testing.T) {
	ok_cases := [?]struct {
		s: string,
		v: u64,
	}{{"1", 1}, {"86399000", 86_399_000}, {"300000", 300_000}, {"10", 10}}
	for c in ok_cases {
		v, ok := parse_deadline(c.s)
		testing.expect(t, ok, "accepted")
		testing.expect_value(t, v, c.v)
	}
	bad := [?]string{"", "0", "01", "86399001", "123456789", "-1", "+1", " 1", "1 ", "1ms", "1.5", "99999999", "٣"}
	for s in bad {
		_, ok := parse_deadline(s)
		testing.expect(t, !ok, "rejected")
	}
}

@(test)
test_remaining_ms :: proc(t: ^testing.T) {
	ms, ok := remaining_ms(10, 3)
	testing.expect(t, ok)
	testing.expect_value(t, ms, u64(7))
	_, ok2 := remaining_ms(10, 10)
	testing.expect(t, !ok2)
	_, ok3 := remaining_ms(10, 11)
	testing.expect(t, !ok3)
	ms4, ok4 := remaining_ms(1, 0)
	testing.expect(t, ok4)
	testing.expect_value(t, ms4, u64(1))
}

// --- messages, exits, classification --------------------------------------------------

@(test)
test_exit_table_and_messages :: proc(t: ^testing.T) {
	for s in Stop {
		testing.expect(t, len(stop_message(s)) > 0, "every stop has a message")
		code := exit_code(s)
		testing.expect(t, code >= 0 && code < 256, "exit fits u8")
		zero := s == .Help || s == .Version || s == .Completed
		testing.expect_value(t, code == 0, zero)
		if usage_stop(s) {
			testing.expect(t, code != 0, "usage stops fail")
		}
	}
	testing.expect_value(t, exit_code(.Cancelled), 130)
	testing.expect_value(t, exit_code(.Timed_Out), 124)
	testing.expect_value(t, exit_code(.Run_Blocked), 3)
	testing.expect_value(t, exit_code(.Run_Rejected), 2)
	testing.expect_value(t, exit_code(.Stdin_Terminal), 2)
	testing.expect_value(t, exit_code(.Stdin_Failed), 1)
	testing.expect_value(t, exit_code(.Prompt_Conflict), 2)
	testing.expect_value(t, exit_code(.None), 1)
}

@(private = "file")
good_view :: proc() -> Outcome_View {
	return Outcome_View{stop = .Completed, evidence_all = true, turn_completed = true, text_bytes = 1}
}

@(test)
test_classify :: proc(t: ^testing.T) {
	testing.expect_value(t, classify(good_view()), Stop.Completed)

	v := good_view()
	v.stop = .Absent
	testing.expect_value(t, classify(v), Stop.Unverified)
	v = good_view()
	v.stop = .Truncated
	testing.expect_value(t, classify(v), Stop.Unverified)
	v = good_view()
	v.evidence_all = false
	testing.expect_value(t, classify(v), Stop.Unverified)
	v = good_view()
	v.turn_completed = false
	testing.expect_value(t, classify(v), Stop.Unverified)
	v = good_view()
	v.cleanup_failed = true
	testing.expect_value(t, classify(v), Stop.Unverified)
	v = good_view()
	v.unknown_outcome = true
	testing.expect_value(t, classify(v), Stop.Unverified)
	v = good_view()
	v.text_bytes = 0
	testing.expect_value(t, classify(v), Stop.Unverified)

	// The Reason to Stop mapping is recomputed from the adapter's own category.
	for r in adapter.Reason {
		if r == .None {
			continue
		}
		w := good_view()
		w.reason = r
		s := classify(w)
		testing.expect(t, s != .Completed, "a reason is never success")
		switch adapter.reason_category(r) {
		case .Invalid_Input:
			testing.expect_value(t, s, Stop.Run_Rejected)
		case .Policy_Blocked:
			testing.expect_value(t, s, Stop.Run_Blocked)
		case .Cancelled:
			testing.expect_value(t, s, Stop.Cancelled)
		case .Timeout:
			testing.expect_value(t, s, Stop.Timed_Out)
		case .Provider_Error, .Invalid_Output:
			testing.expect_value(t, s, Stop.Run_Failed)
		case .Internal, .None:
			testing.expect_value(t, s, Stop.Internal)
		}
	}
}

@(test)
test_view_of :: proc(t: ^testing.T) {
	o := adapter.Step_Outcome {
		turn_completed = true,
		stop           = .Completed,
		evidence       = adapter.ALL_EVIDENCE,
		result_text    = "abc",
	}
	v := view_of(o)
	testing.expect_value(t, v.text_bytes, u64(3))
	testing.expect(t, v.evidence_all)
	o.evidence = {.Admitted}
	testing.expect(t, !view_of(o).evidence_all)
}

// --- machine ------------------------------------------------------------------------

@(test)
test_machine_refusals :: proc(t: ^testing.T) {
	m := machine_init()
	testing.expect(t, !machine_stdin(&m, .Ok, 1))
	testing.expect(t, !machine_fail(&m))
	_, go := machine_dispatch(&m, false, 10, 0)
	testing.expect(t, !go)
	testing.expect(t, !machine_outcome(&m, good_view(), false))
	testing.expect(t, !machine_written(&m, true))
	testing.expect_value(t, m.faults, u8(5))
	testing.expect_value(t, m.phase, Phase.Start)
	testing.expect_value(t, m.launches, u8(0))
	_, done := machine_exit(&m)
	testing.expect(t, !done)

	m.faults = 255
	testing.expect(t, !machine_fail(&m))
	testing.expect_value(t, m.faults, u8(255))
}

@(test)
test_machine_forged_decisions :: proc(t: ^testing.T) {
	// R3: a hand-built usage decision can never exit 0.
	forgeries := [?]Stop{.Help, .Version, .Completed, .None, .Output_Failed, .Cancelled}
	for forged in forgeries {
		fm := machine_init()
		testing.expect(t, machine_decide(&fm, Decision{kind = .Usage, stop = forged}))
		testing.expect_value(t, fm.stop, Stop.Internal)
		testing.expect_value(t, fm.stdout, Stdout_Kind.None)
		_ = machine_written(&fm, true)
		code, done := machine_exit(&fm)
		testing.expect(t, done)
		testing.expect_value(t, code, 1)
	}
	// A run decision without consent or without a source never dispatches.
	m := machine_init()
	testing.expect(t, machine_decide(&m, Decision{kind = .Run, request = Request{source = .Literal}}))
	testing.expect_value(t, m.stop, Stop.Internal)
	m2 := machine_init()
	testing.expect(t, machine_decide(&m2, Decision{kind = .Run, request = Request{consent = .Granted}}))
	testing.expect_value(t, m2.stop, Stop.Internal)
	testing.expect_value(t, m2.consent, Consent.Absent)
	// The zero Decision is a usage stop that is replaced by Internal.
	m3 := machine_init()
	testing.expect(t, machine_decide(&m3, Decision{}))
	testing.expect_value(t, m3.stop, Stop.Internal)
}

@(test)
test_machine_single_dispatch :: proc(t: ^testing.T) {
	m := machine_init()
	d := dec(RUN_OK)
	testing.expect(t, machine_decide(&m, d))
	testing.expect_value(t, m.phase, Phase.Ready)
	limit, go := machine_dispatch(&m, false, 100, 40)
	testing.expect(t, go)
	testing.expect_value(t, limit, u64(60))
	testing.expect_value(t, m.launches, u8(1))
	_, go2 := machine_dispatch(&m, false, 100, 40)
	testing.expect(t, !go2)
	testing.expect_value(t, m.launches, u8(1))
	testing.expect_value(t, m.faults, u8(1))
}

@(test)
test_machine_cancel_precedes_deadline :: proc(t: ^testing.T) {
	m := machine_init()
	_ = machine_decide(&m, dec(RUN_OK))
	_, go := machine_dispatch(&m, true, 10, 50)
	testing.expect(t, !go)
	testing.expect_value(t, m.stop, Stop.Cancelled)
	testing.expect_value(t, m.launches, u8(0))
}

@(test)
test_machine_late_cancel :: proc(t: ^testing.T) {
	m := machine_init()
	_ = machine_decide(&m, dec(RUN_OK))
	_, _ = machine_dispatch(&m, false, 100, 0)
	testing.expect(t, machine_outcome(&m, good_view(), true))
	testing.expect_value(t, m.stop, Stop.Cancelled)
	testing.expect_value(t, m.stdout, Stdout_Kind.None)

	// A deadline stays a deadline.
	m2 := machine_init()
	_ = machine_decide(&m2, dec(RUN_OK))
	_, _ = machine_dispatch(&m2, false, 100, 0)
	v := good_view()
	v.reason = .Timed_Out
	_ = machine_outcome(&m2, v, true)
	testing.expect_value(t, m2.stop, Stop.Timed_Out)
}

@(test)
test_machine_stdin_statuses :: proc(t: ^testing.T) {
	stdin_args := []string{"ai", "run", "--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h", "--prompt-stdin"}
	cases := [?]struct {
		status: Stdin_Status,
		bytes:  u64,
		stop:   Stop,
		phase:  Phase,
		reads:  u8,
	} {
		{.Ok, 5, .None, .Ready, 1},
		{.Ok, MAX_PROMPT_BYTES, .None, .Ready, 1},
		{.Ok, MAX_PROMPT_BYTES + 1, .Prompt_Too_Large, .Report, 1},
		{.Too_Large, 0, .Prompt_Too_Large, .Report, 1},
		{.Terminal, 0, .Stdin_Terminal, .Report, 0},
		{.Failed, 0, .Stdin_Failed, .Report, 1},
		{.Cancelled, 0, .Cancelled, .Report, 1},
		{.Timed_Out, 0, .Timed_Out, .Report, 1},
	}
	for c in cases {
		m := machine_init()
		_ = machine_decide(&m, dec(stdin_args))
		testing.expect_value(t, m.phase, Phase.Need_Stdin)
		testing.expect(t, machine_stdin(&m, c.status, c.bytes))
		testing.expect_value(t, m.phase, c.phase)
		testing.expect_value(t, m.stop, c.stop)
		testing.expect_value(t, m.stdin_reads, c.reads)
		testing.expect_value(t, m.launches, u8(0))
	}
}

// --- execute with a scripted Host -----------------------------------------------------

@(private = "package")
Probe :: struct {
	arm_ok:        bool,
	arms, disarms: int,
	reads, runs:   int,
	cancel:        bool, // the signal flag
	cancel_on_run: bool, // a signal arrives while the adapter runs
	term:          bool,
	input:         string,
	pos:           int,
	now:           u64,
	now_step:      u64,
	expire_on_read: bool,
	stale_ready:   bool,
	fail_stdout:   bool,
	read_fails:    bool,
	out:           [16384]u8,
	out_n:         int,
	err:           [1024]u8,
	err_n:         int,
 err_writes:    int,
 progress: proc(rawptr),
 progress_calls, publish_calls: int,
	log:           [64]u8,
	log_n:         int,
	outcome:       adapter.Step_Outcome,
	// what the adapter stub was given
	step:          adapter.Step,
	launch:        adapter.Launch,
	limits:        adapter.Limits,
	auth_state:    adapter.Auth_State,
	env_len:       int,
	env0, env1:    agent.Env_Entry,
	prompt_copy:   [64]u8,
	prompt_n:      int,
}

@(private = "file")
note :: proc(p: ^Probe, c: u8) {
	if p.log_n < len(p.log) {
		p.log[p.log_n] = c
		p.log_n += 1
	}
}

@(private = "file")
p_arm :: proc(ctx: rawptr) -> bool {
	p := (^Probe)(ctx)
	p.arms += 1
	note(p, 'a')
	return p.arm_ok
}

@(private = "file")
p_disarm :: proc(ctx: rawptr) {
	p := (^Probe)(ctx)
	p.disarms += 1
	note(p, 'd')
}

@(private = "file")
p_cancel :: proc(ctx: rawptr) -> bool {
	p := (^Probe)(ctx)
	note(p, 'c')
	return p.cancel
}

@(private = "file")
p_now :: proc(ctx: rawptr) -> u64 {
	p := (^Probe)(ctx)
	v := p.now
	p.now += p.now_step
	return v
}

@(private = "file")
p_term :: proc(ctx: rawptr) -> bool {
	return (^Probe)(ctx).term
}

@(private = "file")
p_read :: proc(ctx: rawptr, buf: []u8, deadline_ms: u64) -> (n: int, status: Read_Status) {
	p := (^Probe)(ctx)
	p.reads += 1
	if p.stale_ready {
		p.now = deadline_ms
		return 0, .Again
	}
	if p.expire_on_read { p.now = deadline_ms }
	if p.read_fails {
		return 0, .Failed
	}
	if p.pos >= len(p.input) {
		return 0, .Eof
	}
	take := min(len(buf), len(p.input) - p.pos, 7)
	for k in 0 ..< take {
		buf[k] = p.input[p.pos + k]
	}
	p.pos += take
	return take, .Data
}

@(private = "file")
p_write :: proc(ctx: rawptr, stream: Stream, data: string) -> bool {
	p := (^Probe)(ctx)
	if stream == .Err {
        p.err_writes += 1
		for k in 0 ..< len(data) {
			if p.err_n < len(p.err) {
				p.err[p.err_n] = data[k]
				p.err_n += 1
			}
		}
		return true
	}
	if p.fail_stdout {
		return false
	}
	// Overflow fails the write so a probe never truncates silently.
	if p.out_n + len(data) > len(p.out) {
		return false
	}
	for k in 0 ..< len(data) {
		p.out[p.out_n] = data[k]
		p.out_n += 1
	}
	return true
}

@(private = "file")
p_run :: proc(
	ctx: rawptr,
	step: adapter.Step,
	auth: ^adapter.Authorization,
	launch: adapter.Launch,
	limits: adapter.Limits,
	cancel: agent.Cancel,
	a: mem.Allocator,
) -> adapter.Step_Outcome {
	p := (^Probe)(ctx)
	p.runs += 1
 if p.progress != nil { p.progress(ctx) }
	note(p, 'r')
	p.step = step
	p.launch = launch
	p.limits = limits
	p.auth_state = auth.state
	p.env_len = len(launch.env)
	if len(launch.env) > 0 {
		p.env0 = launch.env[0]
	}
	if len(launch.env) > 1 {
		p.env1 = launch.env[1]
	}
	p.prompt_n = min(len(step.prompt), len(p.prompt_copy))
	for k in 0 ..< p.prompt_n {
		p.prompt_copy[k] = step.prompt[k]
	}
	if p.cancel_on_run {
		p.cancel = true
	}
	o := p.outcome
	if len(o.result_text) > 0 {
		owned := make([]u8, len(o.result_text), a)
		copy(owned, o.result_text)
		o.result_text = string(owned)
	}
	return o
}

@(private = "file")
ok_outcome :: proc() -> adapter.Step_Outcome {
	return adapter.Step_Outcome {
		stop           = .Completed,
		turn_completed = true,
		evidence       = adapter.ALL_EVIDENCE,
		result_text    = "answer",
	}
}

@(private = "package")
new_probe :: proc() -> Probe {
	return Probe{arm_ok = true, outcome = ok_outcome()}
}

@(private = "package")
host_of :: proc(p: ^Probe) -> Host {
	return Host {
		ctx = p,
		arm = p_arm,
		disarm = p_disarm,
		cancel = agent.Cancel{ctx = p, requested = p_cancel},
		now_ms = p_now,
		stdin_is_terminal = p_term,
		read_stdin = p_read,
		write = p_write,
		run = p_run,
	}
}

@(private = "package")
out_of :: proc(p: ^Probe) -> string {
	return string(p.out[:p.out_n])
}

@(private = "package")
err_of :: proc(p: ^Probe) -> string {
	return string(p.err[:p.err_n])
}

@(private = "package")
contains :: proc(hay, needle: string) -> bool {
	if len(needle) == 0 {
		return true
	}
	for k in 0 ..= len(hay) - len(needle) {
		if hay[k:k + len(needle)] == needle {
			return true
		}
	}
	return false
}

@(private = "file")
LITERAL_ARGS := []string{"ai", "run", "--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h", "--model", "m1", "--deadline-ms", "1500", "--", "hi there"}

@(test)
test_execute_literal_success :: proc(t: ^testing.T) {
	p := new_probe()
	code := execute(LITERAL_ARGS, host_of(&p), context.allocator)
	testing.expect_value(t, code, 0)
	testing.expect_value(t, out_of(&p), "answer\n")
	testing.expect_value(t, err_of(&p), "")
	testing.expect_value(t, p.runs, 1)
	testing.expect_value(t, p.reads, 0)
	testing.expect_value(t, p.arms, 1)
	testing.expect_value(t, p.auth_state, adapter.Auth_State.Fresh)

	testing.expect_value(t, p.step.identity, adapter.Step_Identity{"noko-ai-run", "run", "cli", 1})
	testing.expect_value(t, p.step.route, adapter.Route.Claude_Code)
	testing.expect_value(t, p.step.permission, adapter.Permission.Deny_All)
	testing.expect_value(t, p.step.tools, agent.Tool_Policy.NoTools)
	testing.expect_value(t, card(p.step.requested), 0)
	testing.expect_value(t, p.step.system_prompt, "")
	testing.expect_value(t, p.step.model, "m1")
	testing.expect_value(t, p.step.prompt, "hi there")
	testing.expect_value(t, p.launch.executable, "/c")
	testing.expect_value(t, p.launch.working_dir, "/w")
	testing.expect_value(t, p.env_len, 2)
	testing.expect_value(t, p.env0, agent.Env_Entry{"HOME", "/h"})
	testing.expect_value(t, p.env1, agent.Env_Entry{"PATH", "/usr/bin:/bin"})
	testing.expect_value(t, p.limits, adapter.Limits{deadline_ms = 1500})
}

@(test)
test_execute_no_effect_paths :: proc(t: ^testing.T) {
	cases := [?][]string {
		{"--help"},
		{"-h"},
		{"ai", "run", "--help"},
		{"--version"},
		{},
		{"ai", "run", "--bogus"},
		{"ai", "run", "--claude", "/c", "--workdir", "/w", "--home", "/h", "--", "--authorize-launch"},
		{"ai", "run", "--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h", "--prompt-stdin", "--", "p"},
		{"ai", "run", "--authorize-launch", "--claude", "rel", "--workdir", "/w", "--home", "/h", "--prompt-stdin"},
	}
	for args, k in cases {
		p := new_probe()
		code := execute(args, host_of(&p), context.allocator)
		testing.expectf(t, p.arms == 0 && p.reads == 0 && p.runs == 0 && p.disarms == 0, "case %d performed an effect", k)
		testing.expectf(t, code == 0 || code == 2, "case %d exit %d", k, code)
		testing.expectf(t, code != 0 || len(err_of(&p)) == 0, "case %d wrote stderr on success", k)
	}
}

@(test)
test_execute_help_and_version_text :: proc(t: ^testing.T) {
	p := new_probe()
	testing.expect_value(t, execute({"--help"}, host_of(&p), context.allocator), 0)
	testing.expect_value(t, out_of(&p), HELP_TEXT)
	for opt in RUN_OPTIONS {
		testing.expectf(t, contains(HELP_TEXT, opt.long), "help lacks --%s", opt.long)
	}
	testing.expect(t, contains(HELP_TEXT, "PATH=/usr/bin:/bin"), "authority statement")

	q := new_probe()
	testing.expect_value(t, execute({"--version"}, host_of(&q), context.allocator), 0)
	testing.expect_value(t, out_of(&q), "noko " + VERSION + " (odin)\n")
}

@(test)
test_execute_usage_stderr_is_fixed :: proc(t: ^testing.T) {
	p := new_probe()
	args := []string{"ai", "run", "--authorize-launch", "--claude", "/SECRET-PATH", "--workdir", "/w", "--home", "/h", "--bogus-SECRET"}
	code := execute(args, host_of(&p), context.allocator)
	testing.expect_value(t, code, 2)
	testing.expect_value(t, out_of(&p), "")
	msg := err_of(&p)
	testing.expect(t, contains(msg, "noko: usage: unknown option (argument 10)"), "position only")
	testing.expect(t, !contains(msg, "SECRET"), "no argv bytes in diagnostics")
	testing.expect(t, contains(msg, "noko: try 'noko ai run --help'"), "second line")
}

@(test)
test_execute_arm_failure :: proc(t: ^testing.T) {
	p := new_probe()
	p.arm_ok = false
	code := execute(LITERAL_ARGS, host_of(&p), context.allocator)
	testing.expect_value(t, code, 1)
	testing.expect_value(t, p.runs, 0)
	testing.expect_value(t, out_of(&p), "")
}

@(test)
test_execute_stdin_prompt_is_exact :: proc(t: ^testing.T) {
	p := new_probe()
	p.input = "line one\n\xe6\x89\xbf\xe8\xaa\x8d\n"
	args := []string{"ai", "run", "--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h", "--prompt-stdin"}
	code := execute(args, host_of(&p), context.allocator)
	testing.expect_value(t, code, 0)
	testing.expect_value(t, p.runs, 1)
	testing.expect_value(t, string(p.prompt_copy[:p.prompt_n]), p.input)
	testing.expect(t, p.reads > 1, "read in slices")
	testing.expect_value(t, p.limits.deadline_ms, u64(DEFAULT_DEADLINE_MS))
}

@(test)
test_execute_stdin_terminal_and_failure :: proc(t: ^testing.T) {
	args := []string{"ai", "run", "--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h", "--prompt-stdin"}
	p := new_probe()
	p.term = true
	testing.expect_value(t, execute(args, host_of(&p), context.allocator), 2)
	testing.expect_value(t, p.reads, 0)
	testing.expect_value(t, p.runs, 0)
	testing.expect(t, contains(err_of(&p), "standard input is a terminal"), "message")

	q := new_probe()
	q.read_fails = true
	testing.expect_value(t, execute(args, host_of(&q), context.allocator), 1)
	testing.expect_value(t, q.runs, 0)
}

@(test)
test_execute_stdin_too_large :: proc(t: ^testing.T) {
	args := []string{"ai", "run", "--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h", "--prompt-stdin"}
	big := make([]u8, MAX_PROMPT_BYTES + 1)
	defer delete(big)
	for k in 0 ..< len(big) {
		big[k] = 'x'
	}
	p := new_probe()
	p.input = string(big)
	code := execute(args, host_of(&p), context.allocator)
	testing.expect_value(t, code, 2)
	testing.expect_value(t, p.runs, 0)
	testing.expect_value(t, out_of(&p), "")

	// Exactly the cap is accepted.
	q := new_probe()
	q.input = string(big[:MAX_PROMPT_BYTES])
	testing.expect_value(t, execute(args, host_of(&q), context.allocator), 0)
	testing.expect_value(t, q.runs, 1)
}

@(test)
test_execute_stdin_deadline_and_cancel :: proc(t: ^testing.T) {
	args := []string{"ai", "run", "--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h", "--deadline-ms", "10", "--prompt-stdin"}
	p := new_probe()
	p.input = "slow input that needs several reads"
	p.now_step = 4 // the budget of 10 ms is spent before the input is read
	testing.expect_value(t, execute(args, host_of(&p), context.allocator), 124)
	testing.expect_value(t, p.runs, 0)

	q := new_probe()
	q.input = "x"
	q.cancel = true
	testing.expect_value(t, execute(args, host_of(&q), context.allocator), 130)
	testing.expect_value(t, q.runs, 0)
	testing.expect_value(t, q.reads, 0)
}

@(test)
test_execute_stdin_expires_during_read :: proc(t: ^testing.T) {
	args := []string{"ai", "run", "--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h", "--deadline-ms", "10", "--prompt-stdin"}
	p := new_probe()
	p.input = "prompt"
	p.expire_on_read = true
	testing.expect_value(t, execute(args, host_of(&p), context.allocator), 124)
	testing.expect_value(t, p.reads, 1)
	testing.expect_value(t, p.runs, 0)
	testing.expect_value(t, out_of(&p), "")
}

@(test)
test_execute_deadline_spent_before_dispatch :: proc(t: ^testing.T) {
	args := []string{"ai", "run", "--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h", "--deadline-ms", "1", "--", "p"}
	p := new_probe()
	p.now_step = 5
	testing.expect_value(t, execute(args, host_of(&p), context.allocator), 124)
	testing.expect_value(t, p.runs, 0)
	testing.expect_value(t, out_of(&p), "")
}

@(test)
test_codex_deadline_spent_before_dispatch :: proc(t: ^testing.T) {
	args := []string{"ai", "run", "--authorize-launch", "--codex", "/c", "--workdir", "/w", "--home", "/w/h", "--model", "gpt-test-1", "--trusted-profile", "--deadline-ms", "1", "--", "p"}
	p := new_probe()
	p.now_step = 5
	testing.expect_value(t, execute(args, host_of(&p), context.allocator), 124)
	testing.expect_value(t, p.runs, 0)
	testing.expect_value(t, out_of(&p), "")
}

@(test)
test_codex_stale_ready_expires_before_dispatch :: proc(t: ^testing.T) {
	args := []string{"ai", "run", "--authorize-launch", "--codex", "/c", "--workdir", "/w", "--home", "/w/h", "--model", "gpt-test-1", "--trusted-profile", "--deadline-ms", "10", "--prompt-stdin"}
	p := new_probe()
	p.stale_ready = true
	testing.expect_value(t, execute(args, host_of(&p), context.allocator), 124)
	testing.expect_value(t, p.reads, 1)
	testing.expect_value(t, p.runs, 0)
	testing.expect_value(t, out_of(&p), "")
}

@(test)
test_execute_cancel_before_dispatch :: proc(t: ^testing.T) {
	p := new_probe()
	p.cancel = true
	testing.expect_value(t, execute(LITERAL_ARGS, host_of(&p), context.allocator), 130)
	testing.expect_value(t, p.runs, 0)
	testing.expect_value(t, out_of(&p), "")
}

@(test)
test_execute_late_cancel_withholds_answer :: proc(t: ^testing.T) {
	p := new_probe()
	p.cancel_on_run = true
	code := execute(LITERAL_ARGS, host_of(&p), context.allocator)
	testing.expect_value(t, code, 130)
	testing.expect_value(t, out_of(&p), "")
	testing.expect_value(t, p.runs, 1)

	// The late cancellation check happens while handlers remain installed.
	r := -1
	for k in 0 ..< p.log_n {
		if p.log[k] == 'r' {
			r = k
			break
		}
	}
	testing.expect(t, r >= 0 && r + 2 < p.log_n, "run was logged")
	if r >= 0 && r + 2 < p.log_n {
		testing.expect_value(t, p.log[r + 1], u8('c'))
		testing.expect_value(t, p.log[r + 2], u8('d'))
	}
}

@(private = "file")
run_with :: proc(t: ^testing.T, o: adapter.Step_Outcome, want_code: int, want_err: string, loc := #caller_location) {
	p := new_probe()
	p.outcome = o
	code := execute(LITERAL_ARGS, host_of(&p), context.allocator)
	testing.expect_value(t, code, want_code, loc)
	testing.expect_value(t, out_of(&p), "", loc)
	testing.expect_value(t, p.runs, 1, loc)
	testing.expectf(t, contains(err_of(&p), want_err), "stderr lacks %q", want_err, loc = loc)
}

@(test)
test_execute_failures_print_no_answer :: proc(t: ^testing.T) {
	o := ok_outcome()
	o.stop = .Absent
	run_with(t, o, 1, "completion could not be verified")

	o = ok_outcome()
	o.reason = .Timed_Out
	o.result_text = ""
	run_with(t, o, 124, "deadline expired")

	o = ok_outcome()
	o.reason = .Cancelled
	o.result_text = ""
	run_with(t, o, 130, "cancelled by the host")

	o = ok_outcome()
	o.reason = .Permission_Denied
	o.result_text = ""
	run_with(t, o, 3, "driver requested a permission")

	o = ok_outcome()
	o.reason = .Invalid_Model
	o.result_text = ""
	run_with(t, o, 2, "model is invalid")

	o = ok_outcome()
	o.reason = .Process_Failed
	o.result_text = ""
	o.miko_kind = .Process
	o.code = 7
	run_with(t, o, 1, "noko: detail: reason=Process_Failed kind=Process code=7 unknown_outcome=false retry_safe=false")

	o = ok_outcome()
	o.cleanup_failed = true
	run_with(t, o, 1, "completion could not be verified")

	o = ok_outcome()
	o.result_text = ""
	run_with(t, o, 1, "completion could not be verified")
}

@(test)
test_execute_output_failure :: proc(t: ^testing.T) {
	p := new_probe()
	p.fail_stdout = true
	code := execute(LITERAL_ARGS, host_of(&p), context.allocator)
	testing.expect_value(t, code, 1)
	testing.expect(t, contains(err_of(&p), "writing the result failed"), "message")
	testing.expect_value(t, p.runs, 1)
}

@(test)
test_execute_provider_text_never_reaches_stderr :: proc(t: ^testing.T) {
	o := ok_outcome()
	o.reason = .Protocol_Failed
	o.result_text = "PROVIDER-SECRET"
	p := new_probe()
	p.outcome = o
	_ = execute(LITERAL_ARGS, host_of(&p), context.allocator)
	testing.expect(t, !contains(err_of(&p), "PROVIDER-SECRET"), "provider text withheld")
	testing.expect(t, !contains(err_of(&p), "hi there"), "prompt withheld")
	testing.expect(t, !contains(err_of(&p), "/c"), "path withheld")
	testing.expect_value(t, out_of(&p), "")
}

// --- F3: stdin buffer allocation failure --------------------------------------------

@(private = "file")
failing_alloc_proc :: proc(
	allocator_data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		return nil, .Out_Of_Memory
	}
	return nil, nil
}

@(test)
test_execute_stdin_buffer_allocation_failure :: proc(t: ^testing.T) {
	args := []string{"ai", "run", "--authorize-launch", "--claude", "/c", "--workdir", "/w", "--home", "/h", "--prompt-stdin"}
	p := new_probe()
	p.input = "never read"
	failing := mem.Allocator{procedure = failing_alloc_proc, data = nil}
	code := execute(args, host_of(&p), failing)
	testing.expect_value(t, code, 1)
	testing.expect_value(t, p.runs, 0)
	testing.expect_value(t, p.reads, 0)
	testing.expect(t, p.disarms >= 1, "signal handlers were disarmed")
	testing.expect_value(t, out_of(&p), "")
	testing.expect(t, contains(err_of(&p), "noko: error: "), "fixed error line")
	testing.expect(t, !contains(err_of(&p), "never read"), "no prompt bytes in diagnostics")
}

// --- F3/F2: direct-import boundary and encapsulation, over the embedded sources -----

@(private = "file")
PRODUCTION_SOURCES := [?]string {
	#load("decide.odin", string),
	#load("host_darwin.odin", string),
	#load("machine.odin", string),
	#load("render.odin", string),
	#load("run.odin", string),
	#load("types.odin", string),
}

@(test)
test_production_sources_have_no_forbidden_direct_imports :: proc(t: ^testing.T) {
	// deps.py checks the transitive closure only; Miko is reachable through
	// ../adapter, so the direct edges are pinned here (design section 2).
	forbidden := [?]string {
		"\"../../vendor/miko/claude\"",
		"\"../../vendor/miko/process\"",
		"\"../../vendor/miko/wire\"",
		"\"core:net\"",
		"\"core:sys/darwin\"",
		"\"core:c/libc\"",
	}
	for src, k in PRODUCTION_SOURCES {
		testing.expectf(t, contains(src, "package aicli"), "source %d is not package aicli", k)
		if k != 1 {
			testing.expectf(t, !contains(src, "\"core:os\"") && !contains(src, "\"core:sys/posix\""), "source %d imports host-only APIs", k)
		}
		for bad in forbidden {
			testing.expectf(t, !contains(src, bad), "source %d imports %s", k, bad)
		}
	}
}

@(test)
test_option_tables_are_private_and_read_only :: proc(t: ^testing.T) {
	src := PRODUCTION_SOURCES[0]
	testing.expect(t, contains(src, "@(private, rodata)\nRUN_OPTIONS :="), "RUN_OPTIONS private rodata")
	testing.expect(t, contains(src, "@(private, rodata)\nTOP_OPTIONS :="), "TOP_OPTIONS private rodata")
	helpers := [?]string {
		"@(private)\nrun_spec :: proc",
		"@(private)\ntop_spec :: proc",
		"@(private)\nusage_decision :: proc",
		"@(private)\ndecide_top :: proc",
		"@(private)\nfind_item :: proc",
		"@(private)\nabsolute :: proc",
		"@(private)\ndecide_run :: proc",
	}
	for h in helpers {
		testing.expectf(t, contains(src, h), "helper not private: %s", h)
	}
	// The consent option is still a value-less flag.
	testing.expect_value(t, RUN_OPTIONS[OPT_AUTHORIZE].long, "authorize-launch")
	testing.expect_value(t, RUN_OPTIONS[OPT_AUTHORIZE].arity, cliargs.Arity.Flag)
}

// --- F5: the detail line follows every failing dispatched run -----------------------

@(test)
test_execute_unverified_without_reason_prints_detail :: proc(t: ^testing.T) {
	o := ok_outcome()
	o.stop = .Absent
	o.unknown_outcome = true
	run_with(t, o, 1, "noko: detail: reason=None kind=")

	o = ok_outcome()
	o.cleanup_failed = true
	run_with(t, o, 1, "noko: detail: reason=None kind=")
}

@(test)
test_stdin_poll_uses_original_deadline :: proc(t: ^testing.T) {
	// Simulate time spent setting fd flags after the caller's clock sample.
	wait, live := stdin_poll_wait(110, 109)
	testing.expect(t, live)
	testing.expect_value(t, wait, u64(1))
	wait, live = stdin_poll_wait(110, 110)
	testing.expect(t, !live)
	testing.expect_value(t, wait, u64(0))
}

@(test)
test_execute_codex_late_cancel_withholds_answer :: proc(t: ^testing.T) {
 args := []string{"ai", "run", "--authorize-launch", "--codex", "/c", "--workdir", "/w", "--home", "/w/h", "--model", "gpt-test-1", "--trusted-profile", "--", "p"}
 p := new_probe()
 p.cancel_on_run = true
 code := execute(args, host_of(&p), context.allocator)
 testing.expect_value(t, code, 130)
 testing.expect_value(t, p.runs, 1)
 testing.expect_value(t, out_of(&p), "")
}

@(test)
test_settle_once :: proc(t: ^testing.T) {
 m := Machine{phase = .Running, launches = 1}
 ledger: agentusage.Ledger
 buf: [514]u8
 outcome := adapter.Step_Outcome{turn_completed = true, stop = .Completed, evidence = adapter.ALL_EVIDENCE, result_text = "ok"}
 line := settle(&m, &ledger, .Claude_Code, true, outcome, false, buf[:])
 testing.expect(t, len(line) > 0)
 testing.expect_value(t, m.stop, Stop.Completed)
 before := m
 testing.expect_value(t, settle(&m, &ledger, .Claude_Code, true, outcome, false, buf[:]), "")
 testing.expect(t, m == before)
}

@(test)
test_settle_usage_snapshot_and_refusal :: proc(t: ^testing.T) {
 routes := [2]adapter.Route{.Claude_Code, .Codex}
 for route in routes {
  m := Machine{phase = .Running, launches = 1}
  ledger: agentusage.Ledger
  buf: [514]u8
  outcome := adapter.Step_Outcome{turn_completed = true, stop = .Completed, evidence = adapter.ALL_EVIDENCE, result_text = "ok"}
  outcome.usage = agent.Usage{present = {.Input, .Cached_Input, .Cost_USD}, input_tokens = 9, cached_input_tokens = 2, cost_usd = 0.25}
  line := settle(&m, &ledger, route, true, outcome, false, buf[:])
  expected := "noko: claude usage serial=1 input=9 output=? cached=2 total=? reasoning=? window=? cost_usd=0.250000000\n"
  if route == .Codex { expected = "noko: codex usage serial=1 input=9 output=? cached=2 total=? reasoning=? window=? cost_usd=0.250000000\n" }
  testing.expect_value(t, line, expected)
  bad := Machine{phase = .Running, launches = 1}
  bad_ledger: agentusage.Ledger
  outcome.usage.cost_usd = -1
  testing.expect_value(t, settle(&bad, &bad_ledger, route, true, outcome, false, buf[:]), "")
  testing.expect_value(t, bad.stop, Stop.Unverified)
  testing.expect_value(t, bad.stdout, Stdout_Kind.None)
 }
}
