// Pure rules of local mesh administration. The host reads rows and checks
// ownership, then passes only plain facts to these decisions. No storage, CLI,
// clock, process or network code belongs here.
package meshrules

import "core:unicode/utf8"

SOCKET_MAX :: 1024

// The Tailscale socket is stored as text and never opened here.
socket_valid :: proc(path: string) -> bool {
	if len(path) == 0 || len(path) > SOCKET_MAX || path[0] != '/' || !utf8.valid_string(path) {
		return false
	}
	for i in 0 ..< len(path) {
		if path[i] < 0x20 || path[i] == 0x7f {
			return false
		}
	}
	return true
}

Role :: enum u8 {
	Main,
	Sub,
}

ROLE_MAIN :: "main"
ROLE_SUB :: "sub"

role_parse :: proc(text: string) -> (Role, bool) {
	switch text {
	case ROLE_MAIN:
		return .Main, true
	case ROLE_SUB:
		return .Sub, true
	}
	return .Main, false
}

role_name :: proc(role: Role) -> string {
	return role == .Main ? ROLE_MAIN : ROLE_SUB
}

// Heartbeat boundaries in milliseconds.
ONLINE_BELOW_MS :: i64(25_000)
OFFLINE_FROM_MS :: i64(35_000)
STALE_ABOVE_MS :: i64(45_000)

Health :: enum u8 {
	Unknown,
	Online,
	Suspected,
	Offline,
}

health_name :: proc(health: Health) -> string {
	switch health {
	case .Unknown:
		return "unknown"
	case .Online:
		return "online"
	case .Suspected:
		return "suspected"
	case .Offline:
		return "offline"
	}
	return "unknown"
}

// min(max(i64), max(0, now - received)) in mathematical integers.
age_ms :: proc(now_ms, received_ms: i64) -> i64 {
	if now_ms <= received_ms {
		return 0
	}
	// Unsigned wrapping subtraction gives the exact positive difference.
	diff := u64(now_ms) - u64(received_ms)
	if diff > u64(max(i64)) {
		return max(i64)
	}
	return i64(diff)
}

health_of_age :: proc(age: i64) -> Health {
	if age < ONLINE_BELOW_MS {
		return .Online
	}
	if age < OFFLINE_FROM_MS {
		return .Suspected
	}
	return .Offline
}

// Staleness is separate from health and never hides a row.
is_stale :: proc(now_ms, received_ms: i64) -> bool {
	return age_ms(now_ms, received_ms) > STALE_ABOVE_MS
}

ENV_MAX :: 128
PEER_MAX :: 128
TAG_MAX :: 64
TAGS_MAX :: 64

@(private)
word_byte :: proc(c: u8) -> bool {
	switch c {
	case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '.', '_', '-':
		return true
	}
	return false
}

// Environment and node names.
env_valid :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > ENV_MAX || name == "." || name == ".." {
		return false
	}
	for i in 0 ..< len(name) {
		if !word_byte(name[i]) {
			return false
		}
	}
	return true
}

// Peer IDs are colon separated nonempty components, matched case sensitively.
peer_valid :: proc(id: string) -> bool {
	if len(id) == 0 || len(id) > PEER_MAX {
		return false
	}
	start := 0
	for i in 0 ..= len(id) {
		if i < len(id) && id[i] != ':' {
			if !word_byte(id[i]) {
				return false
			}
			continue
		}
		part := id[start:i]
		if len(part) == 0 || part == "." || part == ".." {
			return false
		}
		start = i + 1
	}
	return true
}

tag_valid :: proc(tag: string) -> bool {
	if len(tag) == 0 || len(tag) > TAG_MAX {
		return false
	}
	for i in 0 ..< len(tag) {
		switch tag[i] {
		case 'a' ..= 'z', '0' ..= '9', ':', '.', '_', '-':
		case:
			return false
		}
	}
	return true
}

// A policy tag list holds 1 to 64 valid tags. Order and repeats are kept.
tags_valid :: proc(tags: []string) -> bool {
	if len(tags) == 0 || len(tags) > TAGS_MAX {
		return false
	}
	for tag in tags {
		if !tag_valid(tag) {
			return false
		}
	}
	return true
}

// Why a transition was refused. None admits it.
Refusal :: enum u8 {
	None,
	Role_Change,
	Env_Change,
	Not_Initialized,
	Same_Env,
	Same_Role,
	Addr_Required,
	Env_Conflict,
	Peer_Id_Conflict,
	Binding_Conflict,
	Not_Enrolled,
	Active_Work,
}

Init_Facts :: struct {
	exists:    bool, // a local configuration row exists
	same_role: bool,
	same_env:  bool,
	reset:     bool,
	active:    bool, // a sub task is neither pending nor ended
}

Init_Verdict :: struct {
	refusal: Refusal,
	clear:   bool, // delete peers, addresses, bindings, cache, policy and queues
}

decide_init :: proc(f: Init_Facts) -> Init_Verdict {
	// A claimed task may have a running agent; a reset would forget it.
	if f.reset && f.active {
		return {refusal = .Active_Work}
	}
	if f.exists && !f.reset {
		if !f.same_role {
			return {refusal = .Role_Change}
		}
		if !f.same_env {
			return {refusal = .Env_Change}
		}
	}
	return {clear = f.reset}
}

Add_Facts :: struct {
	initialized:      bool,
	is_local_env:     bool, // the peer name is the local environment
	opposite_role:    bool,
	local_is_main:    bool,
	has_addr:         bool,
	enrolled:         bool, // a peer row exists for this environment
	same_identity:    bool, // that row has the same peer ID and role
	peer_id_taken:    bool, // another environment uses this peer ID
	binding_conflict: bool,
}

Add_Verdict :: struct {
	refusal: Refusal,
	insert:  bool, // false refreshes only the address
}

decide_add :: proc(f: Add_Facts) -> Add_Verdict {
	switch {
	case !f.initialized:
		return {refusal = .Not_Initialized}
	case f.is_local_env:
		return {refusal = .Same_Env}
	case !f.opposite_role:
		return {refusal = .Same_Role}
	case f.local_is_main && !f.has_addr:
		return {refusal = .Addr_Required}
	case f.enrolled && !f.same_identity:
		return {refusal = .Env_Conflict}
	case f.peer_id_taken:
		return {refusal = .Peer_Id_Conflict}
	case f.binding_conflict:
		return {refusal = .Binding_Conflict}
	}
	return {insert = !f.enrolled}
}

decide_policy :: proc(enrolled: bool) -> Refusal {
	return enrolled ? .None : .Not_Enrolled
}
