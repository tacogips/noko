package flowgraph

// Local workflow topology inspection (design.md). Pure code: no file, stream,
// environment or process effect lives in this file or in analyzer.odin,
// scan.odin, project.odin and render.odin. The only effects are in run.odin
// (through Host) and host_darwin.odin.

MAX_STEPS        :: 128
MAX_NODES        :: 128
MAX_TRANSITIONS  :: 1024
MAX_ID_BYTES     :: 128
MAX_INPUT_BYTES  :: 1 << 20
MAX_DEPTH        :: 64
MAX_PATH_BYTES   :: 4096
MAX_OUTPUT_BYTES :: 36864 // worst case line is 33,604 bytes

// The 16 failure codes of design.md. `None` is success.
Code :: enum u8 {
	None,
	Usage,
	Out_Of_Memory,
	Io,
	Limit,
	Invalid_Json,
	Duplicate_Key,
	Unsupported,
	Schema,
	Invalid_Id,
	Duplicate_Node,
	Duplicate_Step,
	Missing_Node,
	Missing_Source,
	Missing_Target,
	Invalid_Entry,
	Write_Failed,
	Invalid_Plan,
	Denied,
	Internal,
}

// The literal lowercase text of a code. Fixed strings only: no path, ID,
// payload, parser or OS text is ever interpolated into a diagnostic.
code_text :: proc "contextless" (c: Code) -> string {
	switch c {
	case .None:           return ""
	case .Usage:          return "usage"
	case .Out_Of_Memory:  return "out_of_memory"
	case .Io:             return "io"
	case .Limit:          return "limit"
	case .Invalid_Json:   return "invalid_json"
	case .Duplicate_Key:  return "duplicate_key"
	case .Unsupported:    return "unsupported"
	case .Schema:         return "schema"
	case .Invalid_Id:     return "invalid_id"
	case .Duplicate_Node: return "duplicate_node"
	case .Duplicate_Step: return "duplicate_step"
	case .Missing_Node:   return "missing_node"
	case .Missing_Source: return "missing_source"
	case .Missing_Target: return "missing_target"
	case .Invalid_Entry:  return "invalid_entry"
	case .Write_Failed:   return "write_failed"
	case .Invalid_Plan:   return "invalid_plan"
	case .Denied:          return "denied"
	case .Internal:        return "internal"
	}
	return ""
}

// 0 for success, 2 for usage, 1 for every other failure.
exit_code :: proc "contextless" (c: Code) -> int {
	#partial switch c {
	case .None:  return 0
	case .Usage: return 2
	}
	return 1
}

HELP_TEXT :: "usage: noko workflow inspect FILE\nInspect local JSON topology only. Does not validate executability.\n"

VALIDATE_HELP_TEXT :: "usage: noko workflow validate [--check-agent] --file FILE\nValidate one versioned local workflow file at FILE. On success prints one compact line with revision, instance and maxIssues. Admission is the same decision used by inspect, run and serve.\n"

// Valid ID grammar: ASCII [A-Za-z0-9][A-Za-z0-9._-]{0,127}, no "..".
// Every valid ID is JSON-safe without escaping.
valid_id :: proc "contextless" (b: []u8) -> bool {
	if len(b) == 0 || len(b) > MAX_ID_BYTES {
		return false
	}
	for c, i in b {
		alnum := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
		if i == 0 {
			if !alnum { return false }
			continue
		}
		if !alnum && c != '.' && c != '_' && c != '-' {
			return false
		}
		if c == '.' && b[i - 1] == '.' {
			return false
		}
	}
	return true
}
