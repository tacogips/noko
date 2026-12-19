package flowrun

// Local finite workflow runner (design.md). This file holds only constants and
// failure codes. No file, stream, environment or process effect lives in
// types.odin, plan.odin, machine.odin, run.odin or decide.odin; the effects are
// in cli.odin (through Cli_Host) and host_darwin.odin.

MAX_NODES        :: 128
MAX_STEPS        :: 128
MAX_TRANSITIONS  :: 256
MAX_BUDGET       :: 256
MAX_ITEMS        :: 8
MAX_CONCURRENCY  :: 2
MAX_TEXT_BYTES   :: 4096
MAX_JOINED_BYTES :: 196_633 // 2 + 8 * (2 + 6 * 4096) + 7
MAX_INPUT_BYTES  :: 1 << 20
MAX_DEADLINE_MS  :: 86_399_000
DEFAULT_DEADLINE_MS :: 300_000
MAX_PATH_BYTES   :: 4096
MAX_WORKDIR_BYTES :: 1023
MAX_HOME_BYTES   :: 4096
MAX_MODEL_BYTES  :: 128
POLL_MS          :: 20
FORMAT           :: "noko-local-v1"

CODEX_HELP_TEXT :: "usage: noko workflow run --codex PATH --authorize-launch --restricted-profile --workdir DIR --home DIR --codex-home DIR --model NAME [--deadline-ms N] [--max-steps N] [--usage] FILE\n" +
	"--restricted-profile asserts a tool-disabled executable and isolated directories.\n"

HELP_TEXT :: "usage: noko workflow run [--max-steps N] [--deadline-ms N] [--usage] [--authorize-launch --claude PATH --workdir DIR --home DIR [--model NAME]] FILE\n"

// The failure codes of design.md in processing order. `None` is success.
Code :: enum u8 {
	None,
	Usage,
	Io,
	Limit,
	Invalid_Json,
	Invalid_Plan,
	Denied,
	Cancelled,
	Timeout,
	Step_Limit,
	Failed,
	Internal,
	Out_Of_Memory,
	Write_Failed,
	// Codex route only (codexturn design.md item 7).
	Invalid_Prompt,
	Prompt_Too_Large,
	Protocol,
	Ambiguous,
	Provider_Error,
	Cleanup_Failed,
	Unverified,
}

// Fixed literals only. No payload, path, OS text or child text is ever added.
code_text :: proc "contextless" (c: Code) -> string {
	switch c {
	case .None:          return ""
	case .Usage:         return "usage"
	case .Io:            return "io"
	case .Limit:         return "limit"
	case .Invalid_Json:  return "invalid_json"
	case .Invalid_Plan:  return "invalid_plan"
	case .Denied:        return "denied"
	case .Cancelled:     return "cancelled"
	case .Timeout:       return "timeout"
	case .Step_Limit:    return "step_limit"
	case .Failed:        return "failed"
	case .Internal:      return "internal"
	case .Out_Of_Memory: return "out_of_memory"
	case .Write_Failed:  return "write_failed"
	case .Invalid_Prompt:    return "invalid_prompt"
	case .Prompt_Too_Large:  return "prompt_too_large"
	case .Protocol:          return "protocol"
	case .Ambiguous:         return "ambiguous"
	case .Provider_Error:    return "provider_error"
	case .Cleanup_Failed:    return "cleanup_failed"
	case .Unverified:        return "unverified"
	}
	return ""
}

// 0 success, 2 usage, 130 cancelled, 124 timeout, 1 everything else.
exit_code :: proc "contextless" (c: Code) -> int {
	#partial switch c {
	case .None:      return 0
	case .Usage:     return 2
	case .Cancelled: return 130
	case .Timeout:   return 124
	}
	return 1
}
