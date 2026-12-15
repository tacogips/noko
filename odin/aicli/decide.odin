package aicli

// Pure routing, option tables and decoding (design sections 3 and 5).
//
// `decide` is total, allocates nothing and performs no effect. `Consent.Granted`
// is written in exactly one place (`run_request`), and only from the parsed
// `--authorize-launch` item. The opaque tail after `--` and stdin never pass
// through cliargs.parse, so no prompt byte can grant consent.

import "../adapter"
import "../cliargs"

@(private) OPT_AUTHORIZE    :: 0
@(private) OPT_CLAUDE       :: 1
@(private) OPT_WORKDIR      :: 2
@(private) OPT_HOME         :: 3
@(private) OPT_MODEL        :: 4
@(private) OPT_DEADLINE     :: 5
@(private) OPT_PROMPT_STDIN :: 6

@(private) OPT_VERSION :: 0

// Seven non-repeatable options and zero positionals give at most 7 items.
@(private, rodata)
RUN_OPTIONS := [RUN_ITEMS]cliargs.Option_Spec {
	{long = "authorize-launch", arity = .Flag},
	{long = "claude", arity = .Value},
	{long = "workdir", arity = .Value},
	{long = "home", arity = .Value},
	{long = "model", arity = .Value},
	{long = "deadline-ms", arity = .Value},
	{long = "prompt-stdin", arity = .Flag},
}

@(private, rodata)
TOP_OPTIONS := [1]cliargs.Option_Spec{{long = "version", arity = .Flag}}

@(private)
run_spec :: proc "contextless" () -> cliargs.Command_Spec {
	return cliargs.Command_Spec{options = RUN_OPTIONS[:], remote = {}, max_positionals = 0}
}

@(private)
top_spec :: proc "contextless" () -> cliargs.Command_Spec {
	return cliargs.Command_Spec{options = TOP_OPTIONS[:], remote = {}, max_positionals = 2}
}

@(private)
usage_decision :: proc "contextless" (s: Stop) -> Decision {
	return Decision{kind = .Usage, stop = s}
}

// Section 3.1. Byte-exact, no trimming. `buf` needs at least RUN_ITEMS items.
decide :: proc(args: []string, buf: []cliargs.Item) -> Decision {
	if len(args) >= 2 && args[0] == "ai" && args[1] == "run" {
		return decide_run(args[2:], buf)
	}
	return decide_top(args, buf)
}

@(private)
decide_top :: proc(args: []string, buf: []cliargs.Item) -> Decision {
	spec := top_spec()
	p := cliargs.parse(args, spec, buf)
	switch p.outcome {
	case .Reject:
		return Decision{kind = .Usage, stop = .Syntax, diag = p.diag, offset = 0}
	case .Help:
		return Decision{kind = .Help, stop = .Help}
	case .Dispatch:
	}
	if len(p.items) == 1 && !p.has_terminator && p.items[0].kind == .Flag && p.items[0].opt == OPT_VERSION {
		return Decision{kind = .Version, stop = .Version}
	}
	return usage_decision(.Unknown_Command)
}

@(private)
find_item :: proc "contextless" (items: []cliargs.Item, opt: int) -> (item: cliargs.Item, found: bool) {
	for it in items {
		if int(it.opt) == opt && it.kind != .Positional {
			return it, true
		}
	}
	return {}, false
}

@(private)
absolute :: proc "contextless" (s: string) -> bool {
	return len(s) > 0 && s[0] == '/'
}

@(private)
decide_run :: proc(tail: []string, buf: []cliargs.Item) -> Decision {
	spec := run_spec()
	p := cliargs.parse(tail, spec, buf)
	switch p.outcome {
	case .Reject:
		return Decision{kind = .Usage, stop = .Syntax, diag = p.diag, offset = 2}
	case .Help:
		return Decision{kind = .Help, stop = .Help}
	case .Dispatch:
	}
	if p.target != .Local {
		return usage_decision(.Internal)
	}
	_, has_consent := find_item(p.items, OPT_AUTHORIZE)
	if !has_consent {
		return usage_decision(.Consent_Required)
	}
	claude, has_claude := find_item(p.items, OPT_CLAUDE)
	if !has_claude {
		return usage_decision(.Executable_Required)
	}
	if !absolute(claude.value) {
		return usage_decision(.Executable_Not_Absolute)
	}
	workdir, has_workdir := find_item(p.items, OPT_WORKDIR)
	if !has_workdir {
		return usage_decision(.Workdir_Required)
	}
	if !absolute(workdir.value) {
		return usage_decision(.Workdir_Not_Absolute)
	}
	home, has_home := find_item(p.items, OPT_HOME)
	if !has_home {
		return usage_decision(.Home_Required)
	}
	if !absolute(home.value) {
		return usage_decision(.Home_Not_Absolute)
	}
	model, has_model := find_item(p.items, OPT_MODEL)
	if has_model && len(model.value) == 0 {
		return usage_decision(.Model_Empty)
	}
	deadline_ms: u64 = DEFAULT_DEADLINE_MS
	deadline, has_deadline := find_item(p.items, OPT_DEADLINE)
	if has_deadline {
		ms, ok := parse_deadline(deadline.value)
		if !ok {
			return usage_decision(.Deadline_Invalid)
		}
		deadline_ms = ms
	}
	_, has_stdin := find_item(p.items, OPT_PROMPT_STDIN)
	if has_stdin && p.has_terminator {
		return usage_decision(.Prompt_Conflict)
	}
	if !has_stdin && !p.has_terminator {
		return usage_decision(.Prompt_Required)
	}
	if p.has_terminator && len(p.rest) != 1 {
		return usage_decision(.Prompt_Arity)
	}
	if p.has_terminator && len(p.rest[0]) > MAX_PROMPT_BYTES {
		return usage_decision(.Prompt_Too_Large)
	}

	// The only place that writes Consent.Granted.
	req := Request {
		consent     = .Granted,
		executable  = claude.value,
		working_dir = workdir.value,
		home        = home.value,
		model       = model.value, // "" when absent: find_item returned a zero Item
		deadline_ms = deadline_ms,
		source      = .Stdin,
	}
	if p.has_terminator {
		req.source = .Literal
		req.prompt = p.rest[0]
	}
	return Decision{kind = .Run, request = req}
}

// Section 3.3: 1 to 8 ASCII digits, no leading zero, value at most
// adapter.MAX_DEADLINE_MS. Eight digits cannot overflow u64.
parse_deadline :: proc "contextless" (s: string) -> (ms: u64, ok: bool) {
	if len(s) == 0 || len(s) > 8 || s[0] == '0' {
		return 0, false
	}
	v: u64
	for k in 0 ..< len(s) {
		c := s[k]
		if c < '0' || c > '9' {
			return 0, false
		}
		v = v * 10 + u64(c - '0')
	}
	if v > adapter.MAX_DEADLINE_MS {
		return 0, false
	}
	return v, true
}

// ok iff elapsed < budget; then 1 <= ms <= budget and ms == budget - elapsed.
remaining_ms :: proc "contextless" (budget_ms, elapsed_ms: u64) -> (ms: u64, ok: bool) {
	if elapsed_ms < budget_ms {
		return budget_ms - elapsed_ms, true
	}
	return 0, false
}
