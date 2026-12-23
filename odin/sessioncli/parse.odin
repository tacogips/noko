// Grammar, decisions and views of `noko session continue`, `progress`,
// `rerun`, `resume` and `step-runs`
// (docs/migration/noko-cli-session-history-and-resume.md). Pure: no IO, store,
// provider or GraphQL imports.
package sessioncli

import "core:mem"
import "../cliargs"

Action :: enum u8 {
	Continue,
	Progress,
	Rerun,
	Resume,
	Step_Runs,
}

ACTION_NAMES := [Action]string {
	.Continue  = "continue",
	.Progress  = "progress",
	.Rerun     = "rerun",
	.Resume    = "resume",
	.Step_Runs = "step-runs",
}

action_of :: proc(word: string) -> (action: Action, ok: bool) {
	for candidate in Action {
		if ACTION_NAMES[candidate] == word {return candidate, true}
	}
	return .Continue, false
}

Option :: enum u8 {
	Scope,
	Output,
	Mock_Scenario,
	Message_Json,
	Message_File,
	Prompt_Variant,
	Continue_Session,
	Resume_Step_Exec,
	Follow,
	Include_Children,
	Poll_Interval,
	Max_Steps,
	Preserve_History,
	Retry_Failed_Step,
	Acknowledge_Interrupted,
	Cancel_Interrupted,
	// Store locators. Accepted on every verb and left out of the help lines.
	Store,
	Profile_Dir,
	Profile,
}

LOCATOR_OPTIONS :: bit_set[Option; u32]{.Store, .Profile_Dir, .Profile}

OPTION_NAMES := [Option]string {
	.Scope                   = "scope",
	.Output                  = "output",
	.Mock_Scenario           = "mock-scenario",
	.Message_Json            = "message-json",
	.Message_File            = "message-file",
	.Prompt_Variant          = "prompt-variant",
	.Continue_Session        = "continue-session",
	.Resume_Step_Exec        = "resume-step-exec",
	.Follow                  = "follow",
	.Include_Children        = "include-children",
	.Poll_Interval           = "poll-interval",
	.Max_Steps               = "max-steps",
	.Preserve_History        = "preserve-history",
	.Retry_Failed_Step       = "retry-failed-step",
	.Acknowledge_Interrupted = "acknowledge-interrupted",
	.Cancel_Interrupted      = "cancel-interrupted",
	.Store                   = "store",
	.Profile_Dir             = "profile-dir",
	.Profile                 = "profile",
}

// Each list is in help order.
@(private)
CONTINUE_OPTIONS := [?]Option{.Scope, .Output, .Mock_Scenario, .Message_Json, .Message_File, .Prompt_Variant, .Continue_Session, .Resume_Step_Exec, .Follow}
@(private)
PROGRESS_OPTIONS := [?]Option{.Output, .Include_Children, .Follow, .Poll_Interval}
@(private)
RERUN_OPTIONS := [?]Option{.Scope, .Output, .Mock_Scenario, .Max_Steps, .Preserve_History}
@(private)
RESUME_OPTIONS := [?]Option{.Scope, .Output, .Mock_Scenario, .Max_Steps, .Retry_Failed_Step, .Acknowledge_Interrupted, .Cancel_Interrupted}
@(private)
STEP_RUNS_OPTIONS := [?]Option{.Message_Json, .Message_File, .Prompt_Variant, .Continue_Session, .Resume_Step_Exec, .Follow, .Output}

options_of :: proc(action: Action) -> []Option {
	switch action {
	case .Continue:  return CONTINUE_OPTIONS[:]
	case .Progress:  return PROGRESS_OPTIONS[:]
	case .Rerun:     return RERUN_OPTIONS[:]
	case .Resume:    return RESUME_OPTIONS[:]
	case .Step_Runs: return STEP_RUNS_OPTIONS[:]
	}
	return nil
}

// Follow takes a value for step-runs only.
is_switch :: proc(action: Action, option: Option) -> bool {
	#partial switch option {
	case .Follow:
		return action != .Step_Runs
	case .Include_Children, .Preserve_History, .Retry_Failed_Step, .Cancel_Interrupted:
		return true
	}
	return false
}

// Strings borrow argv. `positionals` and `acknowledged` are allocated.
Request :: struct {
	action:       Action,
	seen:         bit_set[Option; u32],
	value:        [Option]string, // the last occurrence wins
	positionals:  [dynamic]string,
	acknowledged: [dynamic]string,
	help:         bool,
	repeated_locator: bool,
}

Failure_Code :: enum u8 {
	None,
	Unknown_Option,
	Invalid_Option,
	Missing_Value,
	Invalid_Arguments,
	Unsupported_Output,
	Out_Of_Memory,
}

// `subject` borrows argv: the option name without dashes, or the output value.
Failure :: struct {
	code:    Failure_Code,
	subject: string,
}

@(private)
option_of :: proc(action: Action, name: string) -> (option: Option, ok: bool) {
	for candidate in options_of(action) {
		if OPTION_NAMES[candidate] == name {return candidate, true}
	}
	for candidate in LOCATOR_OPTIONS {
		if OPTION_NAMES[candidate] == name {return candidate, true}
	}
	return .Scope, false
}

// One store authority per request. A profile needs both of its parts.
@(private)
locators_ok :: proc(seen: bit_set[Option; u32]) -> bool {
	profile := seen & {.Profile_Dir, .Profile}
	if .Store in seen {return profile == {}}
	return profile == {} || profile == {.Profile_Dir, .Profile}
}

@(private)
store_value :: proc(request: ^Request, option: Option, value: string) -> bool {
	if option in LOCATOR_OPTIONS && option in request.seen {request.repeated_locator = true}
	request.seen += {option}
	request.value[option] = value
	if option == .Acknowledge_Interrupted {
		if _, err := append(&request.acknowledged, value); err != nil {return false}
	}
	return true
}

// `args` is argv after the verb.
parse :: proc(action: Action, args: []string, allocator: mem.Allocator) -> (request: Request, failure: Failure) {
	request.action = action
	request.positionals = make([dynamic]string, allocator)
	request.acknowledged = make([dynamic]string, allocator)
	for i := 0; i < len(args); i += 1 {
		token := cliargs.classify(args[i])
		switch token.kind {
		case .Positional:
			if _, err := append(&request.positionals, token.value); err != nil {return request, {.Out_Of_Memory, ""}}
		case .Terminator:
			return request, {.Invalid_Arguments, ""}
		case .Short:
			if token.name != "h" {return request, {.Invalid_Arguments, ""}}
			request.help = true
		case .Long:
			if token.name == "help" {
				request.help = true
				continue
			}
			option, known := option_of(action, token.name)
			if !known {return request, {.Unknown_Option, token.name}}
			value := ""
			if !is_switch(action, option) {
				if i + 1 >= len(args) || cliargs.classify(args[i + 1]).kind != .Positional {
					return request, {.Missing_Value, token.name}
				}
				i += 1
				value = args[i]
			}
			if !store_value(&request, option, value) {return request, {.Out_Of_Memory, ""}}
		case .Long_Attached:
			option, known := option_of(action, token.name)
			if !known && token.name == "scope" {return request, {.Unknown_Option, token.name}}
			if !known || token.value == "" || is_switch(action, option) {
				return request, {.Invalid_Option, token.name}
			}
			if !store_value(&request, option, token.value) {return request, {.Out_Of_Memory, ""}}
		}
	}
	if request.repeated_locator || !locators_ok(request.seen) {return request, {.Invalid_Arguments, ""}}
	if .Output in request.seen {
		output := request.value[.Output]
		if output != "json" && !(output == "text" && action == .Progress) {
			return request, {.Unsupported_Output, output}
		}
	}
	return request, {}
}
