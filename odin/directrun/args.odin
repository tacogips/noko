package directrun

// The argv grammar of `noko run` and `noko workflow-call`. Parsing reads argv
// only. Every string borrows argv or is a literal.

RUN_HELP_TEXT :: "usage: noko run <workflow-id> [--variables JSON|@FILE] [--variables-file FILE] [--var KEY=VALUE]... [--allow-dependency ID]... [--max-steps N] [--timeout-ms N | --deadline-ms N] [GRANT]\n" +
	"       noko run <workflow-file> [--max-steps N] [--timeout-ms N | --deadline-ms N] [GRANT]\n" +
	"       noko run <workflow-file> --store ROOT --run-id ID [LAUNCH VALUES] [--max-steps N] [--timeout-ms N | --deadline-ms N] [GRANT]\n" +
	"       noko run [workflow-id] --store ROOT --run-id ID --catalog-snapshot AUTHORITY/ID/SEQ [--variables JSON|@FILE] [--variables-file FILE] [--var KEY=VALUE]... [--allow-dependency ID]... [--max-steps N] [--timeout-ms N | --deadline-ms N] [GRANT]\n" +
	"       noko run NAME --endpoint URL --submit-stdin [LAUNCH VALUES] [--max-steps N] [--timeout-ms N] [--output json]\n" +
	"       noko run NAME --profile-dir P (--remote ALIAS | --selected) --submit-stdin [LAUNCH VALUES] [--max-steps N] [--timeout-ms N] [--output json]\n" +
	"Submit uses a private pipe from the operator of workflow serve --execute-workflow. Send three LF-terminated lines, then EOF (4096 bytes maximum):\n" +
	"  execute-v1 NAME URL PID START_SEC START_USEC RUN\n" +
	"  direct\n" +
	"  TOKEN\n" +
	"URL is the announced http://127.0.0.1:PORT/graphql. Use the launch process PID and Darwin start instant, its expected session ID and the same 64 lowercase hex token supplied to the receiver.\n" +
	"For a saved target replace direct with: saved ALIAS VIEW STATUS_URL INSTANCE GENERATION STATUS_RUN\n" +
	"Use the saved entry and viewRevision from serve client show. The status and launch endpoints must be separate. Keep the token out of argv and the environment.\n" +
	"LAUNCH VALUES are --entry-step ID, --variables JSON|@FILE, --variables-file FILE, --var KEY=VALUE, --node-patch JSON, --max-concurrency N, --max-loop-iterations N, --disable-default-loop-guard[=true|false] and --default-timeout-ms N.\n" +
	"GRANT is --authorize-launch --claude PATH --workdir DIR --home DIR [--model NAME]. A standalone file also takes the provider grants of `noko workflow run`. A name is a registered workflow. A file needs a / or a .json ending.\n"

CALL_HELP_TEXT :: "usage: noko workflow-call <caller-workflow> <target-workflow> --caller-expected AUTHORITY/ID/N --target-expected AUTHORITY/ID/N --store ROOT --run-id ID --timeout-ms N --max-steps N [--variables JSON|@FILE] [--message-json JSON|@FILE | --message-file FILE] [--allow-dependency ID]... [--authorize-launch --claude PATH --workdir DIR --home DIR] [--prompt-variant NAME] [--mock-scenario FILE | --resume-step-exec ID --continue-session ID | --save-conversation]\n" +
	"Each continuation selector may be supplied alone. A saved execution ID has the form call-<run>-<ordinal>-<serial>.\n"

Option :: enum u8 {
	// Values the native routes honor.
	Store,
	Run_Id,
	Catalog_Snapshot,
	Caller_Expected,
	Target_Expected,
	Max_Steps,
	Timeout_Ms,
	Deadline_Ms,
	Variables,
	Variables_File,
	Var,
	Allow_Dependency,
	Message_Json,
	Message_File,
	Claude,
	Workdir,
	Home,
	Model,
	Codex,
	Antigravity,
	Protocol,
	Grant_Launcher,
	Executable,
	Scratch_Root,
	Node,
	Grant_Model,
	Authorize_Launch,
	Trusted_Profile,
	// Call-only selectors.
	Mock_Scenario,
	Resume_Step_Exec,
	Continue_Session,
	Prompt_Variant,
	Save_Conversation,
	// Other route options and historical refusals.
	Supervisor_Mode,
	No_Supervisor_Mode,
	Endpoint,
	Profile_Dir,
	Remote,
	Selected,
	Submit_Stdin,
	Topic,
	Auth_Token,
	Auth_Token_Env,
	Session_Store,
	Artifact_Root,
	Workflow_Definition_Dir,
	Runtime_Environment_File,
	From_Registry,
	Resume_Session_Id,
	Retry_Failed_Step,
	Acknowledge_Interrupted,
	Entry_Step,
	Instance,
	Instance_Scope,
	Save_Instance,
	Attach,
	Node_Patch,
	Max_Concurrency,
	Max_Loop_Iterations,
	Disable_Default_Loop_Guard,
	Default_Timeout_Ms,
	Scope,
	Working_Dir,
	Output,
	Allow_Git_Commit,
	Allow_Git_Push,
}

@(private)
OPTION_NAMES := [Option]string {
	.Store = "--store", .Run_Id = "--run-id", .Catalog_Snapshot = "--catalog-snapshot",
	.Caller_Expected = "--caller-expected", .Target_Expected = "--target-expected",
	.Max_Steps = "--max-steps", .Timeout_Ms = "--timeout-ms", .Deadline_Ms = "--deadline-ms",
	.Variables = "--variables", .Variables_File = "--variables-file", .Var = "--var",
	.Allow_Dependency = "--allow-dependency", .Message_Json = "--message-json", .Message_File = "--message-file",
	.Claude = "--claude", .Workdir = "--workdir", .Home = "--home", .Model = "--model", .Codex = "--codex",
	.Antigravity = "--antigravity", .Protocol = "--protocol", .Grant_Launcher = "--grant-launcher",
	.Executable = "--executable", .Scratch_Root = "--scratch-root", .Node = "--node", .Grant_Model = "--grant-model",
	.Authorize_Launch = "--authorize-launch", .Trusted_Profile = "--trusted-profile",
	.Mock_Scenario = "--mock-scenario", .Resume_Step_Exec = "--resume-step-exec",
	.Continue_Session = "--continue-session", .Prompt_Variant = "--prompt-variant", .Save_Conversation = "--save-conversation",
	.Supervisor_Mode = "--supervisor-mode", .No_Supervisor_Mode = "--no-supervisor-mode",
	.Endpoint = "--endpoint", .Profile_Dir = "--profile-dir", .Remote = "--remote",
	.Selected = "--selected", .Submit_Stdin = "--submit-stdin", .Topic = "--topic", .Auth_Token = "--auth-token",
	.Auth_Token_Env = "--auth-token-env", .Session_Store = "--session-store", .Artifact_Root = "--artifact-root",
	.Workflow_Definition_Dir = "--workflow-definition-dir",
	.Runtime_Environment_File = "--runtime-environment-file", .From_Registry = "--from-registry",
	.Resume_Session_Id = "--resume-session-id", .Retry_Failed_Step = "--retry-failed-step",
	.Acknowledge_Interrupted = "--acknowledge-interrupted", .Entry_Step = "--entry-step",
	.Instance = "--instance", .Instance_Scope = "--instance-scope", .Save_Instance = "--save-instance",
	.Attach = "--attach", .Node_Patch = "--node-patch", .Max_Concurrency = "--max-concurrency",
	.Max_Loop_Iterations = "--max-loop-iterations",
	.Disable_Default_Loop_Guard = "--disable-default-loop-guard", .Default_Timeout_Ms = "--default-timeout-ms",
	.Scope = "--scope", .Working_Dir = "--working-dir", .Output = "--output",
	.Allow_Git_Commit = "--allow-git-commit", .Allow_Git_Push = "--allow-git-push",
}

// Options that never take a value.
@(private)
FLAG_OPTIONS :: bit_set[Option]{
	.Authorize_Launch, .Trusted_Profile, .Supervisor_Mode, .No_Supervisor_Mode, .From_Registry,
	.Retry_Failed_Step, .Acknowledge_Interrupted, .Save_Instance, .Attach, .Disable_Default_Loop_Guard,
	.Allow_Git_Commit, .Allow_Git_Push, .Selected, .Submit_Stdin, .Save_Conversation,
}

// Unported historical families matched by prefix.
@(private)
REFUSED_PREFIXES := [?]string{"--stall-", "--agent-silence-"}

@(private)
RUN_OPTIONS :: bit_set[Option]{
	.Store, .Run_Id, .Catalog_Snapshot, .Max_Steps, .Timeout_Ms, .Deadline_Ms, .Variables, .Variables_File,
	.Var, .Allow_Dependency, .Claude, .Workdir, .Home, .Model, .Codex, .Antigravity, .Protocol, .Grant_Launcher,
	.Executable, .Scratch_Root, .Node, .Grant_Model, .Authorize_Launch, .Trusted_Profile,
	.Entry_Step, .Node_Patch, .Max_Concurrency, .Max_Loop_Iterations, .Disable_Default_Loop_Guard, .Default_Timeout_Ms,
}

@(private)
CALL_OPTIONS :: bit_set[Option]{
	.Caller_Expected, .Target_Expected, .Store, .Run_Id, .Timeout_Ms, .Max_Steps, .Variables, .Message_Json,
	.Message_File, .Allow_Dependency, .Claude, .Workdir, .Home, .Authorize_Launch,
	.Mock_Scenario, .Resume_Step_Exec, .Continue_Session, .Prompt_Variant, .Save_Conversation,
}

@(private)
CLAUDE_GRANT :: bit_set[Option]{.Claude, .Workdir, .Home}
@(private)
PROVIDERS :: bit_set[Option]{.Claude, .Codex, .Antigravity, .Protocol}
// Grant options that only the standalone file route accepts.
@(private)
STANDALONE_GRANT :: bit_set[Option]{
	.Codex, .Antigravity, .Protocol, .Grant_Launcher, .Executable, .Scratch_Root, .Node, .Grant_Model,
	.Trusted_Profile,
}
EFFECTIVE_ONLY :: bit_set[Option]{.Entry_Step, .Node_Patch, .Max_Concurrency, .Max_Loop_Iterations, .Disable_Default_Loop_Guard, .Default_Timeout_Ms}
EFFECTIVE_OPTIONS :: EFFECTIVE_ONLY + bit_set[Option]{.Variables, .Variables_File, .Var}

// Restrict the new controls to a durable file launch. Variables remain
// available to the existing catalog and named routes.

Code :: enum u8 {
	None,
	Invalid_Argument,
	Unknown,
	Missing_Value,
	Conflict,
	Unsupported,
	Missing_Required,
	Partial_Grant,
	Out_Of_Range,
	Invalid_Selection,
}

// name is a fixed literal that is safe to print, never supplied text.
Refusal :: struct {
	code: Code,
	name: string,
}

Arguments :: struct {
	help:           bool,
	positional:     [2]string,
	n_positional:   int,
	values:         [Option]string,
	present:        bit_set[Option],
	vars:           [MAX_BINDINGS]string,
	n_vars:         int,
	dependencies:   [MAX_DEPENDENCIES]string,
	n_dependencies: int,
	run_id:         u64,
	max_steps:      u32, // zero when absent
	timeout_ms:     u64, // zero when absent
}

// Named is a registered workflow by ID alone: the default catalog and run
// store apply.
Route :: enum u8 {Standalone, Durable, Catalog, Named, Submit}

Run_Reply :: enum u8 {Default, Named_JSON}

Run_Options :: struct {
	using args: Arguments,
	route:      Route,
	reply:      Run_Reply,
	snapshot:   Snapshot_Key,
}

Call_Options :: struct {
	using args:             Arguments,
	caller_key, target_key: Snapshot_Key,
}

refusal_text :: proc "contextless" (code: Code) -> string {
	switch code {
	case .None: return ""
	case .Invalid_Argument: return "invalid arguments"
	case .Unknown: return "unknown option"
	case .Missing_Value: return "missing value"
	case .Conflict: return "conflicting options"
	case .Unsupported: return "unsupported option"
	case .Missing_Required: return "missing required option"
	case .Partial_Grant: return "incomplete launch grant"
	case .Out_Of_Range: return "value out of range"
	case .Invalid_Selection: return "invalid selection"
	}
	return "usage"
}

// Names the first offending option of each category.
@(private)
Findings :: struct {
	facts:                                                                Argv_Facts,
	conflict, unsupported, missing, partial_grant, out_of_range, selection: string,
	legacy_unsupported, named_unsupported, submit_unsupported: string,
}

@(private)
note :: proc "contextless" (flag: ^bool, slot: ^string, name: string) {
	if !flag^ {slot^ = name}
	flag^ = true
}

@(private)
refuse :: proc "contextless" (f: Findings) -> Refusal {
	switch decide_admission(f.facts) {
	case .Admit: return {}
	case .Conflict: return {.Conflict, f.conflict}
	case .Unsupported: return {.Unsupported, f.unsupported}
	case .Missing: return {.Missing_Required, f.missing}
	case .Partial_Grant: return {.Partial_Grant, f.partial_grant}
	case .Out_Of_Range: return {.Out_Of_Range, f.out_of_range}
	case .Bad_Snapshot: return {.Invalid_Selection, f.selection}
	}
	return {.Invalid_Argument, ""}
}

// An operand without '/', not ending in ".json", that is a valid catalog ID.
names_workflow :: proc "contextless" (operand: string) -> bool {
	for i in 0 ..< len(operand) {
		if operand[i] == '/' {return false}
	}
	if len(operand) >= 5 && operand[len(operand) - 5:] == ".json" {return false}
	return id_valid(operand)
}

@(private)
help_requested :: proc "contextless" (args: []string) -> bool {
	return len(args) == 1 && (args[0] == "--help" || args[0] == "-h")
}

@(private)
scan :: proc(args: []string, allowed: bit_set[Option], a: ^Arguments, f: ^Findings, run := false) -> Refusal {
	extra_positional := false
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if len(arg) == 0 {return {.Invalid_Argument, ""}}
		if arg[0] != '-' {
			if a.n_positional < len(a.positional) {
				a.positional[a.n_positional] = arg
				a.n_positional += 1
			} else {
				extra_positional = true
			}
			continue
		}
		name, value := arg, ""
		attached := false
		for k in 0 ..< len(arg) {
			if arg[k] == '=' {
				name, value, attached = arg[:k], arg[k + 1:], true
				break
			}
		}
		option: Option
		known := false
		for candidate, key in OPTION_NAMES {
			if candidate == name {option, known = key, true}
		}
		if !run && known && option in (SUBMIT_ROUTE - bit_set[Option]{.Endpoint}) {return {.Unknown, ""}}
		if !known {
			prefixed := ""
			for prefix in REFUSED_PREFIXES {
				if len(name) > len(prefix) && name[:len(prefix)] == prefix {prefixed = prefix}
			}
			if prefixed == "" {return {.Unknown, ""}}
			note(&f.facts.unsupported, &f.unsupported, prefixed)
			if run && f.legacy_unsupported == "" {f.legacy_unsupported = prefixed}
			if run && f.named_unsupported == "" {f.named_unsupported = prefixed}
			if run && f.submit_unsupported == "" {f.submit_unsupported = prefixed}
			if !attached && i + 1 < len(args) && len(args[i + 1]) > 0 && args[i + 1][0] != '-' {i += 1}
			continue
		}
		label := OPTION_NAMES[option]
		if run && option not_in RUN_OPTIONS {
			if f.legacy_unsupported == "" {f.legacy_unsupported = label}
			if option != .Output && f.named_unsupported == "" {f.named_unsupported = label}
		}
		if run && option not_in SUBMIT_OPTIONS && f.submit_unsupported == "" {f.submit_unsupported = label}
		// Defer missing Endpoint and Output values until the route is known.
		remote_only := run && option in SUBMIT_OPTIONS && option not_in allowed
		honored := option in allowed || remote_only
		if option in FLAG_OPTIONS {
			if option == .Disable_Default_Loop_Guard && honored {
				if attached && value != "true" && value != "false" {return {.Invalid_Argument, label}}
				if !attached {value = "true"}
			} else if attached {return {.Invalid_Argument, label}}
		} else if !attached {
			if i + 1 < len(args) && !(len(args[i + 1]) >= 2 && args[i + 1][:2] == "--") {
				i += 1
				value = args[i]
			} else if honored && !(remote_only && (option == .Endpoint || option == .Output)) {
				return {.Missing_Value, label}
			}
		}
		if honored && option not_in FLAG_OPTIONS && len(value) == 0 &&
		   !(remote_only && (option == .Endpoint || option == .Output)) {return {.Missing_Value, label}}
		repeatable := option == .Var || option == .Allow_Dependency
		if option in a.present && !repeatable {note(&f.facts.conflict, &f.conflict, label)}
		a.present += {option}
		if !honored {
			note(&f.facts.unsupported, &f.unsupported, label)
			continue
		}
		#partial switch option {
		case .Var:
			if a.n_vars >= MAX_BINDINGS {
				note(&f.facts.out_of_range, &f.out_of_range, label)
			} else {
				a.vars[a.n_vars] = value
				a.n_vars += 1
			}
		case .Allow_Dependency:
			duplicate := false
			for prior in a.dependencies[:a.n_dependencies] {
				if prior == value {duplicate = true}
			}
			if duplicate {
				note(&f.facts.conflict, &f.conflict, label)
			} else if a.n_dependencies >= MAX_DEPENDENCIES {
				note(&f.facts.out_of_range, &f.out_of_range, label)
			} else {
				a.dependencies[a.n_dependencies] = value
				a.n_dependencies += 1
			}
		case:
			a.values[option] = value
		}
	}
	if extra_positional {return {.Invalid_Argument, ""}}

	// Conflicts keep the historical precedence.
	p := a.present
	if .Message_Json in p && .Message_File in p {
		note(&f.facts.conflict, &f.conflict, "--message-json and --message-file")
	}
	if .Mock_Scenario in p && (.Resume_Step_Exec in p || .Continue_Session in p) {
		note(&f.facts.conflict, &f.conflict, "agent resume and --mock-scenario")
	}
	if !run && .Save_Conversation in p && card(p & {.Mock_Scenario, .Resume_Step_Exec, .Continue_Session}) != 0 {
		note(&f.facts.conflict, &f.conflict, "--save-conversation and scenario or resume")
	}
	if .Timeout_Ms in p && .Deadline_Ms in p {
		note(&f.facts.conflict, &f.conflict, "--timeout-ms and --deadline-ms")
	}
	if .Entry_Step in p && .Resume_Session_Id in p {
		note(&f.facts.conflict, &f.conflict, "--entry-step and --resume-session-id")
	}
	if .Allow_Git_Push in p && .Allow_Git_Commit not_in p {
		note(&f.facts.conflict, &f.conflict, "--allow-git-push without --allow-git-commit")
	}
	if .Allow_Git_Commit in p && .Endpoint in p {
		note(&f.facts.conflict, &f.conflict, "--allow-git-commit and --endpoint")
	}
	return {}
}

// Historical positive decimal syntax with an optional plus sign. The stored
// text drops the sign, so a delegated parser accepts it.
@(private)
bounded_value :: proc "contextless" (a: ^Arguments, f: ^Findings, option: Option, limit: u64) -> u64 {
	if option not_in a.present {return 0}
	text := a.values[option]
	if len(text) > 0 && text[0] == '+' {text = text[1:]}
	n, ok := bounded_decimal(text, limit)
	if !ok {
		note(&f.facts.out_of_range, &f.out_of_range, OPTION_NAMES[option])
		return 0
	}
	a.values[option] = text
	return n
}

@(private)
numbers :: proc(a: ^Arguments, f: ^Findings, run_id_limit: u64) {
	a.timeout_ms = bounded_value(a, f, .Timeout_Ms, MAX_TIMEOUT_MS)
	if .Deadline_Ms in a.present {a.timeout_ms = bounded_value(a, f, .Deadline_Ms, MAX_TIMEOUT_MS)}
	a.max_steps = u32(bounded_value(a, f, .Max_Steps, MAX_STEP_BUDGET))
	if .Run_Id in a.present {
		text := a.values[.Run_Id]
		id, ok := bounded_decimal(text, run_id_limit)
		if !ok || text[0] == '0' {note(&f.facts.out_of_range, &f.out_of_range, "--run-id")}
		a.run_id = id
	}
	if .Store in a.present && !root_spelling_ok(a.values[.Store]) {
		note(&f.facts.out_of_range, &f.out_of_range, "--store")
	}
}

@(private)
SUBMIT_SELECTORS :: bit_set[Option]{.Endpoint, .Remote, .Selected}
@(private)
SUBMIT_ROUTE :: SUBMIT_SELECTORS + bit_set[Option]{.Profile_Dir, .Submit_Stdin}
@(private)
SUBMIT_OPTIONS :: SUBMIT_ROUTE + EFFECTIVE_OPTIONS + bit_set[Option]{.Output, .Timeout_Ms, .Max_Steps}

@(private)
submit_admission :: proc(a: ^Arguments, f: ^Findings) -> Refusal {
	p := a.present
	selectors := card(p & SUBMIT_SELECTORS)
	if selectors > 1 || (.Endpoint in p && .Profile_Dir in p) {
		note(&f.facts.conflict, &f.conflict, "remote selection")
	}
	f.unsupported = f.submit_unsupported
	if .Endpoint in p && .Submit_Stdin not_in p {f.unsupported = f.legacy_unsupported}
	f.facts.unsupported = f.unsupported != ""
	if selectors == 0 {note(&f.facts.missing, &f.missing, "remote selection")}
	if .Endpoint not_in p && .Profile_Dir not_in p {note(&f.facts.missing, &f.missing, "--profile-dir")}
	if .Submit_Stdin not_in p {note(&f.facts.missing, &f.missing, "--submit-stdin")}
	if a.n_positional != 1 {note(&f.facts.missing, &f.missing, "workflow name")}
	if a.n_positional == 1 && !names_workflow(a.positional[0]) {
		note(&f.facts.bad_snapshot, &f.selection, "workflow name")
	}
	if a.values[.Disable_Default_Loop_Guard] == "true" && (.Max_Steps in p || .Max_Loop_Iterations in p) {
		note(&f.facts.conflict, &f.conflict, "--disable-default-loop-guard")
	}
	numbers(a, f, max(u64))
	effective_numbers(a, f)
	if .Output in p && a.values[.Output] != "json" {
		note(&f.facts.bad_snapshot, &f.selection, "--output")
	}
	refusal := refuse(f^)
	if refusal.code == .None && .Endpoint in p && a.values[.Endpoint] == "" {
		return {.Missing_Value, "--endpoint"}
	}
	return refusal
}

@(private)
effective_numbers :: proc(a: ^Arguments, f: ^Findings) {
	_ = bounded_value(a, f, .Max_Concurrency, 256)
	_ = bounded_value(a, f, .Max_Loop_Iterations, MAX_STEP_BUDGET)
	_ = bounded_value(a, f, .Default_Timeout_Ms, MAX_TIMEOUT_MS)
}

parse_run :: proc(args: []string) -> (Run_Options, Refusal) {
	// Enable local JSON here when the top-level consumer can deliver that reply.
	return parse_run_options(args, false)
}

// Claims Output at a scanned option boundary, even when parsing then fails.
// On decline the standalone consumer keeps its original argv and grammar.
// Returned strings borrow argv or are literals.
parse_named_alias :: proc(args: []string) -> (Run_Options, Refusal, bool) {
	o, refusal := parse_run_options(args, true)
	if .Output not_in o.present {return {}, {}, false}
	if refusal.code == .None && (o.route != .Named || o.reply != .Named_JSON) {
		refusal = {.Unsupported, "--output"}
	}
	return o, refusal, true
}

@(private)
parse_run_options :: proc(args: []string, allow_named_json: bool) -> (o: Run_Options, refusal: Refusal) {
	if help_requested(args) {
		o.help = true
		return o, {}
	}
	f: Findings
	refusal = scan(args, RUN_OPTIONS, &o.args, &f, true)
	if refusal.code != .None {return o, refusal}
	if o.n_positional > 1 {return o, {.Invalid_Argument, ""}}
	p := o.present
	if p & SUBMIT_ROUTE != {} {
		o.route = .Submit
		return o, submit_admission(&o.args, &f)
	}
	o.route = .Catalog if .Catalog_Snapshot in p else .Durable if .Store in p else .Standalone
	if o.route == .Standalone && .Run_Id not_in p && o.n_positional == 1 && names_workflow(o.positional[0]) {
		o.route = .Named
	}
	named_json := allow_named_json && o.route == .Named && .Output in p
	f.unsupported = f.named_unsupported if named_json else f.legacy_unsupported
	f.facts.unsupported = f.unsupported != ""

	if (.Store in p) != (.Run_Id in p) {note(&f.facts.missing, &f.missing, "--store and --run-id")}
	if o.route == .Catalog && (.Store not_in p || .Run_Id not_in p) {
		note(&f.facts.missing, &f.missing, "--store and --run-id")
	}
	if o.route == .Standalone || o.route == .Durable {
		if o.n_positional != 1 {note(&f.facts.missing, &f.missing, "workflow file")}
	}
	unbound := EFFECTIVE_ONLY if o.route != .Durable else {}
	if o.route == .Standalone {unbound += EFFECTIVE_OPTIONS}
	if o.route == .Standalone || o.route == .Durable {unbound += {.Allow_Dependency}}
	for option in Option {
		if option in (p & unbound) {note(&f.facts.unsupported, &f.unsupported, OPTION_NAMES[option])}
	}
	if o.route == .Durable && o.values[.Disable_Default_Loop_Guard] == "true" &&
	   (.Max_Steps in p || .Max_Loop_Iterations in p) {
		note(&f.facts.conflict, &f.conflict, "--disable-default-loop-guard")
	}

	grant := p & (CLAUDE_GRANT + STANDALONE_GRANT + bit_set[Option]{.Model})
	authorized := .Authorize_Launch in p
	complete := card(grant) == 0
	if authorized {
		if o.route == .Standalone {
			// flowrun judges the rest of the provider tuple before any read.
			complete = .Workdir in p && card(p & PROVIDERS) == 1
		} else {
			complete = p & CLAUDE_GRANT == CLAUDE_GRANT
		}
	}
	if !complete {note(&f.facts.partial_grant, &f.partial_grant, "--authorize-launch")}
	if o.route != .Standalone {
		for option in Option {
			if option in p && option in STANDALONE_GRANT {note(&f.facts.unsupported, &f.unsupported, OPTION_NAMES[option])}
		}
	}

	numbers(&o.args, &f, max(u64))
	if o.route == .Durable {
		effective_numbers(&o.args, &f)
	}
	if o.route == .Catalog {
		key, ok := parse_snapshot(o.values[.Catalog_Snapshot])
		if !ok {
			note(&f.facts.bad_snapshot, &f.selection, "--catalog-snapshot")
		} else if o.n_positional == 1 && o.positional[0] != key.id {
			note(&f.facts.bad_snapshot, &f.selection, "workflow does not match the snapshot")
		}
		o.snapshot = key
	}
	if named_json && o.values[.Output] != "" && o.values[.Output] != "json" {
		note(&f.facts.bad_snapshot, &f.selection, "--output")
	}
	refusal = refuse(f)
	if refusal.code == .None && named_json {
		if o.values[.Output] == "" {return o, {.Missing_Value, "--output"}}
		o.reply = .Named_JSON
	}
	return o, refusal
}

parse_workflow_call :: proc(args: []string) -> (o: Call_Options, refusal: Refusal) {
	if help_requested(args) {
		o.help = true
		return o, {}
	}
	f: Findings
	refusal = scan(args, CALL_OPTIONS, &o.args, &f)
	if refusal.code != .None {return o, refusal}
	p := o.present

	if o.n_positional != 2 {note(&f.facts.missing, &f.missing, "caller and target workflow")}
	for option in ([?]Option{.Caller_Expected, .Target_Expected, .Store, .Run_Id, .Timeout_Ms, .Max_Steps}) {
		if option not_in p {note(&f.facts.missing, &f.missing, OPTION_NAMES[option])}
	}
	grant := p & CLAUDE_GRANT
	complete := grant == CLAUDE_GRANT if .Authorize_Launch in p else card(grant) == 0
	if !complete {note(&f.facts.partial_grant, &f.partial_grant, "--authorize-launch")}

	numbers(&o.args, &f, u64(max(i64)))
	caller_ok, target_ok: bool
	o.caller_key, caller_ok = parse_snapshot(o.values[.Caller_Expected])
	o.target_key, target_ok = parse_snapshot(o.values[.Target_Expected])
	if .Caller_Expected in p && (!caller_ok || o.caller_key.id != o.positional[0]) {
		note(&f.facts.bad_snapshot, &f.selection, "--caller-expected")
	}
	if .Target_Expected in p && (!target_ok || o.target_key.id != o.positional[1]) {
		note(&f.facts.bad_snapshot, &f.selection, "--target-expected")
	}
	if caller_ok && target_ok && o.caller_key.authority != o.target_key.authority {
		note(&f.facts.bad_snapshot, &f.selection, "catalog authority")
	}
	if o.n_positional == 2 && o.positional[0] == o.positional[1] {
		note(&f.facts.bad_snapshot, &f.selection, "self call")
	}
	return o, refuse(f)
}

MAX_DELEGATED :: 40

// The argv of the existing runner that serves one admitted run. Options come
// first. A file operand is last. --timeout-ms becomes --deadline-ms.
delegated_tail :: proc(o: ^Run_Options, buf: ^[MAX_DELEGATED]string) -> []string {
	n := 0
	put :: proc(buf: ^[MAX_DELEGATED]string, n: ^int, values: ..string) {
		for v in values {
			if n^ < len(buf) {
				buf[n^] = v
				n^ += 1
			}
		}
	}
	if o.route == .Durable || o.route == .Catalog {put(buf, &n, "--store", o.values[.Store], "--run-id", o.values[.Run_Id])}
	if o.route == .Catalog {put(buf, &n, "--catalog-snapshot", o.values[.Catalog_Snapshot])}
	if .Max_Steps in o.present {put(buf, &n, "--max-steps", o.values[.Max_Steps])}
	if .Timeout_Ms in o.present {put(buf, &n, "--deadline-ms", o.values[.Timeout_Ms])}
	if .Deadline_Ms in o.present {put(buf, &n, "--deadline-ms", o.values[.Deadline_Ms])}
	for option in Option {
		if option not_in o.present {continue}
		if option == .Authorize_Launch || option == .Trusted_Profile {
			put(buf, &n, OPTION_NAMES[option])
		} else if option in (CLAUDE_GRANT + STANDALONE_GRANT + bit_set[Option]{.Model}) {
			put(buf, &n, OPTION_NAMES[option], o.values[option])
		}
	}
	if o.route == .Standalone || o.route == .Durable {put(buf, &n, o.positional[0])}
	return buf[:n]
}

// Classifies a launch operand for an adapter which already owns its argv
// prefix. A base option's operand must never be rescanned as a flag.
launch_option :: proc(arg: string) -> (effective, takes_next: bool) {
	name := arg
	attached := false
	for i in 0..<len(arg) {
		if arg[i] == '=' {name = arg[:i]; attached = true; break}
	}
	for spelling, option in OPTION_NAMES {
		if name == spelling {
			return option in EFFECTIVE_OPTIONS, !attached && option not_in FLAG_OPTIONS
		}
	}
	return false, false
}
