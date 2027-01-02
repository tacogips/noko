package sessionsnapshot

// Pure decisions of the authorized workflowSession read (see
// docs/migration/noko-graphql-session-snapshot.md). No IO, no allocation and no
// import. The host calls these procedures in authorization, resolution and
// settlement, and the replay package calls them without Darwin, GraphQL or
// store code.

MAX_READS :: 1

FIELD :: "workflowSession"
ARGUMENT :: "sessionId"
GRANT :: "snapshot"

NOT_FOUND_CODE :: "SESSION_NOT_FOUND"
STORE_ERROR_CODE :: "SESSION_STORE_ERROR"

// The one typed selector behind all six command spellings.
Selector :: enum u8 {
	None,
	Snapshot,
}

// Exact prefix and action match. Everything else belongs to another matcher.
selector_of :: proc "contextless" (prefix, action: string) -> Selector {
	if prefix != "graphql" && prefix != "gql" { return .None }
	switch action {
	case "session", "inspect-session", "workflow-session": return .Snapshot
	}
	return .None
}

// Terminal cause of a confirmed root. None is a nonterminal head.
Cause :: enum u8 {
	None,
	Succeeded,
	Failed,
	Step_Limit,
	Timeout,
	Cancelled,
	Stalled,
	Ambiguous,
	Exhausted,
	Internal,
	Out_Of_Memory,
}

// Wire status of a cause. An empty name with known true is JSON null. An
// unknown cause is never published.
status_name :: proc "contextless" (c: Cause) -> (name: string, known: bool) {
	switch c {
	case .None: return "", true
	case .Succeeded: return "completed", true
	case .Cancelled: return "cancelled", true
	case .Failed, .Step_Limit, .Timeout, .Stalled, .Ambiguous, .Exhausted, .Internal, .Out_Of_Memory:
		return "failed", true
	}
	return "", false
}

// The typed answer of the one confirmed read.
Outcome :: enum u8 {
	Failed,
	Missing,
	Confirmed,
}

failure_code :: proc "contextless" (o: Outcome) -> string {
	switch o {
	case .Missing: return NOT_FOUND_CODE
	case .Failed: return STORE_ERROR_CODE
	case .Confirmed:
	}
	return ""
}

Query_Ctx :: struct {
	principal_ok:   bool, // exact live principal address of this launch
	session_ok:     bool, // identified live session bound at admission
	reservation_ok: bool, // the single spent reservation is still held
	owner_ok:       bool, // frozen local owner is the current operator
	root_ok:        bool, // frozen store root is unchanged
	grant_ok:       bool, // the explicit snapshot grant is held
	is_query:       bool,
	field:          string, // underlying root field name
	arg_count:      int,
	arg_name:       string,
	arg_is_string:  bool,
	arg:            string,
}

// Authorization and resolution decision. The one argument must be byte equal
// to the run ID frozen at admission.
admit :: proc "contextless" (frozen_id: string, q: Query_Ctx) -> bool {
	if len(frozen_id) == 0 || !q.principal_ok || !q.session_ok || !q.reservation_ok { return false }
	if !q.owner_ok || !q.root_ok || !q.grant_ok || !q.is_query || q.field != FIELD { return false }
	return q.arg_count == 1 && q.arg_name == ARGUMENT && q.arg_is_string && q.arg == frozen_id
}

// A read may start only after admission and before any earlier read.
may_dispatch :: proc "contextless" (admitted: bool, reads: int) -> bool {
	return admitted && reads >= 0 && reads < MAX_READS
}

// Release needs one live settled read, a confirmed matching identity and a
// complete projection.
publishes :: proc "contextless" (settled: bool, outcome: Outcome, id_matches, projected: bool, reads: int) -> bool {
	return settled && outcome == .Confirmed && id_matches && projected && reads == 1
}

// Render the compact engine object as one `key: value` line per key. Only the
// exact four keys in order are accepted. Values are null or strings without a
// comma, which holds for decimal IDs and the status spellings.
render_text :: proc "contextless" (object: string, out: []u8) -> (n: int, ok: bool) {
	keys := [4]string{"parentSessionId", "rootSessionId", "sessionId", "status"}
	if len(object) < 2 || object[0] != '{' || object[len(object) - 1] != '}' { return 0, false }
	rest := object[1:len(object) - 1]
	for key, i in keys {
		head := len(key) + 3
		if len(rest) <= head || rest[0] != '"' || rest[1:1 + len(key)] != key || rest[1 + len(key):head] != "\":" { return 0, false }
		rest = rest[head:]
		end := 0
		for end < len(rest) && rest[end] != ',' { end += 1 }
		if end == 0 || (i < 3) != (end < len(rest)) { return 0, false }
		if len(out) - n < len(key) + end + 3 { return 0, false }
		n += copy(out[n:], key)
		n += copy(out[n:], ": ")
		n += copy(out[n:], rest[:end])
		n += copy(out[n:], "\n")
		rest = rest[min(end + 1, len(rest)):]
	}
	return n, len(rest) == 0
}
