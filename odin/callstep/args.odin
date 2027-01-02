package callstep

// The grammar of `noko call-step <workflow> <step-id> [options]`
// (docs/migration/noko-catalog-single-step.md). Parsing reads argv only and
// opens nothing. Every string borrows argv.

MAX_DEPENDENCIES :: 64
MAX_TIMEOUT_MS :: 86_399_000
MAX_STEP_BUDGET :: 256

HELP_TEXT :: "usage: noko call-step <workflow> <step-id> --expected AUTHORITY/ID/N --store ROOT --run-id ID --timeout-ms N --max-steps N [--variables JSON|@FILE] [--message-json JSON|@FILE | --message-file FILE] [--allow-dependency ID]... [--authorize-launch --claude PATH --workdir DIR --home DIR] [--prompt-variant NAME] [--mock-scenario FILE | --resume-step-exec ID --continue-session ID | --save-conversation]\n" +
	"Each continuation selector may be supplied alone. A saved execution ID has the form call-<run>-<ordinal>-<serial>.\n"

Usage_Code :: enum u8 {
	None,
	Invalid_Argument,
	Missing_Value,
	Repeated,
	Unknown,
	Unsupported,
	Conflict,
	Out_Of_Range,
	Missing_Required,
	Partial_Grant,
}

Option :: enum u8 {
	Expected,
	Store,
	Run_Id,
	Timeout_Ms,
	Max_Steps,
	Variables,
	Message_Json,
	Message_File,
	Claude,
	Workdir,
	Home,
	Mock_Scenario,
	Resume_Step_Exec,
	Continue_Session,
	Prompt_Variant,
	Save_Conversation,
}

@(private)
OPTION_NAMES := [Option]string {
	.Expected         = "expected",
	.Store            = "store",
	.Run_Id           = "run-id",
	.Timeout_Ms       = "timeout-ms",
	.Max_Steps        = "max-steps",
	.Variables        = "variables",
	.Message_Json     = "message-json",
	.Message_File     = "message-file",
	.Claude           = "claude",
	.Workdir          = "workdir",
	.Home             = "home",
	.Mock_Scenario    = "mock-scenario",
	.Resume_Step_Exec = "resume-step-exec",
	.Continue_Session = "continue-session",
	.Prompt_Variant   = "prompt-variant",
	.Save_Conversation = "save-conversation",
}

// Options that the Rust command dropped or the native host never offers.
@(private)
REFUSED_NAMES := [?]string {
	"supervisor-mode",
	"workflow-definition-dir",
	"session-store",
	"artifact-root",
	"config",
	"env",
	"sandbox",
	"container",
	"output",
}

Options :: struct {
	help:           bool,
	workflow, step: string,
	values:         [Option]string,
	present:        bit_set[Option],
	authorize:      bool,
	dependencies:   [MAX_DEPENDENCIES]string,
	n_dependencies: int,
	run_id:         u64,
	timeout_ms:     u64,
	max_steps:      u32,
}

// name is a fixed literal that is safe to print, never supplied text.
Usage_Error :: struct {
	code: Usage_Code,
	name: string,
}

@(private)
bounded_decimal :: proc(s: string, limit: u64) -> (u64, bool) {
	text := s
	if len(text) > 0 && text[0] == '+' {text = text[1:]}
	if len(text) == 0 {return 0, false}
	n: u64
	for c in transmute([]u8)text {
		if c < '0' || c > '9' {return 0, false}
		d := u64(c - '0')
		if n > (limit - d) / 10 {return 0, false}
		n = n * 10 + d
	}
	return n, n > 0
}

@(private)
grant_options :: bit_set[Option]{.Claude, .Workdir, .Home}

parse :: proc(args: []string) -> (o: Options, err: Usage_Error) {
	if len(args) == 1 && (args[0] == "--help" || args[0] == "-h") {
		o.help = true
		return o, {}
	}
	positional := 0
	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if len(arg) == 0 {return o, {code = .Invalid_Argument}}
		if arg[0] != '-' {
			switch positional {
			case 0: o.workflow = arg
			case 1: o.step = arg
			case: return o, {code = .Invalid_Argument}
			}
			positional += 1
			continue
		}
		if len(arg) < 3 || arg[1] != '-' {return o, {code = .Invalid_Argument}}
		name := arg[2:]
		value := ""
		attached := false
		for c, k in transmute([]u8)name {
			if c == '=' {
				name, value, attached = name[:k], name[k + 1:], true
				break
			}
		}
		for refused in REFUSED_NAMES {
			if name == refused {return o, {code = .Unsupported, name = refused}}
		}
		if name == "authorize-launch" {
			if attached {return o, {code = .Invalid_Argument, name = "authorize-launch"}}
			if o.authorize {return o, {code = .Repeated, name = "authorize-launch"}}
			o.authorize = true
			continue
		}
		dependency := name == "allow-dependency"
		option: Option
		known := false
		for candidate, key in OPTION_NAMES {
			if candidate == name {option, known = key, true}
		}
		if !known && !dependency {return o, {code = .Unknown}}
		label := "allow-dependency" if dependency else OPTION_NAMES[option]
		if option == .Save_Conversation && !dependency {
			if attached {return o, {code = .Invalid_Argument, name = label}}
			if option in o.present {return o, {code = .Repeated, name = label}}
			o.present += {option}
			continue
		}
		if !attached {
			if i + 1 >= len(args) {return o, {code = .Missing_Value, name = label}}
			i += 1
			value = args[i]
			if len(value) >= 2 && value[:2] == "--" {return o, {code = .Missing_Value, name = label}}
		}
		if len(value) == 0 {return o, {code = .Missing_Value, name = label}}
		if dependency {
			if o.n_dependencies >= MAX_DEPENDENCIES {return o, {code = .Out_Of_Range, name = label}}
			for prior in o.dependencies[:o.n_dependencies] {
				if prior == value {return o, {code = .Repeated, name = label}}
			}
			o.dependencies[o.n_dependencies] = value
			o.n_dependencies += 1
			continue
		}
		if option in o.present {return o, {code = .Repeated, name = label}}
		o.present += {option}
		o.values[option] = value
	}
	if positional != 2 {return o, {code = .Invalid_Argument}}

	// Conflicts keep the historical precedence and precede any file access.
	if .Message_Json in o.present && .Message_File in o.present {
		return o, {code = .Conflict, name = "message-json and message-file"}
	}
	if .Mock_Scenario in o.present && (.Resume_Step_Exec in o.present || .Continue_Session in o.present) {
		return o, {code = .Conflict, name = "agent resume and mock-scenario"}
	}
	if .Save_Conversation in o.present && card(o.present & {.Mock_Scenario, .Resume_Step_Exec, .Continue_Session}) != 0 {
		return o, {code = .Conflict, name = "save-conversation and scenario or resume"}
	}

	for required in ([?]Option{.Expected, .Store, .Run_Id, .Timeout_Ms, .Max_Steps}) {
		if required not_in o.present {return o, {code = .Missing_Required, name = OPTION_NAMES[required]}}
	}
	grant := o.present & grant_options
	complete := grant == grant_options if o.authorize else card(grant) == 0
	if !complete {
		return o, {code = .Partial_Grant, name = "authorize-launch"}
	}
	// Historical syntax first (positive signed 32-bit), then the native ceiling.
	run_id, run_ok := bounded_decimal(o.values[.Run_Id], u64(max(i64)))
	if !run_ok {return o, {code = .Out_Of_Range, name = "run-id"}}
	timeout, timeout_ok := bounded_decimal(o.values[.Timeout_Ms], u64(max(i32)))
	if !timeout_ok || timeout > MAX_TIMEOUT_MS {return o, {code = .Out_Of_Range, name = "timeout-ms"}}
	steps, steps_ok := bounded_decimal(o.values[.Max_Steps], u64(max(i32)))
	if !steps_ok || steps > MAX_STEP_BUDGET {return o, {code = .Out_Of_Range, name = "max-steps"}}
	o.run_id, o.timeout_ms, o.max_steps = run_id, timeout, u32(steps)
	return o, {}
}
