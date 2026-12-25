// The pure core of `noko send` and `noko drone` (docs/migration/
// noko-delegate-agents.md): states, decisions, the answer limit, the shared
// folder rule, the command grammar and the output text. No IO, no adapter.
package delegate

import "../agentaccess"

MAX_ANSWER_BYTES :: 1_048_576
DEFAULT_DEADLINE_MS :: 1_800_000
MAX_DEADLINE_MS :: 86_399_000
MAX_ACTIVE :: 4

State :: enum u8 {
	Queued,
	Starting,
	Running,
	Completed,
	Truncated,
	Failed_Error,
	Cancelled,
	Unknown,
}

Event :: enum u8 {
	Claim,
	Withdraw,
	First_Event,
	Settle,
	Owner_Lost,
}

Agent :: enum u8 {
	Claude_Code,
	Codex,
	Antigravity,
	Cursor,
	Pi_Rpc,
	Cursor_Acp,
	Kiro_Acp,
	OpenCode_Acp,
	Muse_Acp,
}

Format :: enum u8 {
	Text,
	Json,
	Jsonl,
}

// The facts of a finished turn, copied from adapter.Step_Outcome.
Turn_Facts :: struct {
	succeeded, full_evidence, cancelled, unknown_outcome, cleanup_failed: bool,
	answer_bytes: int,
}

// One stored drone as the user sees it. The task text, executable and home are
// not part of it, so no output can print them.
Record :: struct {
	id, topic, working_dir, model, reason, detail, usage: string,
	created_at, updated_at:                               string,
	agent:                                                Agent,
	access:                                               agentaccess.Access,
	state:                                                State,
	cancel_requested:                                     bool,
	events, elapsed_ms, answer_bytes, answer_total:       i64,
	started_ms, deadline_ms:                              i64,
}

terminal :: proc "contextless" (s: State) -> bool {
	switch s {
	case .Queued, .Starting, .Running: return false
	case .Completed, .Truncated, .Failed_Error, .Cancelled, .Unknown: return true
	}
	return true
}

// The one transition table. `result` is read only for Settle.
step :: proc "contextless" (s: State, e: Event, result: State) -> (next: State, ok: bool) {
	switch e {
	case .Claim:
		if s == .Queued {return .Starting, true}
	case .Withdraw:
		if s == .Queued {return .Cancelled, true}
	case .First_Event:
		if s == .Starting {return .Running, true}
	case .Settle:
		if s != .Starting && s != .Running {return s, false}
		switch result {
		case .Completed, .Truncated, .Failed_Error, .Cancelled, .Unknown: return result, true
		case .Queued, .Starting, .Running: return s, false
		}
	case .Owner_Lost:
		if s == .Starting || s == .Running {return .Unknown, true}
	}
	return s, false
}

// First match decides.
result_of :: proc "contextless" (f: Turn_Facts) -> State {
	if f.cleanup_failed {return .Unknown}
	if f.succeeded && f.full_evidence {
		return f.answer_bytes <= MAX_ANSWER_BYTES ? .Completed : .Truncated
	}
	if f.cancelled {return .Cancelled}
	if f.unknown_outcome || f.succeeded {return .Unknown}
	return .Failed_Error
}

// The stored reason of a result. `adapter_reason` is the adapter's snake case
// name, or the reason of a launch that was refused before the adapter.
reason_of :: proc "contextless" (f: Turn_Facts, adapter_reason: string) -> string {
	switch result_of(f) {
	case .Completed: return ""
	case .Truncated: return "answer_truncated"
	case .Cancelled: return "cancelled"
	case .Unknown: return f.cleanup_failed ? "cleanup_failed" : "outcome_unknown"
	case .Failed_Error, .Queued, .Starting, .Running: return adapter_reason
	}
	return adapter_reason
}

// The longest prefix of at most `limit` bytes that splits no UTF-8 character.
cut_answer :: proc "contextless" (text: string, limit: int) -> (kept: string, truncated: bool) {
	if len(text) <= limit {return text, false}
	n := max(limit, 0)
	for back := 0; back < 3 && n > 0 && text[n] & 0xc0 == 0x80; back += 1 {
		n -= 1
	}
	return text[:n], true
}

// Equal, or one inside the other.
overlaps :: proc "contextless" (a, b: string) -> bool {
	inside :: proc "contextless" (outer, inner: string) -> bool {
		if outer == "/" {return len(inner) > 0 && inner[0] == '/'}
		return len(inner) > len(outer) && inner[:len(outer)] == outer && inner[len(outer)] == '/'
	}
	if a == "" || b == "" {return false}
	return a == b || inside(a, b) || inside(b, a)
}

state_name :: proc "contextless" (s: State) -> string {
	switch s {
	case .Queued:       return "Queued"
	case .Starting:     return "Starting"
	case .Running:      return "Running"
	case .Completed:    return "Completed"
	case .Truncated:    return "Truncated"
	case .Failed_Error: return "FailedError"
	case .Cancelled:    return "Cancelled"
	case .Unknown:      return "Unknown"
	}
	return ""
}

agent_name :: proc "contextless" (a: Agent) -> string {
	switch a {
	case .Claude_Code:  return "claude-code"
	case .Codex:        return "codex"
	case .Antigravity:  return "antigravity"
	case .Cursor:       return "cursor"
	case .Pi_Rpc:       return "pi-rpc"
	case .Cursor_Acp:   return "cursor-acp"
	case .Kiro_Acp:     return "kiro-acp"
	case .OpenCode_Acp: return "opencode-acp"
	case .Muse_Acp:     return "muse-acp"
	}
	return ""
}

agent_parse :: proc "contextless" (text: string) -> (Agent, bool) {
	for a in Agent {
		if agent_name(a) == text {return a, true}
	}
	return .Claude_Code, false
}

// The exit code of a settled drone: success only for a whole answer.
exit_of :: proc "contextless" (s: State) -> int {
	return s == .Completed ? 0 : 1
}
