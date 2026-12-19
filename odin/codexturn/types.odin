package codexturn

// Shared Codex turn boundary (design.md, R4 Darwin). Pure types and constants
// only: no IO, no process, no clock. The Darwin host lives in host_darwin.odin.
//
// Ownership: Profile/Input/Hooks borrow caller storage until `run` returns
// and every worker is joined. Result owns `text` through the allocator saved
// at run time; call `release` exactly with that allocator (safe twice).

import "core:mem"
import policy "../agentpolicy"
import agent "../../vendor/miko/agent"

MAX_PROMPT_BYTES :: 65_536
MAX_RESULT_BYTES_AI :: 65_536
MAX_RESULT_BYTES_WORKFLOW :: 4_096
MAX_STREAM_BYTES :: 1_048_576
MAX_EVENTS :: 4096
MAX_DEADLINE_MS :: 300_000
DEFAULT_DEADLINE_MS :: 300_000
MAX_PATH_BYTES :: 1023
MAX_MODEL_BYTES :: 128
USAGE_SLOTS :: 256

Code :: enum u8 {
	None,
	Usage,
	Denied,
	Invalid_Prompt,
	Prompt_Too_Large,
	Io,
	Cancelled,
	Timeout,
	Denied_Worker,
	Protocol,
	Ambiguous,
	Limit,
	Unverified,
	Failed,
	Provider_Error,
	Cleanup_Failed,
	Out_Of_Memory,
	Internal,
	Write_Failed,
}

// Fixed stderr token for a code (design item 7). No payload ever added.
code_text :: proc "contextless" (c: Code) -> string {
	switch c {
	case .None: return "ok"
	case .Usage: return "usage"
	case .Denied: return "denied"
	case .Invalid_Prompt: return "invalid_prompt"
	case .Prompt_Too_Large: return "prompt_too_large"
	case .Io: return "io"
	case .Cancelled: return "cancelled"
	case .Timeout: return "timeout"
	case .Denied_Worker: return "denied"
	case .Protocol: return "protocol"
	case .Ambiguous: return "ambiguous"
	case .Limit: return "limit"
	case .Unverified: return "unverified"
	case .Failed: return "failed"
	case .Provider_Error: return "provider_error"
	case .Cleanup_Failed: return "cleanup_failed"
	case .Out_Of_Memory: return "out_of_memory"
	case .Internal: return "internal"
	case .Write_Failed: return "write_failed"
	}
	return "internal"
}

// Exit mapping shared by both commands.
code_exit :: proc "contextless" (c: Code) -> int {
	#partial switch c {
	case .None:
		return 0
	case .Usage:
		return 2
	case .Cancelled:
		return 130
	case .Timeout:
		return 124
	}
	return 1
}

// Borrowed trusted launch authority. Every field is caller supplied; nothing
// is read from workflow data, argv prompts or the environment.
Profile :: struct {
	executable:        string,
	cwd:               string,
	home:              string,
	codex_home:        string,
	model:             string,
	consent:           bool,
	restricted_profile: bool,
}

// One authorized turn. `prompt` is the base text; `prior_serial` (when
// `has_prior`) appends only the redacted handover suffix. `ticket` binds the
// policy attempt identity and the serial.
Input :: struct {
	ticket:       policy.Ticket,
	prompt:       string,
	prior_serial: u64,
	has_prior:    bool,
	mode:         policy.Output_Mode,
	result_cap:   u64, // exact surface cap: 65536 (AI) or 4096 (workflow)
	remaining_ms: u64, // outer remaining at entry; 0 expires before entry
}

// Synchronous metadata sink. Contract mirrors worker.Progress.
Sink_Proc :: #type proc(ctx: rawptr, record: worker_progress) -> bool

// Progress metadata forwarded from worker.execute (ticket, ordinal, kind,
// bytes). Kept as a value copy: the sink must not retain it.
worker_progress :: struct {
	ticket:  policy.Ticket,
	ordinal: u32,
	kind:    agent.Event_Kind,
	bytes:   u64,
}

// Host readers. Nil cancelled/revoked means never. Nil now_ms uses core:time.
Hooks :: struct {
	ctx:       rawptr,
	cancelled: proc(ctx: rawptr) -> bool,
	revoked:   proc(ctx: rawptr) -> bool,
	now_ms:    proc(ctx: rawptr) -> u64,
	sink:      Sink_Proc,
	sink_ctx:  rawptr,
}

// Copied receipt facts (design.md Result). No pointers to owners.
Receipt_Facts :: struct {
	present:         bool,
	admission_ok:    bool,
	vendor_codex:    bool,
	charged:         bool,
	attempts:        u32,
	primary:         agent.Error_Kind,
	close:           agent.Error_Kind,
	cause:           policy.Stop_Cause,
	verdict_ok:      bool,
	cleanup_ok:      bool,
	unknown_outcome: bool,
	unresolved:      bool,
	stop_end_turn:   bool,
	published:       bool,
	usage_committed: bool,
	events:          u32,
	bytes:           u64,
}

Result :: struct {
	code:            Code,
	ticket:          policy.Ticket,
	receipt:         Receipt_Facts,
	// Owned text (mode .Text, success only). Empty otherwise.
	text:            string,
	// Mode .Approved only.
	approved:        bool,
	approved_present: bool,
	// Normalized usage, present only when receipt.usage_committed.
	usage:           agent.Usage,
	usage_present:   bool,
	a:               mem.Allocator,
}

// Frees owned text with the saved allocator and zeros the handle. Safe twice.
release :: proc(r: ^Result) {
	if r == nil {
		return
	}
	if r.text != "" {
		data := transmute([]u8)r.text
		mem.zero_explicit(raw_data(data), len(data))
		delete(data, r.a)
	}
	r^ = {}
}

// Ticket constructors (design.md identity mapping). Widen before adding.
ai_ticket :: proc "contextless" () -> policy.Ticket {
	return policy.Ticket{{1, 1, 1, 1, 1, 1}, 1}
}

workflow_ticket :: proc "contextless" (run_id: u64, serial: u32, step_idx: u32, node_idx: u32) -> policy.Ticket {
	s := u64(serial)
	return policy.Ticket{{run_id, 1, s, s, u64(step_idx) + 1, u64(node_idx) + 1}, s}
}
