package aicli

// Pure routing, option tables and decoding (design sections 3 and 5).
//
// `decide` is total, allocates nothing and performs no effect. `Consent.Granted`
// is written in exactly one place (`run_request`), and only from the parsed
// `--authorize-launch` item. The opaque tail after `--` and stdin never pass
// through cliargs.parse, so no prompt byte can grant consent.

import "../adapter"
import "../cliargs"
import agent "../../vendor/miko/agent"

@(private) OPT_AUTHORIZE    :: 0
@(private) OPT_CLAUDE       :: 1
@(private) OPT_WORKDIR      :: 2
@(private) OPT_HOME         :: 3
@(private) OPT_MODEL        :: 4
@(private) OPT_DEADLINE     :: 5
@(private) OPT_PROMPT_STDIN :: 6

@(private) OPT_CODEX :: 7
@(private) OPT_EFFORT :: 8
@(private) OPT_TRUST :: 9
@(private) OPT_USAGE :: 10

// Local protocol routes. Appended after the Claude and Codex options.
@(private) OPT_PROTOCOL       :: 11
@(private) OPT_GRANT_LAUNCHER :: 12
@(private) OPT_EXECUTABLE     :: 13
@(private) OPT_SCRATCH_ROOT   :: 14
@(private) OPT_GRANT_MODEL    :: 15

// Standalone Cursor route. Appended after the protocol options.
@(private) OPT_CURSOR  :: 16
@(private) OPT_TMP_DIR :: 17

// HTTP provider routes, appended after the Cursor options.
@(private) OPT_HTTP           :: 18
@(private) OPT_GRANT_PROVIDER :: 19
@(private) OPT_ENDPOINT       :: 20
@(private) OPT_GRANT_ENDPOINT :: 21
@(private) OPT_CREDENTIAL_FD  :: 22
@(private) OPT_REVOKE_FD      :: 23
@(private) OPT_TEST_LOOPBACK  :: 24

@(private) OPT_VERSION :: 0

// Non-repeatable options and zero positionals give at most RUN_ITEMS items.
@(private, rodata)
RUN_OPTIONS := [RUN_ITEMS]cliargs.Option_Spec {
	{long = "authorize-launch", arity = .Flag},
	{long = "claude", arity = .Value},
	{long = "workdir", arity = .Value},
	{long = "home", arity = .Value},
	{long = "model", arity = .Value},
	{long = "deadline-ms", arity = .Value},
	{long = "prompt-stdin", arity = .Flag},
	{long = "codex", arity = .Value},
	{long = "effort", arity = .Value},
	{long = "trusted-profile", arity = .Flag},
	{long = "usage", arity = .Flag},
	{long = "protocol", arity = .Value},
	{long = "grant-launcher", arity = .Value},
	{long = "executable", arity = .Value},
	{long = "scratch-root", arity = .Value},
	{long = "grant-model", arity = .Value},
	{long = "cursor", arity = .Value},
	{long = "tmp-dir", arity = .Value},
	// HTTP provider routes, appended after the protocol options.
	{long = "http", arity = .Value},
	{long = "grant-provider", arity = .Value},
	{long = "endpoint", arity = .Value},
	{long = "grant-endpoint", arity = .Value},
	{long = "credential-fd", arity = .Value},
	{long = "revoke-fd", arity = .Value},
	{long = "test-loopback", arity = .Flag},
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
	_, has_cursor := find_item(p.items, OPT_CURSOR)
	_, has_http := find_item(p.items, OPT_HTTP)
	if _, has_tmp := find_item(p.items, OPT_TMP_DIR); has_tmp && !has_cursor && !has_http {
		return usage_decision(.Cursor_Option_Invalid)
	}
	if has_cursor {
		return decide_cursor(p)
	}
	if has_http {
		return decide_http(p)
	}
	// An HTTP option without --http is a mixed route, never ignored.
	for opt in ([6]int{OPT_GRANT_PROVIDER, OPT_ENDPOINT, OPT_GRANT_ENDPOINT, OPT_CREDENTIAL_FD, OPT_REVOKE_FD, OPT_TEST_LOOPBACK}) {
		if _, present := find_item(p.items, opt); present {
			return usage_decision(.Http_Grant_Invalid)
		}
	}
	if _, has_protocol := find_item(p.items, OPT_PROTOCOL); has_protocol {
		return decide_protocol(p)
	}
	// A grant option without --protocol is a mixed route, never ignored.
	for opt in ([4]int{OPT_GRANT_LAUNCHER, OPT_EXECUTABLE, OPT_SCRATCH_ROOT, OPT_GRANT_MODEL}) {
		if _, present := find_item(p.items, opt); present {
			return usage_decision(.Protocol_Grant_Invalid)
		}
	}
	claude, has_claude := find_item(p.items, OPT_CLAUDE)
	codex, has_codex := find_item(p.items, OPT_CODEX)
	if has_claude && has_codex {
		return usage_decision(.Route_Conflict)
	}
	if !has_claude && !has_codex {
		return usage_decision(.Executable_Required)
	}
	exe := claude.value
	if has_codex { exe = codex.value }
	if !absolute(exe) {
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
	_, trusted := find_item(p.items, OPT_TRUST)
	effort_item, has_effort := find_item(p.items, OPT_EFFORT)
	effort := agent.Effort.Unset
	if !has_codex && (trusted || has_effort) { return usage_decision(.Codex_Options_Invalid) }
	if has_codex {
		if !trusted { return usage_decision(.Trust_Required) }
		if !has_model || !adapter.codex_model_valid(model.value) { return usage_decision(.Model_Invalid) }
		effort = .Medium
		if has_effort {
			switch effort_item.value {
			case "none": effort = .None
			case "low": effort = .Low
			case "medium": effort = .Medium
			case "high": effort = .High
			case "xhigh": effort = .XHigh
			case "max": effort = .Max
			case: return usage_decision(.Effort_Invalid)
			}
		}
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

	_, has_usage := find_item(p.items, OPT_USAGE)

	// The only place that writes Consent.Granted.
	req := Request {
		consent     = .Granted,
		usage       = has_usage,
		executable  = exe,
		route       = has_codex ? .Codex : .Claude_Code,
		effort      = effort,
		trusted_profile = trusted,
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

// The local protocol routes: noko ai run --authorize-launch --protocol PROFILE
// --grant-launcher PROFILE --executable ABS --workdir ABS --scratch-root ABS
// --model ID --grant-model ID [--deadline-ms N] [--usage] (--prompt-stdin | -- PROMPT).
// Presence is tracked apart from value, and the first failing rule decides.
// Nothing here reads stdin, the filesystem or the environment.
@(private)
decide_protocol :: proc(p: cliargs.Parsed) -> Decision {
	_, has_claude := find_item(p.items, OPT_CLAUDE)
	_, has_codex := find_item(p.items, OPT_CODEX)
	if has_claude || has_codex {
		return usage_decision(.Protocol_Conflict)
	}
	profile, _ := find_item(p.items, OPT_PROTOCOL)
	route, known := adapter.parse_protocol_profile(profile.value)
	if !known {
		return usage_decision(.Protocol_Unknown)
	}
	_, has_home := find_item(p.items, OPT_HOME)
	_, trusted := find_item(p.items, OPT_TRUST)
	_, has_effort := find_item(p.items, OPT_EFFORT)
	if has_home || trusted || has_effort {
		return usage_decision(.Protocol_Option_Invalid)
	}
	grant, has_grant := find_item(p.items, OPT_GRANT_LAUNCHER)
	exe, has_exe := find_item(p.items, OPT_EXECUTABLE)
	scratch, has_scratch := find_item(p.items, OPT_SCRATCH_ROOT)
	if !has_grant || !has_exe || !has_scratch || grant.value != profile.value {
		return usage_decision(.Protocol_Grant_Invalid)
	}
	workdir, has_workdir := find_item(p.items, OPT_WORKDIR)
	if !has_workdir {
		return usage_decision(.Workdir_Required)
	}
	if !adapter.protocol_paths_clean(exe.value, workdir.value, scratch.value) {
		return usage_decision(.Protocol_Path_Invalid)
	}
	model, has_model := find_item(p.items, OPT_MODEL)
	grant_model, has_grant_model := find_item(p.items, OPT_GRANT_MODEL)
	if !has_model || !has_grant_model || model.value != grant_model.value ||
	   !adapter.protocol_model_valid(route, model.value) {
		return usage_decision(.Protocol_Model_Invalid)
	}
	deadline_ms: u64 = DEFAULT_DEADLINE_MS
	if deadline, has_deadline := find_item(p.items, OPT_DEADLINE); has_deadline {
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
	_, has_usage := find_item(p.items, OPT_USAGE)
	// The only other place that writes Consent.Granted: the same parsed
	// --authorize-launch item was required above.
	req := Request {
		consent      = .Granted,
		usage        = has_usage,
		executable   = exe.value,
		route        = route,
		working_dir  = workdir.value,
		model        = model.value,
		scratch_root = scratch.value,
		grant_model  = grant_model.value,
		deadline_ms  = deadline_ms,
		source       = .Stdin,
	}
	if p.has_terminator {
		req.source = .Literal
		req.prompt = p.rest[0]
	}
	return Decision{kind = .Run, request = req}
}

// The standalone local Cursor route: noko ai run --authorize-launch --cursor ABS
// --trusted-profile --workdir ABS --home ABS --tmp-dir ABS --model ID --grant-model ID
// [--deadline-ms N] [--usage] (--prompt-stdin | -- PROMPT). The first failing rule
// decides. Nothing here reads stdin, the filesystem or the environment.
@(private)
decide_cursor :: proc(p: cliargs.Parsed) -> Decision {
	for opt in ([4]int{OPT_CLAUDE, OPT_CODEX, OPT_PROTOCOL, OPT_HTTP}) {
		if _, present := find_item(p.items, opt); present {
			return usage_decision(.Cursor_Conflict)
		}
	}
	for opt in ([4]int{OPT_EFFORT, OPT_GRANT_LAUNCHER, OPT_EXECUTABLE, OPT_SCRATCH_ROOT}) {
		if _, present := find_item(p.items, opt); present {
			return usage_decision(.Cursor_Option_Invalid)
		}
	}
	// An HTTP-only option on the Cursor route is a mixed route, never ignored.
	for opt in ([6]int{OPT_GRANT_PROVIDER, OPT_ENDPOINT, OPT_GRANT_ENDPOINT, OPT_CREDENTIAL_FD, OPT_REVOKE_FD, OPT_TEST_LOOPBACK}) {
		if _, present := find_item(p.items, opt); present {
			return usage_decision(.Http_Grant_Invalid)
		}
	}
	exe, _ := find_item(p.items, OPT_CURSOR)
	if !absolute(exe.value) {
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
	tmp, has_tmp := find_item(p.items, OPT_TMP_DIR)
	if !has_tmp || !adapter.cursor_paths_clean(exe.value, workdir.value, home.value, tmp.value) {
		return usage_decision(.Cursor_Path_Invalid)
	}
	if _, trusted := find_item(p.items, OPT_TRUST); !trusted {
		return usage_decision(.Cursor_Trust_Required)
	}
	model, has_model := find_item(p.items, OPT_MODEL)
	grant_model, has_grant_model := find_item(p.items, OPT_GRANT_MODEL)
	if !has_model || !has_grant_model || model.value != grant_model.value || !adapter.cursor_model_valid(model.value) {
		return usage_decision(.Cursor_Model_Invalid)
	}
	deadline_ms: u64 = DEFAULT_DEADLINE_MS
	if deadline, has_deadline := find_item(p.items, OPT_DEADLINE); has_deadline {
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
	_, has_usage := find_item(p.items, OPT_USAGE)
	// The third place that writes Consent.Granted: --authorize-launch was required above.
	req := Request {
		consent         = .Granted,
		usage           = has_usage,
		executable      = exe.value,
		route           = .Cursor,
		trusted_profile = true,
		working_dir     = workdir.value,
		home            = home.value,
		tmp_dir         = tmp.value,
		model           = model.value,
		grant_model     = grant_model.value,
		deadline_ms     = deadline_ms,
		source          = .Stdin,
	}
	if p.has_terminator {
		req.source = .Literal
		req.prompt = p.rest[0]
	}
	return Decision{kind = .Run, request = req}
}

// A descriptor number the operator inherited: canonical decimal 3 through
// 65535, so never standard input, output or error and never signed.
@(private)
parse_fd :: proc "contextless" (s: string) -> (fd: i32, ok: bool) {
	if len(s) == 0 || len(s) > 5 || s[0] == '0' {
		return 0, false
	}
	v: i32
	for k in 0 ..< len(s) {
		c := s[k]
		if c < '0' || c > '9' {
			return 0, false
		}
		v = v * 10 + i32(c - '0')
	}
	if v < 3 || v > 65535 {
		return 0, false
	}
	return v, true
}

// The HTTP provider routes: noko ai run --authorize-launch --http PROVIDER
// --grant-provider PROVIDER --model ID --grant-model ID --endpoint BASE
// --grant-endpoint BASE (--credential-fd FD | --test-loopback) [--revoke-fd FD]
// [--deadline-ms N] [--usage] (--prompt-stdin | -- PROMPT). Presence is tracked
// apart from value, and the first failing rule decides. Nothing here reads
// stdin, a descriptor, the filesystem or the environment, and nothing is
// derived from a default, a catalog or a model prefix.
@(private)
decide_http :: proc(p: cliargs.Parsed) -> Decision {
	_, has_claude := find_item(p.items, OPT_CLAUDE)
	_, has_codex := find_item(p.items, OPT_CODEX)
	_, has_protocol := find_item(p.items, OPT_PROTOCOL)
	if has_claude || has_codex || has_protocol {
		return usage_decision(.Http_Conflict)
	}
	provider, _ := find_item(p.items, OPT_HTTP)
	route, known := adapter.parse_http_provider(provider.value)
	if !known {
		return usage_decision(.Http_Unknown)
	}
	for opt in ([8]int{OPT_TMP_DIR, OPT_HOME, OPT_TRUST, OPT_EFFORT, OPT_WORKDIR, OPT_EXECUTABLE, OPT_SCRATCH_ROOT, OPT_GRANT_LAUNCHER}) {
		if _, present := find_item(p.items, opt); present {
			return usage_decision(.Http_Option_Invalid)
		}
	}
	grant_provider, has_grant_provider := find_item(p.items, OPT_GRANT_PROVIDER)
	if !has_grant_provider || grant_provider.value != provider.value {
		return usage_decision(.Http_Grant_Invalid)
	}
	model, has_model := find_item(p.items, OPT_MODEL)
	grant_model, has_grant_model := find_item(p.items, OPT_GRANT_MODEL)
	if !has_model || !has_grant_model || model.value != grant_model.value ||
	   !adapter.http_model_valid(route, model.value) {
		return usage_decision(.Http_Model_Invalid)
	}
	endpoint, has_endpoint := find_item(p.items, OPT_ENDPOINT)
	grant_endpoint, has_grant_endpoint := find_item(p.items, OPT_GRANT_ENDPOINT)
	if !has_endpoint || !has_grant_endpoint || len(endpoint.value) == 0 || endpoint.value != grant_endpoint.value {
		return usage_decision(.Http_Endpoint_Invalid)
	}
	credential, has_credential := find_item(p.items, OPT_CREDENTIAL_FD)
	_, loopback := find_item(p.items, OPT_TEST_LOOPBACK)
	if has_credential == loopback {
		return usage_decision(.Http_Credential_Invalid)
	}
	credential_fd: i32 = -1
	if has_credential {
		fd, ok := parse_fd(credential.value)
		if !ok {
			return usage_decision(.Http_Credential_Invalid)
		}
		credential_fd = fd
	}
	revoke_fd: i32 = -1
	if revoke, has_revoke := find_item(p.items, OPT_REVOKE_FD); has_revoke {
		fd, ok := parse_fd(revoke.value)
		if !ok || fd == credential_fd {
			return usage_decision(.Http_Credential_Invalid)
		}
		revoke_fd = fd
	}
	deadline_ms: u64 = DEFAULT_DEADLINE_MS
	if deadline, has_deadline := find_item(p.items, OPT_DEADLINE); has_deadline {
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
	_, has_usage := find_item(p.items, OPT_USAGE)
	// The only other place that writes Consent.Granted for an HTTP route: the same
	// parsed --authorize-launch item was required in decide_run.
	req := Request {
		consent        = .Granted,
		usage          = has_usage,
		route          = route,
		model          = model.value,
		grant_model    = grant_model.value,
		grant_provider = grant_provider.value,
		endpoint       = endpoint.value,
		grant_endpoint = grant_endpoint.value,
		credential_fd  = credential_fd,
		revoke_fd      = revoke_fd,
		test_loopback  = loopback,
		deadline_ms    = deadline_ms,
		source         = .Stdin,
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
