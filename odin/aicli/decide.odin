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
@(private) OPT_USAGE        :: 7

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
	{long = "usage", arity = .Flag},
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

@(private)
has_prefix_str :: proc(s, prefix: string) -> bool {
	return len(s) >= len(prefix) && s[:len(prefix)] == prefix
}

// Section 3.1. Byte-exact, no trimming. `buf` needs at least RUN_ITEMS items
// for the Claude grammar and CODEX_RUN_ITEMS for the Codex grammar.
decide :: proc(args: []string, buf: []cliargs.Item) -> Decision {
	if len(args) >= 2 && args[0] == "ai" && args[1] == "run" {
		tail := args[2:]
		if len(tail) == 1 && tail[0] == "--codex-help" {
			return Decision{kind = .Codex_Help, stop = .Help, codex = true}
		}
		if len(tail) >= 1 && tail[0] == "--codex-help" {
			// Non-sole --codex-help is a Codex-grammar usage error (fixed line).
			return Decision{kind = .Usage, stop = .Syntax, codex = true}
		}
		if len(tail) >= 1 && has_prefix_str(tail[0], "--codex=") {
			// Equals form of the selector is Codex-grammar usage (fixed line).
			return Decision{kind = .Usage, stop = .Syntax, codex = true}
		}
		if len(tail) >= 1 && tail[0] == "--codex" {
			return decide_codex_run(tail, buf)
		}
		return decide_run(args[2:], buf)
	}
	return decide_top(args, buf)
}

// --- Codex grammar (codexturn design.md operator interface) -----------------

@(private) CX_AUTHORIZE :: 0
@(private) CX_RESTRICTED :: 1
@(private) CX_WORKDIR :: 2
@(private) CX_HOME :: 3
@(private) CX_CODEX_HOME :: 4
@(private) CX_MODEL :: 5
@(private) CX_DEADLINE :: 6
@(private) CX_USAGE :: 7
@(private) CX_APPROVED :: 8
@(private) CX_PROMPT_STDIN :: 9

@(private, rodata)
CODEX_OPTIONS := [CODEX_RUN_ITEMS]cliargs.Option_Spec {
	{long = "authorize-launch", arity = .Flag},
	{long = "restricted-profile", arity = .Flag},
	{long = "workdir", arity = .Value},
	{long = "home", arity = .Value},
	{long = "codex-home", arity = .Value},
	{long = "model", arity = .Value},
	{long = "deadline-ms", arity = .Value},
	{long = "usage", arity = .Flag},
	{long = "approved-json", arity = .Flag},
	{long = "prompt-stdin", arity = .Flag},
}

@(private)
cx_usage :: proc "contextless" () -> Decision {
	return Decision{kind = .Usage, stop = .Syntax, codex = true}
}

@(private)
has_nul_str :: proc "contextless" (s: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] == 0 {
			return true
		}
	}
	return false
}

// tail[0] == "--codex". PATH is tail[1]; options follow in any order.
decide_codex_run :: proc(tail: []string, buf: []cliargs.Item) -> Decision {
	if len(buf) < CODEX_RUN_ITEMS || len(tail) < 2 {
		return cx_usage()
	}
	exe := tail[1]
	if len(exe) == 0 || exe == "-" || exe[0] == '-' || has_nul_str(exe) || !absolute(exe) {
		return cx_usage()
	}
	opts := tail[2:]
	// Grammar strictness cliargs does not enforce: no equals forms, no NUL in
	// the options region (design-review note 2).
	for a in opts {
		if a == "--" {
			break
		}
		if has_nul_str(a) {
			return cx_usage()
		}
		if len(a) >= 2 && a[0] == '-' && a[1] == '-' {
			for i in 2 ..< len(a) {
				if a[i] == '=' {
					return cx_usage()
				}
			}
		}
	}
	spec := cliargs.Command_Spec{options = CODEX_OPTIONS[:], remote = {}, max_positionals = 0}
	p := cliargs.parse(opts, spec, buf)
	switch p.outcome {
	case .Reject:
		return Decision{kind = .Usage, stop = .Syntax, diag = p.diag, offset = 2, codex = true}
	case .Help:
		return cx_usage()
	case .Dispatch:
	}
	if p.target != .Local {
		return cx_usage()
	}
	// Reject empty / "-" option values that cliargs accepts (flaglike needs
	// len >= 2, so "-" slips through as a value).
	for it in p.items {
		if it.kind == .Value && (len(it.value) == 0 || it.value == "-") {
			return cx_usage()
		}
	}
	_, has_auth := find_item(p.items, CX_AUTHORIZE)
	if !has_auth {
		return cx_usage()
	}
	_, has_restr := find_item(p.items, CX_RESTRICTED)
	if !has_restr {
		return cx_usage()
	}
	workdir, has_wd := find_item(p.items, CX_WORKDIR)
	if !has_wd || !absolute(workdir.value) {
		return cx_usage()
	}
	home, has_home := find_item(p.items, CX_HOME)
	if !has_home || !absolute(home.value) {
		return cx_usage()
	}
	chome, has_chome := find_item(p.items, CX_CODEX_HOME)
	if !has_chome || !absolute(chome.value) {
		return cx_usage()
	}
	model, has_model := find_item(p.items, CX_MODEL)
	if !has_model || len(model.value) == 0 {
		return cx_usage()
	}
	deadline_ms: u64 = 300_000
	deadline, has_deadline := find_item(p.items, CX_DEADLINE)
	if has_deadline {
		ms, ok := parse_codex_deadline(deadline.value)
		if !ok {
			return cx_usage()
		}
		deadline_ms = ms
	}
	_, has_usage := find_item(p.items, CX_USAGE)
	_, has_approved := find_item(p.items, CX_APPROVED)
	_, has_stdin := find_item(p.items, CX_PROMPT_STDIN)
	if has_stdin && p.has_terminator {
		return cx_usage()
	}
	if !has_stdin && !p.has_terminator {
		return cx_usage()
	}
	if p.has_terminator && len(p.rest) != 1 {
		return cx_usage()
	}
	req := Request {
		consent     = .Granted,
		executable  = exe,
		working_dir = workdir.value,
		home        = home.value,
		model       = model.value,
		deadline_ms = deadline_ms,
		source      = .Stdin,
		codex_home  = chome.value,
		restricted  = true,
		usage       = has_usage,
		approved    = has_approved,
	}
	if p.has_terminator {
		req.source = .Literal
		req.prompt = p.rest[0]
	}
	return Decision{kind = .Codex_Run, request = req, codex = true}
}

// 1..300000 unsigned ASCII decimal, no sign, guarded before multiply.
parse_codex_deadline :: proc "contextless" (s: string) -> (ms: u64, ok: bool) {
	if len(s) == 0 || len(s) > 6 {
		return 0, false
	}
	v: u64
	for k in 0 ..< len(s) {
		c := s[k]
		if c < '0' || c > '9' {
			return 0, false
		}
		d := u64(c - '0')
		if v > (300_000 - d) / 10 {
			// Still must validate remaining digits are numeric; overflow of
			// the bound is a rejection either way.
			return 0, false
		}
		v = v * 10 + d
	}
	if v < 1 {
		return 0, false
	}
	return v, true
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
	_, has_usage_flag := find_item(p.items, OPT_USAGE)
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
		usage       = has_usage_flag,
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
