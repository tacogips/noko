package main

// ITF replay runner for odin/aicli/aicli.qnt (design.md section 12).
//
// Trace text is untrusted data. Every name is decoded to an enum or to an index
// into a static table, and an unknown name is a decode fault with a fixed
// message. Nothing from a trace is printed or retained.
//
// Applying an action uses production code only: the replay builds a real argv
// from the decoded facts out of a static table, calls aicli.decide on it and
// aicli.machine_decide with the result, or runs the matching machine procedure
// on the decoded inputs. Actual observables are read only from `State` and from
// production procedures. No expected field is ever written into `State`, and no
// expected value selects an actual one.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:reflect"
import q "../../../vendor/raven/quint-odin"
import aicli ".."
import adapter "../../adapter"
import cliargs "../../cliargs"

STATE_VARS := [?]string {
	"inp", "phase", "stop", "exitCode", "launches", "stdinReads", "stdout", "consent", "source",
	"reason", "limitMs", "faults", "code", "dcode", "reqOk", "promptLen", "deadlineMs", "hist",
}
INP_FIELDS := [?]string{"op", "cmd", "status", "bytes", "cancelled", "budget", "elapsed", "view", "late", "ok"}
CMD_FIELDS := [?]string {
	"route", "fault", "help", "version", "consent", "exe", "wd", "home", "model", "deadline",
	"stdinFlag", "term", "rest", "promptText",
}
VIEW_FIELDS := [?]string{"reason", "stop", "evidence", "turn", "cleanup", "unknown", "text"}

// The replay's own static argument strings.
EXE_OK :: "/opt/claude"
WD_OK :: "/work"
HOME_OK :: "/home/u"
MODEL_OK :: "sonnet"
PROMPT_TEXTS := [4]string{"hello", "--authorize-launch", "--help", "SYNTHETIC-CLI-MARKER"}
RESULT_TEXTS := [3]string{"", "a", "ab"}

Op :: enum u8 {
	Init,
	Reset,
	Check,
	Decide,
	Stdin,
	Fail,
	Dispatch,
	Outcome,
	Written,
}

Route :: enum u8 {
	top,
	run,
}

Fault :: enum u8 {
	None,
	unknown,
	duplicate,
	remote,
	allRemotes,
	missingValue,
	flagLike,
	flagValue,
	helpValue,
	stray,
}

Prompt_Text :: enum u8 {
	plain,
	consent,
	help,
	marker,
}

Cmd_In :: struct {
	route:                        Route,
	fault:                        Fault,
	help, version, consent:       bool,
	exe, wd, home, model, deadline: int,
	stdin_flag, term:             bool,
	rest:                         int,
	prompt:                       Prompt_Text,
}

View_In :: struct {
	reason:                                    adapter.Reason,
	stop:                                      adapter.Stop_Class,
	evidence, turn, cleanup, unknown:          bool,
	text:                                      int,
}

Action :: struct {
	op:        Op,
	cmd:       Cmd_In,
	status:    aicli.Stdin_Status,
	bytes:     i64,
	cancelled: bool,
	budget:    i64,
	elapsed:   i64,
	view:      View_In,
	late:      bool,
	ok:        bool,
}

Expected :: struct {
	phase, stop, stdout, consent, source, reason, code: string,
	exit_code, launches, stdin_reads, limit_ms, faults: i64,
	prompt_len, deadline_ms:                            i64,
	req_ok:                                             bool,
}

State :: struct {
	m:        aicli.Machine,
	items:    [aicli.RUN_ITEMS]cliargs.Item,
	argv:     [24]string, // static strings only
	argc:     int,
	last:     aicli.Decision, // the accepted decision of this process
	last_cmd: Cmd_In,
}

// --- decoding ---------------------------------------------------------------------

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

get_int :: proc(r: q.Record, name: string) -> (v: i64, err: q.Decode_Error) {
	n, e := q.expect_int(q.field_value(r, name), i64)
	if e != nil {
		return 0, q.in_field(e, name)
	}
	return n, nil
}

get_small :: proc(r: q.Record, name: string, hi: int) -> (v: int, err: q.Decode_Error) {
	n := get_int(r, name) or_return
	if n < 0 || n > i64(hi) {
		return 0, fault("number out of range")
	}
	return int(n), nil
}

get_str :: proc(r: q.Record, name: string) -> (v: string, err: q.Decode_Error) {
	s, e := q.expect_string(q.field_value(r, name))
	if e != nil {
		return "", q.in_field(e, name)
	}
	return s, nil
}

get_bool :: proc(r: q.Record, name: string) -> (v: bool, err: q.Decode_Error) {
	b, e := q.expect_bool(q.field_value(r, name))
	if e != nil {
		return false, q.in_field(e, name)
	}
	return b, nil
}

get_record :: proc(r: q.Record, name: string) -> (v: q.Record, err: q.Decode_Error) {
	rec, e := q.expect_record(q.field_value(r, name))
	if e != nil {
		return nil, q.in_field(e, name)
	}
	return rec, nil
}

// Decode a trace name to an enum without echoing it.
enum_of :: proc($E: typeid, s: string, detail: string) -> (E, q.Decode_Error) {
	v, ok := reflect.enum_from_name(E, s)
	if !ok {
		return {}, fault(detail)
	}
	return v, nil
}

op_of :: proc(s: string) -> (Op, q.Decode_Error) {
	switch s {
	case "init":     return .Init, nil
	case "reset":    return .Reset, nil
	case "check":    return .Check, nil
	case "decide":   return .Decide, nil
	case "stdin":    return .Stdin, nil
	case "fail":     return .Fail, nil
	case "dispatch": return .Dispatch, nil
	case "outcome":  return .Outcome, nil
	case "written":  return .Written, nil
	}
	return .Check, fault("unknown operation")
}

decode_cmd :: proc(r: q.Record) -> (c: Cmd_In, err: q.Decode_Error) {
	q.require_exact_fields(r, CMD_FIELDS[:]) or_return
	route := get_str(r, "route") or_return
	c.route = enum_of(Route, route, "unknown route") or_return
	flt := get_str(r, "fault") or_return
	c.fault = enum_of(Fault, flt, "unknown fault") or_return
	c.help = get_bool(r, "help") or_return
	c.version = get_bool(r, "version") or_return
	c.consent = get_bool(r, "consent") or_return
	c.exe = get_small(r, "exe", 2) or_return
	c.wd = get_small(r, "wd", 2) or_return
	c.home = get_small(r, "home", 2) or_return
	c.model = get_small(r, "model", 2) or_return
	c.deadline = get_small(r, "deadline", 2) or_return
	c.stdin_flag = get_bool(r, "stdinFlag") or_return
	c.term = get_bool(r, "term") or_return
	c.rest = get_small(r, "rest", 2) or_return
	pt := get_str(r, "promptText") or_return
	c.prompt = enum_of(Prompt_Text, pt, "unknown prompt text") or_return
	return
}

decode_view :: proc(r: q.Record) -> (v: View_In, err: q.Decode_Error) {
	q.require_exact_fields(r, VIEW_FIELDS[:]) or_return
	reason := get_str(r, "reason") or_return
	v.reason = enum_of(adapter.Reason, reason, "unknown reason") or_return
	stop := get_str(r, "stop") or_return
	v.stop = enum_of(adapter.Stop_Class, stop, "unknown stop class") or_return
	v.evidence = get_bool(r, "evidence") or_return
	v.turn = get_bool(r, "turn") or_return
	v.cleanup = get_bool(r, "cleanup") or_return
	v.unknown = get_bool(r, "unknown") or_return
	v.text = get_small(r, "text", 2) or_return
	return
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := get_record(row, "inp") or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	op := get_str(inp, "op") or_return
	act.op = op_of(op) or_return
	cmd := get_record(inp, "cmd") or_return
	act.cmd = decode_cmd(cmd) or_return
	status := get_str(inp, "status") or_return
	act.status = enum_of(aicli.Stdin_Status, status, "unknown stdin status") or_return
	act.bytes = get_int(inp, "bytes") or_return
	act.cancelled = get_bool(inp, "cancelled") or_return
	act.budget = get_int(inp, "budget") or_return
	act.elapsed = get_int(inp, "elapsed") or_return
	view := get_record(inp, "view") or_return
	act.view = decode_view(view) or_return
	act.late = get_bool(inp, "late") or_return
	act.ok = get_bool(inp, "ok") or_return
	if act.bytes < 0 || act.budget < 0 || act.elapsed < 0 {
		return act, fault("negative input number")
	}
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	// Expected names are validated against the production enums so that an
	// arbitrary trace string can never reach a diagnostic.
	e.phase = get_str(row, "phase") or_return
	_ = enum_of(aicli.Phase, e.phase, "unknown expected phase") or_return
	e.stop = get_str(row, "stop") or_return
	_ = enum_of(aicli.Stop, e.stop, "unknown expected stop") or_return
	e.exit_code = get_int(row, "exitCode") or_return
	e.launches = get_int(row, "launches") or_return
	e.stdin_reads = get_int(row, "stdinReads") or_return
	e.stdout = get_str(row, "stdout") or_return
	_ = enum_of(aicli.Stdout_Kind, e.stdout, "unknown expected stdout") or_return
	e.consent = get_str(row, "consent") or_return
	_ = enum_of(aicli.Consent, e.consent, "unknown expected consent") or_return
	e.source = get_str(row, "source") or_return
	_ = enum_of(aicli.Prompt_Source, e.source, "unknown expected source") or_return
	e.reason = get_str(row, "reason") or_return
	_ = enum_of(adapter.Reason, e.reason, "unknown expected reason") or_return
	e.limit_ms = get_int(row, "limitMs") or_return
	e.faults = get_int(row, "faults") or_return
	e.code = get_str(row, "code") or_return
	if e.code != "None" {
		_ = enum_of(cliargs.Code, e.code, "unknown expected code") or_return
	}
	e.req_ok = get_bool(row, "reqOk") or_return
	e.prompt_len = get_int(row, "promptLen") or_return
	e.deadline_ms = get_int(row, "deadlineMs") or_return
	if e.launches < 0 || e.stdin_reads < 0 || e.limit_ms < 0 || e.faults < 0 || e.prompt_len < 0 || e.deadline_ms < 0 {
		return e, fault("negative expected number")
	}
	if e.exit_code < -1 || e.exit_code > 255 {
		return e, fault("expected exit code out of range")
	}
	return
}

// --- building argv from facts -------------------------------------------------------

push :: proc(s: ^State, words: ..string) {
	for w in words {
		if s.argc < len(s.argv) {
			s.argv[s.argc] = w
			s.argc += 1
		}
	}
}

// The fault's tokens come first so that it is the first error the scanner sees.
// missingValue is a trailing --model (the model fact is 0 and there is no --).
build_argv :: proc(s: ^State, c: Cmd_In) -> []string {
	s.argc = 0
	is_run := c.route == .run
	if is_run {
		push(s, "ai", "run")
	}
	switch c.fault {
	case .None, .missingValue:
	case .unknown:
		push(s, "--bogus")
	case .duplicate:
		if is_run {
			push(s, "--claude", EXE_OK, "--claude", EXE_OK)
		} else {
			push(s, "--version", "--version")
		}
	case .remote:
		push(s, "--remote=prod")
	case .allRemotes:
		push(s, "--all-remotes")
	case .flagLike:
		push(s, "--model", "-x")
	case .flagValue:
		if is_run {
			push(s, "--authorize-launch=yes")
		} else {
			push(s, "--version=1")
		}
	case .helpValue:
		push(s, "--help=1")
	case .stray:
		if is_run {
			push(s, "word")
		} else {
			push(s, "a", "b", "c")
		}
	}
	if is_run {
		if c.help {
			push(s, "--help")
		}
		if c.consent {
			push(s, "--authorize-launch")
		}
		switch c.exe {
		case 0: push(s, "--claude", EXE_OK)
		case 2: push(s, "--claude", "rel/claude")
		}
		switch c.wd {
		case 0: push(s, "--workdir", WD_OK)
		case 2: push(s, "--workdir", "rel/work")
		}
		switch c.home {
		case 0: push(s, "--home", HOME_OK)
		case 2: push(s, "--home", "rel/home")
		}
		switch c.model {
		case 1: push(s, "--model", MODEL_OK)
		case 2: push(s, "--model", "")
		}
		switch c.deadline {
		case 1: push(s, "--deadline-ms", "1500")
		case 2: push(s, "--deadline-ms", "0")
		}
		if c.stdin_flag {
			push(s, "--prompt-stdin")
		}
		if c.term {
			push(s, "--")
			for k in 0 ..< c.rest {
				if k == 0 {
					push(s, PROMPT_TEXTS[int(c.prompt)])
				} else {
					push(s, "extra")
				}
			}
		}
		if c.fault == .missingValue {
			push(s, "--model")
		}
	} else {
		if c.help {
			push(s, "--help")
		}
		if c.version {
			push(s, "--version")
		}
	}
	return s.argv[:s.argc]
}

// --- applying operations ------------------------------------------------------------

do_reset :: proc(s: ^State) {
	s^ = State{}
	s.m = aicli.machine_init()
}

apply_decide :: proc(s: ^State, c: Cmd_In) {
	argv := build_argv(s, c)
	d := aicli.decide(argv, s.items[:])
	if aicli.machine_decide(&s.m, d) {
		s.last = d
		s.last_cmd = c
	}
}

apply_outcome :: proc(s: ^State, v: View_In, late: bool) {
	out := adapter.Step_Outcome {
		reason          = v.reason,
		stop            = v.stop,
		turn_completed  = v.turn,
		cleanup_failed  = v.cleanup,
		unknown_outcome = v.unknown,
		result_text     = RESULT_TEXTS[v.text],
	}
	out.evidence = bit_set[adapter.Evidence;u16]{.Admitted}
	if v.evidence {
		out.evidence = adapter.ALL_EVIDENCE
	}
	_ = aicli.machine_outcome(&s.m, aicli.view_of(out), late)
}

apply :: proc(s: ^State, a: Action) -> bool {
	if a.bytes < 0 || a.budget < 0 || a.elapsed < 0 {
		return false
	}
	switch a.op {
	case .Init, .Reset:
		do_reset(s)
	case .Check:
	case .Decide:
		apply_decide(s, a.cmd)
	case .Stdin:
		_ = aicli.machine_stdin(&s.m, a.status, u64(a.bytes))
	case .Fail:
		_ = aicli.machine_fail(&s.m)
	case .Dispatch:
		_, _ = aicli.machine_dispatch(&s.m, a.cancelled, u64(a.budget), u64(a.elapsed))
	case .Outcome:
		apply_outcome(s, a.view, a.late)
	case .Written:
		_ = aicli.machine_written(&s.m, a.ok)
	}
	return true
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != .Init {
		return false
	}
	do_reset(s)
	return true
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	return apply(s, a)
}

// --- comparison -------------------------------------------------------------------

name :: proc(v: $T) -> string {
	return fmt.tprintf("%v", v)
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	m := &s.m
	exit_actual: i64 = -1
	if code, done := aicli.machine_exit(m); done {
		exit_actual = i64(code)
	}
	code_name := "None"
	if m.stop == .Syntax {
		code_name = name(s.last.diag.code)
	}

	// The accepted decision, compared with the replay's own static argv strings.
	is_run := s.last.kind == .Run
	req := s.last.request
	exe_eq, wd_eq, home_eq, model_eq, prompt_eq := false, false, false, false, false
	prompt_len: i64 = 0
	deadline_ms: i64 = 0
	if is_run {
		want_model := ""
		if s.last_cmd.model == 1 {
			want_model = MODEL_OK
		}
		want_prompt := ""
		if req.source == .Literal {
			want_prompt = PROMPT_TEXTS[int(s.last_cmd.prompt)]
		}
		exe_eq = req.executable == EXE_OK
		wd_eq = req.working_dir == WD_OK
		home_eq = req.home == HOME_OK
		model_eq = req.model == want_model
		prompt_eq = req.prompt == want_prompt
		prompt_len = i64(len(req.prompt))
		deadline_ms = i64(req.deadline_ms)
	}

	ok := q.check_field(diffs, "phase", e.phase, name(m.phase))
	ok = q.check_field(diffs, "stop", e.stop, name(m.stop)) && ok
	ok = q.check_field(diffs, "exit", e.exit_code, exit_actual) && ok
	ok = q.check_field(diffs, "launches", e.launches, i64(m.launches)) && ok
	ok = q.check_field(diffs, "stdinReads", e.stdin_reads, i64(m.stdin_reads)) && ok
	ok = q.check_field(diffs, "stdout", e.stdout, name(m.stdout)) && ok
	ok = q.check_field(diffs, "consent", e.consent, name(m.consent)) && ok
	ok = q.check_field(diffs, "source", e.source, name(m.source)) && ok
	ok = q.check_field(diffs, "reason", e.reason, name(m.reason)) && ok
	ok = q.check_field(diffs, "limitMs", e.limit_ms, i64(m.limit_ms)) && ok
	ok = q.check_field(diffs, "faults", e.faults, i64(m.faults)) && ok
	ok = q.check_field(diffs, "code", e.code, code_name) && ok
	ok = q.check_field(diffs, "reqOk", e.req_ok, is_run) && ok
	ok = q.check_field(diffs, "executable_equal", e.req_ok, exe_eq) && ok
	ok = q.check_field(diffs, "workdir_equal", e.req_ok, wd_eq) && ok
	ok = q.check_field(diffs, "home_equal", e.req_ok, home_eq) && ok
	ok = q.check_field(diffs, "model_equal", e.req_ok, model_eq) && ok
	ok = q.check_field(diffs, "prompt_equal", e.req_ok, prompt_eq) && ok
	ok = q.check_field(diffs, "prompt_len", e.prompt_len, prompt_len) && ok
	ok = q.check_field(diffs, "deadlineMs", e.deadline_ms, deadline_ms) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return name(a.op)
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "aicli",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
