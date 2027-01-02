// Package agenthook holds the pure decisions for local agent hook receipts.
//
// Contract: docs/migration/noko-agent-hook-events.md. The package performs no
// input or output. Hook bytes are untrusted. A receipt holds only closed enums
// and presence bits, so no caller text can reach a result or a journal line.
package agenthook

import "core:unicode"

MAX_INPUT_BYTES :: 1 << 20
MAX_DEPTH :: 127
MAX_LINE_BYTES :: 4096
MAX_JOURNAL_BYTES :: 16 * 1024 * 1024
REDACTED :: "[REDACTED]"

Vendor :: enum u8 {
	Claude,
	Codex,
	Cursor,
	Gemini,
}

Event :: enum u8 {
	Unknown,
	SessionStart,
	PreToolUse,
	PostToolUse,
	BeforeTool,
	AfterTool,
	UserPromptSubmit,
	BeforeAgent,
	AfterAgent,
	BeforeModel,
	BeforeToolSelection,
	AfterModel,
	Notification,
	Stop,
	PostToolUseFailure,
	PermissionRequest,
	PermissionDenied,
	SubagentStart,
	SubagentStop,
	InstructionsLoaded,
	TaskCreated,
	TaskCompleted,
	ConfigChange,
	CwdChanged,
	FileChanged,
	StopFailure,
	Elicitation,
	ElicitationResult,
	WorktreeCreate,
	WorktreeRemove,
	PreCompress,
	PreCompact,
	PostCompact,
	SessionEnd,
	TeammateIdle,
}

Recording :: enum u8 {
	Auto,
	Off,
	Required,
}

Capture_Mode :: enum u8 {
	Redacted,
	Metadata_Only,
	Full,
}

Controls :: struct {
	recording: Recording,
	capture:   Capture_Mode,
	strict:    bool,
}

// Named control and context values. Empty means absent. All strings are
// borrowed for one call and are never retained.
Env :: struct {
	recording:         string,
	capture:           string,
	strict:            string,
	workflow:          string,
	execution:         string,
	node:              string,
	node_execution:    string,
	manager_step:      string,
	manager_node_exec: string,
	manager_session:   string,
	backend:           string,
}

Error :: enum u8 {
	None,
	Input,
	TooLarge,
	InvalidJson,
	InvalidPayload,
	InvalidControls,
	MissingContext,
	Sink,
}

Source :: enum u8 {
	Stdin,
	File,
	Dry_Run,
}

Receipt :: struct {
	vendor:          Vendor,
	event:           Event,
	manager_session: bool,
	backend:         bool,
	metadata_only:   bool,
}

// The zero value is Fail, so a forgotten decision never appends.
Kind :: enum u8 {
	Fail,
	Skip,
	Preview,
	Append,
}

Decision :: struct {
	kind:     Kind,
	error:    Error,
	required: bool,
	receipt:  Receipt,
}

// The zero value is Refused, so a forgotten result never acknowledges.
Sink_Result :: enum u8 {
	Refused,
	Confirmed,
	Uncertain,
}

Status :: enum u8 {
	Failed,
	Skipped,
	Ok,
}

Outcome :: struct {
	status:  Status,
	error:   Error,
	preview: bool,
	receipt: Receipt,
}

parse_vendor :: proc(name: string) -> (Vendor, bool) {
	switch name {
	case "claude", "claude-code":
		return .Claude, true
	case "codex":
		return .Codex, true
	case "cursor":
		return .Cursor, true
	case "gemini":
		return .Gemini, true
	}
	return .Claude, false
}

vendor_name :: proc(vendor: Vendor) -> string {
	switch vendor {
	case .Claude:
		return "claude"
	case .Codex:
		return "codex"
	case .Cursor:
		return "cursor"
	case .Gemini:
		return "gemini"
	}
	return "claude"
}

// The public spelling of an event. An unknown event is the redaction marker.
event_name :: proc(event: Event) -> string {
	switch event {
	case .Unknown:             return REDACTED
	case .SessionStart:        return "SessionStart"
	case .PreToolUse:          return "PreToolUse"
	case .PostToolUse:         return "PostToolUse"
	case .BeforeTool:          return "BeforeTool"
	case .AfterTool:           return "AfterTool"
	case .UserPromptSubmit:    return "UserPromptSubmit"
	case .BeforeAgent:         return "BeforeAgent"
	case .AfterAgent:          return "AfterAgent"
	case .BeforeModel:         return "BeforeModel"
	case .BeforeToolSelection: return "BeforeToolSelection"
	case .AfterModel:          return "AfterModel"
	case .Notification:        return "Notification"
	case .Stop:                return "Stop"
	case .PostToolUseFailure:  return "PostToolUseFailure"
	case .PermissionRequest:   return "PermissionRequest"
	case .PermissionDenied:    return "PermissionDenied"
	case .SubagentStart:       return "SubagentStart"
	case .SubagentStop:        return "SubagentStop"
	case .InstructionsLoaded:  return "InstructionsLoaded"
	case .TaskCreated:         return "TaskCreated"
	case .TaskCompleted:       return "TaskCompleted"
	case .ConfigChange:        return "ConfigChange"
	case .CwdChanged:          return "CwdChanged"
	case .FileChanged:         return "FileChanged"
	case .StopFailure:         return "StopFailure"
	case .Elicitation:         return "Elicitation"
	case .ElicitationResult:   return "ElicitationResult"
	case .WorktreeCreate:      return "WorktreeCreate"
	case .WorktreeRemove:      return "WorktreeRemove"
	case .PreCompress:         return "PreCompress"
	case .PreCompact:          return "PreCompact"
	case .PostCompact:         return "PostCompact"
	case .SessionEnd:          return "SessionEnd"
	case .TeammateIdle:        return "TeammateIdle"
	}
	return REDACTED
}

// Decoded text kept in fixed storage. `over` means it cannot match anything.
@(private)
Text :: struct {
	buf:  [32]u8,
	n:    int,
	over: bool,
	any:  bool,
}

@(private)
text_push :: proc(text: ^Text, b: u8) {
	if text.n >= len(text.buf) {
		text.over = true
		return
	}
	text.buf[text.n] = b
	text.n += 1
}

@(private)
ascii_lower :: proc(b: u8) -> u8 {
	return b + ('a' - 'A') if b >= 'A' && b <= 'Z' else b
}

// Keeps alphanumerics in lower case. Every canonical name is ASCII, so a
// kept non-ASCII letter or digit can never match. KELVIN SIGN lowers to 'k'.
@(private)
event_push :: proc(text: ^Text, r: rune) {
	if r < 128 {
		b := ascii_lower(u8(r))
		if (b >= 'a' && b <= 'z') || (b >= '0' && b <= '9') {
			text_push(text, b)
		}
		return
	}
	if r == 0x212A {
		text_push(text, 'k')
		return
	}
	if unicode.is_letter(r) || unicode.is_number(r) {
		text.over = true
	}
}

@(private)
event_match :: proc(text: ^Text) -> Event {
	if text.over {
		return .Unknown
	}
	for event in Event {
		if event == .Unknown {
			continue
		}
		name := event_name(event)
		if len(name) != text.n {
			continue
		}
		same := true
		for k in 0 ..< len(name) {
			if ascii_lower(name[k]) != text.buf[k] {
				same = false
				break
			}
		}
		if same {
			return event
		}
	}
	return .Unknown
}

normalize_event :: proc(name: string) -> Event {
	text: Text
	for r in name {
		event_push(&text, r)
	}
	return event_match(&text)
}

parse_controls :: proc(recording, capture, strict: string) -> (controls: Controls, ok: bool) {
	switch recording {
	case "", "auto":
		controls.recording = .Auto
	case "off":
		controls.recording = .Off
	case "required":
		controls.recording = .Required
	case:
		return {}, false
	}
	switch capture {
	case "", "redacted":
		controls.capture = .Redacted
	case "metadata-only":
		controls.capture = .Metadata_Only
	case "full":
		controls.capture = .Full
	case:
		return {}, false
	}
	controls.strict = fold_equal(strict, "1") || fold_equal(strict, "true") || fold_equal(strict, "yes")
	return controls, true
}

@(private)
fold_equal :: proc(value, lower: string) -> bool {
	if len(value) != len(lower) {
		return false
	}
	for k in 0 ..< len(value) {
		if ascii_lower(value[k]) != lower[k] {
			return false
		}
	}
	return true
}

// Required workflow context is present. Node values fall back independently.
@(private)
context_complete :: proc(env: Env) -> bool {
	node := env.node != "" || env.manager_step != ""
	node_execution := env.node_execution != "" || env.manager_node_exec != ""
	return env.workflow != "" && env.execution != "" && node && node_execution
}

// The ordered decision before any sink. `read_ok` and `data` are ignored for a
// dry run. `data` longer than MAX_INPUT_BYTES is TooLarge.
decide :: proc(vendor: Vendor, source: Source, read_ok: bool, data: []u8, env: Env) -> Decision {
	out := Decision{receipt = Receipt{vendor = vendor}}
	payload: Payload
	if source == .Dry_Run {
		payload = Payload{object = true, session = true, cwd = true, named = true, event = .SessionStart}
	} else {
		if !read_ok {
			out.error = .Input
			return out
		}
		if len(data) > MAX_INPUT_BYTES {
			out.error = .TooLarge
			return out
		}
		valid: bool
		payload, valid = scan_payload(data)
		if !valid {
			out.error = .InvalidJson
			return out
		}
	}
	controls, controls_ok := parse_controls(env.recording, env.capture, env.strict)
	if !controls_ok {
		out.error = .InvalidControls
		return out
	}
	if controls.recording == .Off {
		out.kind = .Skip
		return out
	}
	out.required = controls.strict || controls.recording == .Required
	failure := Error.None
	if !payload.object || !payload.session || !payload.named || !payload.cwd ||
	   payload.bad_transcript || payload.bad_model {
		failure = .InvalidPayload
	} else if !context_complete(env) {
		failure = .MissingContext
	}
	if failure != .None {
		out.error = failure
		out.kind = .Fail if out.required else .Skip
		return out
	}
	out.receipt.event = payload.event
	out.receipt.manager_session = env.manager_session != ""
	out.receipt.backend = env.backend != ""
	out.receipt.metadata_only = controls.capture == .Metadata_Only
	out.kind = .Preview if source == .Dry_Run else .Append
	return out
}

// The outcome after the sink answered. The sink result matters only for Append.
settle :: proc(d: Decision, sink: Sink_Result) -> Outcome {
	switch d.kind {
	case .Fail:
		return Outcome{status = .Failed, error = d.error}
	case .Skip:
		return Outcome{status = .Skipped}
	case .Preview:
		return Outcome{status = .Ok, preview = true, receipt = d.receipt}
	case .Append:
		switch sink {
		case .Confirmed:
			return Outcome{status = .Ok, receipt = d.receipt}
		case .Refused:
			if d.required {
				return Outcome{status = .Failed, error = .Sink}
			}
			return Outcome{status = .Skipped}
		case .Uncertain:
			return Outcome{status = .Failed, error = .Sink}
		}
	}
	return Outcome{status = .Failed, error = .Sink}
}

// Journal admission. Proved in proofs/AgentHook.lean. The subtraction cannot
// wrap because it runs only after `line <= MAX_LINE_BYTES`.
admits :: proc(line, old: u64) -> bool {
	return line > 0 && line <= MAX_LINE_BYTES && old <= u64(MAX_JOURNAL_BYTES) - line
}

// What a write attempt proves. `restored` means the earlier end was made
// durable again. It matters only when the write or the sync failed.
commit_result :: proc(written, synced, restored: bool) -> Sink_Result {
	if written && synced {
		return .Confirmed
	}
	return .Refused if restored else .Uncertain
}
