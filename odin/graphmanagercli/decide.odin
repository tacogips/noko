// The one dispatch decision of an invocation. The host asks it immediately
// before the owner call, and nothing else may issue that call.
package graphmanagercli

import "core:strings"

// Where the canonical default database lives under HOME, and its file.
DEFAULT_RUN_ROOT :: "/.noko/nokoapp/sessions"
DEFAULT_DATABASE_FILE :: "/runtime-message-log.sqlite"

// The run root of a resolved database. Only the canonical default database
// names a run root. Every override, including a sibling file, is refused.
default_root :: proc(home, database: string) -> (root: string, ok: bool) {
	if len(home) == 0 || !strings.has_prefix(database, home) { return "", false }
	rest := database[len(home):]
	if len(rest) != len(DEFAULT_RUN_ROOT) + len(DEFAULT_DATABASE_FILE) { return "", false }
	if !strings.has_prefix(rest, DEFAULT_RUN_ROOT) || !strings.has_suffix(rest, DEFAULT_DATABASE_FILE) { return "", false }
	return database[:len(database) - len(DEFAULT_DATABASE_FILE)], true
}

// One owner call that the host is about to issue. Zero confirmed values mean
// that no run evidence was borrowed.
Request :: struct {
	valid:           bool, // parsed and uniquely targeted
	asked:           Action, // the parsed command
	issued:          Action, // the owner call
	bound:           bool, // a store root is bound
	run_id:          u64, // the run and fence of a write
	fence:           u64,
	confirmed_run:   u64,
	confirmed_fence: u64,
}

Gate :: struct {
	spent: bool,
}

Verdict :: enum u8 {Dispatch, Spent, Invalid, Unbound, Wrong_Execution, Stale_Fence}

writes :: proc(action: Action) -> bool {
	return action != .Session
}

// Only a Dispatch consumes the gate.
decide :: proc(gate: ^Gate, r: Request) -> Verdict {
	if gate.spent { return .Spent }
	if !r.valid || r.asked != r.issued { return .Invalid }
	if !r.bound { return .Unbound }
	if writes(r.issued) && (r.confirmed_run == 0 || r.run_id != r.confirmed_run) { return .Wrong_Execution }
	if writes(r.issued) && (r.confirmed_fence == 0 || r.fence != r.confirmed_fence) { return .Stale_Fence }
	gate.spent = true
	return .Dispatch
}
