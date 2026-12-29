package google_service_poll

import "core:strings"
import "../spec"
import "../wire"

INTERVAL :: i64(2_000_000_000)
LIMIT :: i64(300_000_000_000)
MAX_POLLS :: 150
MAX_NAME_BYTES :: 2 * spec.MAX_ID_BYTES + len("projects//operations/")

State :: struct {
	name: [MAX_NAME_BYTES]u8,
	length: int,
	op: spec.ID,
	deadline, next: i64,
	polls: int,
	awaiting: bool,
}

Decision :: enum u8 {Unknown, Wait, Send}
Result :: enum u8 {Unknown, Pending, Failed, Complete}

@(private)
service_operation :: proc(project, name: string) -> bool {
	if !spec.identifier(project) || !strings.has_prefix(name, "projects/") {return false}
	project_part := name[len("projects/"):]
	split := strings.index_byte(project_part, '/')
	if split < 0 || project_part[:split] != project {return false}
	operation_part := project_part[split + 1:]
	return strings.has_prefix(operation_part, "operations/") &&
	       spec.identifier(operation_part[len("operations/"):])
}

@(private)
poll_origin :: proc(op: spec.ID) -> (spec.Origin, string) {
	#partial switch op {
	case .Services_Enable: return .Service_Usage, "/v1/"
	case .Overrides_Create, .Overrides_Update, .Overrides_Delete:
		return .Service_Usage, "/v1beta1/"
	case .Keys_Create, .Keys_Restrict, .Keys_Delete, .Keys_Restore:
		return .API_Keys, "/v2/"
	case .Projects_Delete, .Projects_Restore: return .Resource_Manager, "/v3/"
	}
	return .Invalid, ""
}

// Resource Manager and API Keys allow a fixed operations path. Their
// operation ID alone does not prove the bound resource was affected.
start :: proc(op: spec.ID, project, name: string, now, caller_deadline: i64) -> (State, bool) {
	origin, _ := poll_origin(op)
	if origin == .Invalid || !spec.identifier(project) || now < 0 ||
	   now >= caller_deadline || now > max(i64) - LIMIT {return {}, false}
	if origin == .Service_Usage {
		if !service_operation(project, name) {return {}, false}
	} else if !strings.has_prefix(name, "operations/") ||
	          !spec.identifier(name[len("operations/"):]) {return {}, false}
	state := State{op = op, length = len(name), deadline = min(now + LIMIT, caller_deadline), next = now + INTERVAL}
	copy(state.name[:], name)
	return state, true
}

// Marks a poll attempt before the host sends. Each invocation needs a fresh
// admission observation. The returned path borrows storage until reused.
next :: proc(state: ^State, allowed: bool, now: i64, storage: ^wire.Storage) -> (Decision, wire.Request) {
	if state == nil || storage == nil || !allowed || now < 0 || now >= state.deadline ||
	   state.length <= 0 || state.length > len(state.name) || state.awaiting ||
	   state.polls >= MAX_POLLS {return .Unknown, {}}
	if now < state.next {return .Wait, {}}
	origin, version := poll_origin(state.op)
	if origin == .Invalid {return .Unknown, {}}
	path := wire.Buffer{data = storage.path[:]}
	wire.write(&path, version, string(state.name[:state.length]))
	if path.failed {return .Unknown, {}}
	state.polls += 1
	state.awaiting = true
	return .Send, {host = spec.host(origin), method = .Get, path = string(path.data[:path.used])}
}

// Only a reply carrying the pinned name can advance the poll, even if it is
// terminal. A terminal state cannot issue a second poll.
observe :: proc(state: ^State, allowed: bool, now: i64, name: string, done, failed: bool, target_verified := false) -> Result {
	if state == nil || !state.awaiting {return .Unknown}
	state.awaiting = false
	if !allowed || now < state.next || now >= state.deadline || state.length <= 0 ||
	   state.length > len(state.name) || name != string(state.name[:state.length]) || (!done && failed) {
		state.length = 0
		return .Unknown
	}
	if done {
		state.length = 0
		if failed {return .Failed}
		origin, _ := poll_origin(state.op)
		return .Complete if origin == .Service_Usage || target_verified else .Unknown
	}
	// start bounds the deadline, but the caller can choose one close to the
	// integer limit. A next tick at or beyond it is never sent.
	state.next = state.deadline if now > max(i64) - INTERVAL else now + INTERVAL
	return .Pending
}
