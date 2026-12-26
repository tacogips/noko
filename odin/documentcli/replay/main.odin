// Replays Quint traces of odin/documentcli/model.qnt through production code: the real
// catalog resolve, the real `execute` with a counting host (admission, root authority and
// the single dispatch) and the real Anydoc `advance`. Expected values come only from the
// trace. Every row compares the state, the previous state and the effect field by field.
// Run with trace paths as arguments.
package main

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import q "../../../vendor/raven/quint-odin"
import ad "../../anydoc"
import catalog "../../connectors/catalog"
import dc ".."

Expected_State :: struct {
	phase, policy, op, scenario, root, refusal: string,
	total, completed, succeeded, failed:       u64,
	opens, runs:                               u64,
}

Action :: struct {
	kind, op, scenario, root, policy: string,
	cancel:                           bool,
	total:                            u64,
}

Expected :: struct {
	st, prev: Expected_State,
	eff:      string,
}

// A refusal code kept by value. The text it is read from lives only for one step.
REFUSAL_BYTES :: 64

Refusal_Code :: struct {
	bytes: [REFUSAL_BYTES]u8,
	len:   int,
}

// false: the code does not fit, and `dst` is unchanged.
keep_refusal :: proc(dst: ^Refusal_Code, code: string) -> bool {
	if len(code) > len(dst.bytes) {return false}
	dst.len = copy(dst.bytes[:], code)
	return true
}

// lifetime: the result borrows `c`.
code_of :: proc(c: ^Refusal_Code) -> string {
	return string(c.bytes[:c.len])
}

Replay_State :: struct {
	cfg:                    Action,
	st, prev:               ad.State,
	pre, prev_pre:          string, // phase before the batch machine runs, else empty
	refusal, prev_refusal:  Refusal_Code,
	opens, runs:            u64,
	prev_opens, prev_runs:  u64,
	probe_calls:            int, // host calls seen while admitting
	eff:                    string,
	started:                bool,
}

inits, steps: int

bad :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

num :: proc(r: q.Record, field: string) -> (u64, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), u64)
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"st", "prev", "inp", "eff"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"kind", "cancel", "op", "scenario", "root", "policy", "total"}) or_return
	v.kind = q.expect_string(q.field_value(r, "kind")) or_return
	v.cancel = q.expect_bool(q.field_value(r, "cancel")) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.scenario = q.expect_string(q.field_value(r, "scenario")) or_return
	v.root = q.expect_string(q.field_value(r, "root")) or_return
	v.policy = q.expect_string(q.field_value(r, "policy")) or_return
	v.total = num(r, "total") or_return
	if v.total > 3 {return {}, bad("total outside model")}
	return v, nil
}

decode_state :: proc(row: q.Record, name: string) -> (s: Expected_State, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, name)) or_return
	q.require_exact_fields(r, {"phase", "policy", "total", "completed", "succeeded", "failed", "op", "scenario", "root", "refusal", "opens", "runs"}) or_return
	s.phase = q.expect_string(q.field_value(r, "phase")) or_return
	s.policy = q.expect_string(q.field_value(r, "policy")) or_return
	s.op = q.expect_string(q.field_value(r, "op")) or_return
	s.scenario = q.expect_string(q.field_value(r, "scenario")) or_return
	s.root = q.expect_string(q.field_value(r, "root")) or_return
	s.refusal = q.expect_string(q.field_value(r, "refusal")) or_return
	s.total = num(r, "total") or_return
	s.completed = num(r, "completed") or_return
	s.succeeded = num(r, "succeeded") or_return
	s.failed = num(r, "failed") or_return
	s.opens = num(r, "opens") or_return
	s.runs = num(r, "runs") or_return
	return s, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	e.st = decode_state(row, "st") or_return
	e.prev = decode_state(row, "prev") or_return
	e.eff = q.expect_string(q.field_value(row, "eff")) or_return
	return e, nil
}

policy_of :: proc(name: string) -> (ad.Policy, bool) {
	switch name {
	case "Stop":
		return .Stop, true
	case "Continue":
		return .Continue, true
	}
	return .Stop, false
}

kind_of :: proc(name: string) -> (ad.Event_Kind, bool) {
	switch name {
	case "Poll":
		return .Poll, true
	case "Commit_Ok":
		return .Commit_Ok, true
	case "Commit_Failed":
		return .Commit_Failed, true
	}
	return .Poll, false
}

// ---- a counting host -------------------------------------------------------------------

Counting :: struct {
	opens, checks, runs, closes, outs: int,
	open_fail, child_fail:             dc.Root_Failure,
	err:                               [dynamic]u8,
}

counting_host :: proc(cnt: ^Counting) -> dc.Host {
	return dc.Host {
		ctx = cnt,
		open_root = proc(ctx: rawptr, root: string) -> (i32, dc.Root_Failure) {
			c := (^Counting)(ctx)
			c.opens += 1
			if c.open_fail != .None {return -1, c.open_fail}
			return 7, .None
		},
		check_children = proc(ctx: rawptr, fd: i32, names: []string) -> dc.Root_Failure {
			c := (^Counting)(ctx)
			c.checks += 1
			return c.child_fail
		},
		run = proc(ctx: rawptr, req: ^ad.Request, fd: i32, allocator: runtime.Allocator) -> (ad.Batch, ad.Reject, dc.Run_Failure) {
			c := (^Counting)(ctx)
			c.runs += 1
			b, ok := ad.batch_make(len(req.names), 0, allocator)
			if !ok {return {}, .Allocation, .None}
			for i in 0 ..< len(req.names) {
				b.items[i] = ad.Item{format = .Csv, input_bytes = 1}
			}
			b.completed, b.succeeded, b.reason = len(req.names), len(req.names), .Complete
			return b, .None, .None
		},
		close = proc(ctx: rawptr, fd: i32) -> bool {
			c := (^Counting)(ctx)
			c.closes += 1
			return true
		},
		write_out = proc(ctx: rawptr, data: []u8) -> bool {
			c := (^Counting)(ctx)
			c.outs += 1
			return true
		},
		write_err = proc(ctx: rawptr, text: string) {
			c := (^Counting)(ctx)
			append(&c.err, ..transmute([]u8)text)
		},
	}
}

verb_of :: proc(op: string) -> string {
	return op == "Detect" ? "detect" : "convert"
}

// Map production stderr to the model's refusal vocabulary. The result is a literal, or
// borrows `err` or the temporary allocator: keep_refusal stores it before the step ends.
refusal_of_stderr :: proc(err: string) -> string {
	if !strings.has_suffix(err, "\n") {return "?"}
	line := err[:len(err) - 1]
	if line == "noko: document: usage: syntax" {return "usage"}
	if strings.has_prefix(line, "noko: document: refused: rejected: ") {
		return fmt.tprintf("rejected:%s", line[len("noko: document: refused: rejected: "):])
	}
	if strings.has_prefix(line, "noko: document: refused: ") {
		return line[len("noko: document: refused: "):]
	}
	if strings.has_prefix(line, "noko: document: root: ") {
		return fmt.tprintf("root:%s", line[len("noko: document: root: "):])
	}
	return "?"
}

// Admission through production. Returns the refusal in the model's vocabulary, "none" when
// admitted, and the number of host calls made.
probe_admission :: proc(cfg: Action) -> (refusal: string, calls: int) {
	verb := verb_of(cfg.op)
	id, req, res := catalog.ID_CONVERT, catalog.Request_Tag.Convert_Request, catalog.Result_Tag.Markdown
	if cfg.op == "Detect" {id, req, res = catalog.ID_DETECT, .Detect_Request, .Classification}
	direct := catalog.Environment_Facts {
		platform = .Darwin,
		granted  = {.Read_Private_Directory},
	}
	extra: [1]catalog.Arg
	extra_n := 0
	version := catalog.VERSION
	storage: [8]string
	switch cfg.scenario {
	case "id", "version", "tags", "platform", "scope", "unknown", "override":
		switch cfg.scenario {
		case "id":
			id = "noko.document.other"
		case "version":
			version = 2
		case "tags":
			req = .None
		case "platform":
			direct.platform = .Linux
		case "scope":
			direct.granted = {.Read_Private_Directory, .Network}
		case "unknown":
			extra[0], extra_n = catalog.Arg{field = .Unknown}, 1
		case "override":
			extra[0], extra_n = catalog.Arg{field = .Shell, text = "sh"}, 1
		}
		args := make([dynamic]catalog.Arg, context.temp_allocator)
		append(&args, catalog.Arg{field = .File, text = "a.csv"})
		append(&args, ..extra[:extra_n])
		r := catalog.resolve(id, version, req, res, args[:], direct, storage[:])
		switch r.refusal {
		case .None:
			return "none", 0
		case .Unknown_Id:
			return "unknown_id", 0
		case .Unsupported_Version:
			return "unsupported_version", 0
		case .Tag_Mismatch:
			return "tag_mismatch", 0
		case .Platform_Unavailable:
			return "platform_unavailable", 0
		case .Scope_Mismatch:
			return "scope_mismatch", 0
		case .Unknown_Field:
			return "unknown_field", 0
		case .Override:
			return "override", 0
		case .Bad_Table, .No_Grant, .Duplicate_Field, .Wrong_Operation, .Bad_Value, .Batch_Length, .Rejected:
			return "?", 0
		}
		return "?", 0
	}
	argv := make([dynamic]string, context.temp_allocator)
	append(&argv, verb, "--authorize-read", "--directory", "/d", "--file", "a.csv")
	switch cfg.scenario {
	case "grant":
		clear(&argv)
		append(&argv, verb, "--directory", "/d", "--file", "a.csv")
	case "duplicate":
		append(&argv, "--policy", "stop", "--policy", "continue")
	case "wrong_op":
		append(&argv, "--max-output-kib", "1")
	case "value":
		append(&argv, "--max-input-kib", "250001")
	case "length":
		clear(&argv)
		append(&argv, verb, "--authorize-read", "--directory", "/d")
	case "count":
		clear(&argv)
		append(&argv, verb, "--authorize-read", "--directory", "/d")
		for n in ([]string{"a0", "a1", "a2", "a3", "a4", "a5", "a6", "a7", "a8", "a9", "aa"}) {
			append(&argv, "--file", n)
		}
	case "name":
		append(&argv, "--file", "a/b")
	case "dup_name":
		append(&argv, "--file", "a.csv")
	case "directory":
		argv[3] = "relative"
	case "usage":
		append(&argv, "--bogus")
	case "ok":
	}
	c := Counting {
		open_fail = .Open,
	}
	c.err = make([dynamic]u8, context.temp_allocator)
	code := dc.execute(argv[:], counting_host(&c))
	calls = c.opens + c.checks + c.runs + c.closes + c.outs
	if c.opens == 1 && code == 1 {return "none", calls}
	return refusal_of_stderr(string(c.err[:])), calls
}

// Root authority and the single dispatch through production `execute`.
probe_open :: proc(cfg: Action) -> (refusal: string, opens, runs: u64) {
	c := Counting{}
	c.err = make([dynamic]u8, context.temp_allocator)
	switch cfg.root {
	case "open":
		c.open_fail = .Open
	case "alias":
		c.open_fail = .Alias
	case "not_local":
		c.open_fail = .Not_Local
	case "acl":
		c.open_fail = .Acl
	case "indeterminate":
		c.open_fail = .Indeterminate
	case "child_alias":
		c.child_fail = .Alias
	case "child_acl":
		c.child_fail = .Acl
	}
	argv := make([dynamic]string, context.temp_allocator)
	append(&argv, verb_of(cfg.op), "--authorize-read", "--directory", "/d", "--policy", cfg.policy == "Stop" ? "stop" : "continue")
	names := [3]string{"a0", "a1", "a2"}
	for i in 0 ..< int(cfg.total) {
		append(&argv, "--file", names[i])
	}
	code := dc.execute(argv[:], counting_host(&c))
	if c.opens != c.closes + (c.open_fail != .None ? 1 : 0) {return "?", u64(c.opens), u64(c.runs)}
	if cfg.root == "ok" {
		if code != 0 {return "?", u64(c.opens), u64(c.runs)}
		return "none", u64(c.opens), u64(c.runs)
	}
	return refusal_of_stderr(string(c.err[:])), u64(c.opens), u64(c.runs)
}

apply_init :: proc(s: ^Replay_State, a: Action) -> bool {
	if a.kind != "Init" {return false}
	policy, ok := policy_of(a.policy)
	if !ok {return false}
	s^ = {}
	s.cfg = a
	s.st = ad.state_init(policy, u32(a.total))
	s.prev = s.st
	s.pre, s.prev_pre = "Start", "Start"
	keep_refusal(&s.refusal, "none") or_return
	s.prev_refusal = s.refusal
	s.eff = "None"
	s.started = true
	inits += 1
	return true
}

apply_step :: proc(s: ^Replay_State, a: Action) -> bool {
	if !s.started {return false}
	s.prev, s.prev_pre = s.st, s.pre
	s.prev_refusal, s.prev_opens, s.prev_runs = s.refusal, s.opens, s.runs
	steps += 1
	switch a.kind {
	case "Admit":
		s.eff = "None"
		if s.pre != "Start" {return true}
		r, calls := probe_admission(s.cfg)
		s.probe_calls = calls
		if r != "none" {
			keep_refusal(&s.refusal, r) or_return
			s.pre, s.eff = "Refused", "Refuse"
		} else {
			s.pre, s.eff = "Admitted", "Admitted"
		}
		return true
	case "Open":
		s.eff = "None"
		if s.pre != "Admitted" {return true}
		r, opens, runs := probe_open(s.cfg)
		s.opens, s.runs = opens, runs
		if r != "none" {
			keep_refusal(&s.refusal, r) or_return
			s.pre, s.eff = "Root_Failed", "Root_Failed"
		} else {
			s.pre, s.eff = "", "Dispatch"
		}
		return true
	}
	kind, ok := kind_of(a.kind)
	if !ok {return false}
	if s.pre != "" {
		s.eff = "None"
		return true
	}
	eff: ad.Effect
	s.st, eff = ad.advance(s.st, ad.Event{kind = kind, cancel = a.cancel})
	s.eff = fmt.tprint(eff)
	return true
}

phase_of :: proc(pre: string, st: ad.State) -> string {
	if pre != "" {return pre}
	return fmt.tprint(st.phase)
}

cmp_state :: proc(diffs: ^[dynamic]q.Field_Diff, label: string, want: Expected_State, cfg: Action, pre: string, st: ad.State, refusal: string, opens, runs: u64) -> bool {
	ok := q.check_field(diffs, fmt.tprintf("%s.phase", label), want.phase, phase_of(pre, st))
	ok = q.check_field(diffs, fmt.tprintf("%s.policy", label), want.policy, fmt.tprint(st.policy)) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.op", label), want.op, cfg.op) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.scenario", label), want.scenario, cfg.scenario) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.root", label), want.root, cfg.root) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.refusal", label), want.refusal, refusal) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.total", label), want.total, u64(st.total)) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.completed", label), want.completed, u64(st.completed)) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.succeeded", label), want.succeeded, u64(st.succeeded)) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.failed", label), want.failed, u64(st.failed)) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.opens", label), want.opens, opens) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.runs", label), want.runs, runs) && ok
	return ok
}

compare :: proc(s: ^Replay_State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := cmp_state(diffs, "st", e.st, s.cfg, s.pre, s.st, code_of(&s.refusal), s.opens, s.runs)
	ok = cmp_state(diffs, "prev", e.prev, s.cfg, s.prev_pre, s.prev, code_of(&s.prev_refusal), s.prev_opens, s.prev_runs) && ok
	ok = q.check_field(diffs, "eff", e.eff, s.eff) && ok
	// A refused call made no host call at all; an admitted one reached the host.
	if s.pre == "Refused" || s.pre == "Admitted" {
		switch s.cfg.scenario {
		case "id", "version", "tags", "platform", "scope", "unknown", "override":
			ok = q.check_field(diffs, "admission.host_calls", u64(0), u64(s.probe_calls)) && ok
		case:
			want := u64(0)
			if s.pre == "Admitted" {want = 1}
			ok = q.check_field(diffs, "admission.reached_host", want, u64(s.probe_calls > 0 ? 1 : 0)) && ok
		}
	}
	return ok
}

action_name :: proc(a: Action) -> string {return a.kind}

cleanup :: proc(s: ^Replay_State) {
	s^ = {}
}

main :: proc() {
	driver := q.Driver(Replay_State, Expected, Action){
		name = "documentcli", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if inits == 0 || steps == 0 {
		fmt.eprintln("documentcli replay: no trace rows were replayed")
		os.exit(1)
	}
	fmt.printf("documentcli replay ok: %d traces, %d steps\n", inits, steps)
}
