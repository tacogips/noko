// Convert Rust workflow folders into noko-plan-1 documents. Pure: the host reads
// files through `Files` and publishes the bytes. See
// docs/migration/noko-workflow-convert.md.
package workflowconvert

import "core:mem"

MAX_SOURCES      :: 256      // PATH and --base together
MAX_FILE_BYTES   :: 1048576
MAX_READ_FILES   :: 4096     // per call
MAX_READ_BYTES   :: 67108864 // per call
MAX_STEPS        :: 127      // reachable. One more is the input step
MAX_NODES        :: 512
MAX_TRANSITIONS  :: 1024
MAX_DEPTH        :: 16       // parents
MAX_REPLACEMENTS :: 256
MAX_REPLACED     :: 16777216 // bytes of replaced strings in one workflow
MAX_TEXT         :: 4096     // one authored text of the current format
MAX_SCANNED      :: 1073741824 // bytes searched for replacements per call

Command :: struct {
	paths, bases: []string, // borrow args
	dir:          string,   // "" = report only
	json, help:   bool,
}

Source :: struct {
	name:        string, // absolute path shown in reports. Borrowed
	bundle:      bool,   // false for a single file, which has no other files
	unsupported: bool,   // YAML or TOML
	only_base:   bool,
}

// Too_Large is a file over the limit of the call. Nothing of it is kept.
Read_Status :: enum u8 {Ok, Unreadable, Out_Of_Memory, Too_Large}

Files :: struct {
	data: rawptr,
	// path is "" for the definition itself, else a checked relative path.
	// The bytes belong to a. limit is the most bytes that may be copied into a:
	// the host answers Too_Large for a longer file without allocating from a.
	read: proc(data: rawptr, source: int, path: string, limit: int, a: mem.Allocator) -> ([]u8, Read_Status),
}

// None is the zero value and names no finding. It is also a payload without a
// load error.
Code :: enum u8 {
	None,
	// refusals
	Environment,
	Memory,
	Loop,
	Handover,
	Trigger_Defaults,
	Admission,
	Autonomous_Task,
	Retry,
	Input_Filter,
	Prompt_Variant,
	Shared_Node,
	Step_Kind,
	Output_Contract,
	Tool_Policy,
	Sandbox,
	Session_Reuse,
	Placement,
	Advisory_Failure,
	File_Unreadable,
	Invalid_Json,
	Prompt_Not_Text,
	Yaml_Or_Toml,
	Invalid_Field,
	Unknown_Field,
	Missing_Reference,
	Duplicate_Id,
	Inheritance,
	Prompt_Missing,
	Prompt_Placeholder,
	Prompt_Too_Long,
	Branch,
	Fan_Out,
	Other_Workflow,
	Dynamic_Workflow,
	Too_Large,
	Too_Many_Steps,
	Output_Exists,
	Write_Failed,
	Plan_Refused,
	// notes
	Description_Not_Kept,
	Limit_Not_Kept,
	Model_Not_Kept,
	Supervision_Not_Kept,
	Prompt_Not_Used,
	Output_Check_Not_Kept,
	Input_Check_Not_Kept,
	System_Prompt_Joined,
	Variable_Fixed,
	Step_Not_Reached,
	Node_Not_Used,
	Result_Limit,
	Full_Access,
}

code_name :: proc "contextless" (code: Code) -> string {
	switch code {
	case .None: return "none"
	case .Environment: return "environment"
	case .Memory: return "memory"
	case .Loop: return "loop"
	case .Handover: return "handover"
	case .Trigger_Defaults: return "trigger-defaults"
	case .Admission: return "admission"
	case .Autonomous_Task: return "autonomous-task"
	case .Retry: return "retry"
	case .Input_Filter: return "input-filter"
	case .Prompt_Variant: return "prompt-variant"
	case .Shared_Node: return "shared-node"
	case .Step_Kind: return "step-kind"
	case .Output_Contract: return "output-contract"
	case .Tool_Policy: return "tool-policy"
	case .Sandbox: return "sandbox"
	case .Session_Reuse: return "session-reuse"
	case .Placement: return "placement"
	case .Advisory_Failure: return "advisory-failure"
	case .File_Unreadable: return "file-unreadable"
	case .Invalid_Json: return "invalid-json"
	case .Prompt_Not_Text: return "prompt-not-text"
	case .Yaml_Or_Toml: return "yaml-or-toml"
	case .Invalid_Field: return "invalid-field"
	case .Unknown_Field: return "unknown-field"
	case .Missing_Reference: return "missing-reference"
	case .Duplicate_Id: return "duplicate-id"
	case .Inheritance: return "inheritance"
	case .Prompt_Missing: return "prompt-missing"
	case .Prompt_Placeholder: return "prompt-placeholder"
	case .Prompt_Too_Long: return "prompt-too-long"
	case .Branch: return "branch"
	case .Fan_Out: return "fan-out"
	case .Other_Workflow: return "other-workflow"
	case .Dynamic_Workflow: return "dynamic-workflow"
	case .Too_Large: return "too-large"
	case .Too_Many_Steps: return "too-many-steps"
	case .Output_Exists: return "output-exists"
	case .Write_Failed: return "write-failed"
	case .Plan_Refused: return "plan-refused"
	case .Description_Not_Kept: return "description-not-kept"
	case .Limit_Not_Kept: return "limit-not-kept"
	case .Model_Not_Kept: return "model-not-kept"
	case .Supervision_Not_Kept: return "supervision-not-kept"
	case .Prompt_Not_Used: return "prompt-not-used"
	case .Output_Check_Not_Kept: return "output-check-not-kept"
	case .Input_Check_Not_Kept: return "input-check-not-kept"
	case .System_Prompt_Joined: return "system-prompt-joined"
	case .Variable_Fixed: return "variable-fixed"
	case .Step_Not_Reached: return "step-not-reached"
	case .Node_Not_Used: return "node-not-used"
	case .Result_Limit: return "result-limit"
	case .Full_Access: return "full-access"
	}
	return "none"
}

Finding :: struct {
	code:                 Code,
	where_, field, detail: string,
}

Result :: struct {
	source:   int,    // index into sources
	id:       string, // "" when unknown
	notes:    [dynamic]Finding,
	refusals: [dynamic]Finding, // empty means converted
	bytes:    []u8,             // the noko-plan-1 document. nil when refused
	file:     string,           // set by the host after a successful write
}

// Forwards every call and records a failed allocation, so an unchecked append
// cannot hide one.
@(private)
Watched :: struct {
	backing: mem.Allocator,
	failed:  bool,
}

@(private)
watched_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> ([]u8, mem.Allocator_Error) {
	w := (^Watched)(data)
	bytes, err := w.backing.procedure(w.backing.data, mode, size, alignment, old_memory, old_size, location)
	// Mode_Not_Implemented makes the runtime try another mode. It is no failure.
	if err != nil && err != .Mode_Not_Implemented {
		#partial switch mode {
		case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
			w.failed = true
		}
	}
	return bytes, err
}

// The findings of one result, each reported once.
@(private)
Report :: struct {
	notes, refusals: [dynamic]Finding,
	seen:            map[Finding]bool,
}

@(private)
report_make :: proc(a: mem.Allocator) -> Report {
	return {
		notes    = make([dynamic]Finding, a),
		refusals = make([dynamic]Finding, a),
		seen     = make(map[Finding]bool, 16, a),
	}
}

@(private)
is_note :: proc "contextless" (code: Code) -> bool {
	return code >= .Description_Not_Kept
}

@(private)
report_add :: proc(r: ^Report, code: Code, where_, field: string, detail := "") {
	finding := Finding{code, where_, field, detail}
	if finding in r.seen {
		return
	}
	r.seen[finding] = true
	if is_note(code) {
		append(&r.notes, finding)
	} else {
		append(&r.refusals, finding)
	}
}

// Used by the host for output-exists and write-failed. Clears bytes. The
// result-limit note belongs to converted workflows only, so it is removed.
// false when memory ran out: the result must then not be reported.
refuse_result :: proc(r: ^Result, code: Code, detail: string) -> bool {
	if _, err := append(&r.refusals, Finding{code, "document", "", detail}); err != nil {
		return false
	}
	r.bytes = nil
	r.file = ""
	for i := len(r.notes) - 1; i >= 0; i -= 1 {
		if r.notes[i].code == .Result_Limit {
			ordered_remove(&r.notes, i)
		}
	}
	return true
}
