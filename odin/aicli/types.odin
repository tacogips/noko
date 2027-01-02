package aicli

// Value types, constants, the exit table and the fixed messages of `noko ai run`.
//
// Contract: odin/aicli/design.md, proved model: proofs/Aicli.lean, model:
// aicli.qnt. Everything in this file is pure. Strings in `Request` borrow argv
// (or, for a stdin prompt, nothing until it is read); nothing is copied.
//
// Overflow: `stdin_reads`, `launches` are incremented, never assigned, and the
// phase order bounds them by one. `faults` saturates at 255. `deadline_ms`,
// `limit_ms` and elapsed time are u64 milliseconds, at most 86 399 000. Exit
// codes fit u8. Argument numbers are i32 and at most cliargs.MAX_ARGS + 3.

import "../adapter"
import "../cliargs"
import agent "../../vendor/miko/agent"

VERSION :: #config(NOKO_VERSION, "0.0.0-dev")
DEFAULT_DEADLINE_MS :: 300_000
CHILD_PATH :: "/usr/bin:/bin"
STDIN_SLICE_MS :: 20
RUN_ITEMS :: 25
MAX_PROMPT_BYTES :: adapter.MAX_PROMPT_BYTES

Consent :: enum u8 {
	Absent = 0,
	Granted,
}

Prompt_Source :: enum u8 {
	None = 0,
	Literal,
	Stdin,
}

// Borrowed from argv. Valid only when Decision.kind == .Run.
Request :: struct {
	usage:       bool,
	consent:     Consent,
	route:       adapter.Route,
	effort:      agent.Effort,
	trusted_profile: bool,
	executable:  string,
	working_dir: string,
	home:        string,
	model:       string, // "" when absent
	deadline_ms: u64, // 1 ..= adapter.MAX_DEADLINE_MS
	source:      Prompt_Source,
	prompt:      string, // Literal only; "" for Stdin until read
	// Local protocol routes only (route is one of the five). Borrowed from argv.
	// `executable`, `working_dir` and `model` carry the launcher grant and the
	// requested model; `grant_model` is the independent host model grant.
	scratch_root: string,
	grant_model:  string,
	// Standalone Cursor route only. `executable` is the --cursor launcher.
	tmp_dir: string,
	// HTTP provider routes only (route is one of the five). Borrowed from argv.
	// `model` and `grant_model` carry the request and the independent grant.
	endpoint:       string,
	grant_provider: string,
	grant_endpoint: string,
	credential_fd:  i32, // -1 when absent
	revoke_fd:      i32, // -1 when absent
	test_loopback:  bool, // explicit synthetic loopback run, no credential
}

// What a host reports before the prompt is read. The host sees every grant
// field, never the prompt.
Http_Check :: enum u8 {
	Ok,
	Invalid, // grant, endpoint or descriptor is not what the command names: usage class
	Blocked, // a valid binding the host will not serve: policy class
}

// Bounded, payload-free facts of one HTTP turn for the status line.
Http_Facts :: struct {
	status:         u16,
	fault:          string, // static enum name of the first observed fault, "None" for none
	client_error:   int,
	client_phase:   int,
	possible_write: bool,
	sends, dials, writes, heads, chunks: int,
}

Stop :: enum u8 {
	None = 0,
	Help,
	Version,
	Completed,
	// usage, decided from argv alone
	Syntax,
	Unknown_Command,
	Consent_Required,
	Executable_Required,
	Executable_Not_Absolute,
	Route_Conflict,
	Trust_Required,
	Codex_Options_Invalid,
	Effort_Invalid,
	Model_Invalid,
	Workdir_Required,
	Workdir_Not_Absolute,
	Home_Required,
	Home_Not_Absolute,
	Model_Empty,
	Deadline_Invalid,
	Prompt_Conflict,
	Prompt_Required,
	Prompt_Arity,
	Prompt_Too_Large,
	// stdin stage
	Stdin_Terminal,
	Stdin_Failed,
	// before or after dispatch
	Cancelled,
	Timed_Out,
	// after dispatch, from the adapter outcome
	Run_Rejected,
	Run_Blocked,
	Run_Failed,
	Unverified,
	// output and internal
	Output_Failed,
	Internal,
	// Local protocol routes, appended so no earlier value is renumbered.
	// All are usage errors decided from argv alone, before stdin or any resource.
	Protocol_Unknown,
	Protocol_Conflict,
	Protocol_Option_Invalid,
	Protocol_Grant_Invalid,
	Protocol_Model_Invalid,
	Protocol_Path_Invalid,
	// After argv, before stdin: the filesystem is not what the grant names.
	Protocol_Host_Invalid,
	// Standalone Cursor route, appended. Argv rows except the host check, which
	// reuses Protocol_Host_Invalid.
	Cursor_Conflict,
	Cursor_Option_Invalid,
	Cursor_Trust_Required,
	Cursor_Model_Invalid,
	Cursor_Path_Invalid,
	// HTTP provider routes, appended so no earlier value is renumbered. All but
	// Http_Host_Invalid and Http_Host_Blocked are usage errors decided from argv.
	Http_Unknown,
	Http_Conflict,
	Http_Option_Invalid,
	Http_Grant_Invalid,
	Http_Model_Invalid,
	Http_Endpoint_Invalid,
	Http_Credential_Invalid,
	// After argv, before stdin: the endpoint or descriptor is not valid (exit 2).
	Http_Host_Invalid,
	// After argv, before stdin: a valid binding this host does not serve (exit 3).
	Http_Host_Blocked,
}

// Zero value is Usage with stop None: a forgotten decision never runs.
Decision_Kind :: enum u8 {
	Usage = 0,
	Help,
	Version,
	Run,
}

Decision :: struct {
	kind:    Decision_Kind,
	stop:    Stop, // a usage stop when kind == .Usage
	diag:    cliargs.Diagnostic, // set only for stop == .Syntax
	offset:  i32, // 0 top level, 2 run tail (for the argument number)
	request: Request,
}

Phase :: enum u8 {
	Start,
	Need_Stdin,
	Ready,
	Running,
	Report,
	Done,
}

Stdout_Kind :: enum u8 {
	None = 0,
	Help,
	Version,
	Result,
}

Stdin_Status :: enum u8 {
	Ok,
	Terminal,
	Too_Large,
	Failed,
	Cancelled,
	Timed_Out,
}

Machine :: struct {
	phase:       Phase,
	usage_report_started: bool, // consume before invoking the usage sink
	publication_started: bool, // consume the single report authorization before calling the host
	stop:        Stop,
	consent:     Consent,
	source:      Prompt_Source,
	stdout:      Stdout_Kind,
	reason:      adapter.Reason, // adapter reason after dispatch, else .None
	stdin_reads: u8, // incremented on each accepted stdin call; at most 1
	launches:    u8, // incremented on each `go`; at most 1
	faults:      u8, // refused out-of-order calls, saturating
	limit_ms:    u64, // deadline handed to the adapter, 0 before dispatch
}

// What the shell needs from a Step_Outcome. No text.
Outcome_View :: struct {
	reason:          adapter.Reason,
	stop:            adapter.Stop_Class,
	evidence_all:    bool, // outcome.evidence == adapter.ALL_EVIDENCE
	turn_completed:  bool,
	cleanup_failed:  bool,
	unknown_outcome: bool,
	text_bytes:      u64,
}

// exit_code is a total function of Stop. The unreachable None maps to 1.
exit_code :: proc "contextless" (s: Stop) -> int {
	switch s {
	case .Help, .Version, .Completed:
		return 0
	case .None, .Stdin_Failed, .Run_Failed, .Unverified, .Output_Failed, .Internal:
		return 1
	case .Syntax, .Unknown_Command, .Consent_Required, .Executable_Required, .Executable_Not_Absolute,
	     .Workdir_Required, .Workdir_Not_Absolute, .Home_Required, .Home_Not_Absolute, .Model_Empty,
	     .Route_Conflict, .Trust_Required, .Codex_Options_Invalid, .Effort_Invalid, .Model_Invalid,
	     .Deadline_Invalid, .Prompt_Conflict, .Prompt_Required, .Prompt_Arity, .Prompt_Too_Large,
	     .Stdin_Terminal, .Run_Rejected, .Protocol_Unknown, .Protocol_Conflict, .Protocol_Option_Invalid,
	     .Protocol_Grant_Invalid, .Protocol_Model_Invalid, .Protocol_Path_Invalid, .Protocol_Host_Invalid,
	     .Cursor_Conflict, .Cursor_Option_Invalid, .Cursor_Trust_Required, .Cursor_Model_Invalid, .Cursor_Path_Invalid,
	     .Http_Unknown, .Http_Conflict, .Http_Option_Invalid, .Http_Grant_Invalid, .Http_Model_Invalid,
	     .Http_Endpoint_Invalid, .Http_Credential_Invalid, .Http_Host_Invalid:
		return 2
	case .Run_Blocked, .Http_Host_Blocked:
		return 3
	case .Timed_Out:
		return 124
	case .Cancelled:
		return 130
	}
	return 1
}

// The sixteen argv rows of design section 5 plus the unreachable `Internal`
// row. A `Usage` decision may carry only these (design review R3).
usage_stop :: proc "contextless" (s: Stop) -> bool {
	#partial switch s {
	case .Syntax, .Unknown_Command, .Consent_Required, .Executable_Required, .Executable_Not_Absolute,
	     .Workdir_Required, .Workdir_Not_Absolute, .Home_Required, .Home_Not_Absolute, .Model_Empty,
	     .Route_Conflict, .Trust_Required, .Codex_Options_Invalid, .Effort_Invalid, .Model_Invalid,
	     .Deadline_Invalid, .Prompt_Conflict, .Prompt_Required, .Prompt_Arity, .Prompt_Too_Large,
	     .Internal, .Protocol_Unknown, .Protocol_Conflict, .Protocol_Option_Invalid,
	     .Protocol_Grant_Invalid, .Protocol_Model_Invalid, .Protocol_Path_Invalid,
	     .Cursor_Conflict, .Cursor_Option_Invalid, .Cursor_Trust_Required, .Cursor_Model_Invalid, .Cursor_Path_Invalid,
	     .Http_Unknown, .Http_Conflict, .Http_Option_Invalid, .Http_Grant_Invalid, .Http_Model_Invalid,
	     .Http_Endpoint_Invalid, .Http_Credential_Invalid:
		return true
	}
	return false
}

// Stops reported with the "usage" shape of stderr: argv rows only.
argv_stop :: proc "contextless" (s: Stop) -> bool {
	return usage_stop(s) && s != .Internal
}

// One literal per stop. None takes a parameter and none contains argv bytes.
stop_message :: proc "contextless" (s: Stop) -> string {
	switch s {
	case .None:                    return "no error"
	case .Help:                    return "help"
	case .Version:                 return "version"
	case .Completed:               return "completed"
	case .Syntax:                  return "invalid command line"
	case .Unknown_Command:         return "unknown command"
	case .Consent_Required:        return "launch not authorized: --authorize-launch is required"
	case .Executable_Required:     return "exactly one of --claude or --codex is required"
	case .Executable_Not_Absolute: return "executable must be an absolute path"
	case .Route_Conflict: return "choose exactly one of --claude or --codex"
	case .Trust_Required: return "--trusted-profile is required for Codex"
	case .Codex_Options_Invalid: return "Codex options require --codex"
	case .Effort_Invalid: return "invalid --effort"
	case .Model_Invalid: return "--model must be 1 to 256 visible ASCII bytes without spaces, not starting with '-'"
	case .Workdir_Required:        return "--workdir is required"
	case .Workdir_Not_Absolute:    return "--workdir must be an absolute path"
	case .Home_Required:           return "--home is required"
	case .Home_Not_Absolute:       return "--home must be an absolute path"
	case .Model_Empty:             return "--model must not be empty"
	case .Deadline_Invalid:        return "--deadline-ms must be 1 to 86399000 milliseconds"
	case .Prompt_Conflict:         return "choose --prompt-stdin or -- PROMPT, not both"
	case .Prompt_Required:         return "a prompt is required: --prompt-stdin or -- PROMPT"
	case .Prompt_Arity:            return "exactly one prompt argument must follow --"
	case .Prompt_Too_Large:        return "prompt is larger than 1048576 bytes"
	case .Stdin_Terminal:          return "standard input is a terminal"
	case .Stdin_Failed:            return "reading standard input failed"
	case .Cancelled:               return "cancelled"
	case .Timed_Out:               return "deadline expired"
	case .Run_Rejected:            return "the run was rejected before launch"
	case .Run_Blocked:             return "the run was blocked by policy"
	case .Run_Failed:              return "the run failed"
	case .Unverified:              return "completion could not be verified"
	case .Output_Failed:           return "writing the result failed"
	case .Internal:                return "internal error"
	case .Protocol_Unknown:        return "--protocol must be pi-rpc, cursor-acp, kiro-acp, opencode-acp or muse-acp"
	case .Protocol_Conflict:       return "--protocol cannot be combined with --claude or --codex"
	case .Protocol_Option_Invalid: return "protocol routes accept no --home, --trusted-profile or --effort"
	case .Protocol_Grant_Invalid:  return "--grant-launcher must name the same profile as --protocol, with --executable and --scratch-root"
	case .Protocol_Model_Invalid:  return "--model and --grant-model must be the same model, 1 to 256 visible ASCII bytes without spaces, not starting with '-'"
	case .Protocol_Path_Invalid:   return "--executable, --workdir and --scratch-root must be clean, separate absolute paths"
	case .Protocol_Host_Invalid:   return "the launcher grant does not match the filesystem"
	case .Cursor_Conflict:        return "--cursor cannot be combined with --claude, --codex or --protocol"
	case .Cursor_Option_Invalid:   return "--cursor accepts no --effort, --executable, --grant-launcher or --scratch-root, and --tmp-dir requires --cursor"
	case .Cursor_Trust_Required:   return "--trusted-profile is required for --cursor"
	case .Cursor_Model_Invalid:    return "--model and --grant-model must be the same model, 1 to 256 visible ASCII bytes without spaces, not starting with '-'"
	case .Cursor_Path_Invalid:     return "--cursor, --workdir, --home and --tmp-dir must be clean, separate absolute paths"
	case .Http_Unknown:            return "--http must be cursor-api, openai, anthropic, gemini or openrouter"
	case .Http_Conflict:           return "--http cannot be combined with --claude, --codex or --protocol"
	case .Http_Option_Invalid:     return "HTTP routes accept no --home, --workdir, --executable, --scratch-root, --trusted-profile or --effort"
	case .Http_Grant_Invalid:      return "--grant-provider must name the same provider as --http, with --grant-endpoint"
	case .Http_Model_Invalid:      return "--model and --grant-model must be the same model, 1 to 256 visible ASCII bytes without spaces, not starting with '-'"
	case .Http_Endpoint_Invalid:   return "--endpoint and --grant-endpoint must be the same exact base"
	case .Http_Credential_Invalid: return "choose exactly one of --credential-fd FD or --test-loopback, and --revoke-fd needs a distinct FD"
	case .Http_Host_Invalid:       return "the endpoint or descriptor is not valid for this provider"
	case .Http_Host_Blocked:       return "the endpoint is not served by this host"
	}
	return "internal error"
}
