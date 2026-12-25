package flowcore

// The pure plan and scheduler of the local finite workflow runner
// (odin/flowrun/design.md), split out so that the durable state and journal
// packages reach no process, HTTP or agent code. No file, stream, environment
// or process effect lives anywhere in this package; the effects are in
// odin/flowrun, which re-exports these names.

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
FORMAT           :: "noko-local-v1"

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
	// A granted route cannot express a node's access level. Appended.
	Access_Unsupported,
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
	case .Access_Unsupported: return "access_unsupported"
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
