package publication

import "core:encoding/hex"
import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:strconv"
import "core:sys/posix"

import intent "../../../../odin/connectors/gmailwrite/intent"

// Read only the private, isolated approval prepared for this status probe.
// Running status at expiry discards the body only in that independent store.
draft_clock_status :: proc(row: json.Value, seconds: i64, answer: ^json.Object, d: Difference) -> bool {
	probe, ok := row.(json.Object)
	if !ok || len(probe) != 3 do return false
	offset, offset_ok := probe["offset"].(json.Integer)
	if !offset_ok || offset != json.Integer(seconds) do return false
	app, has_app := probe["app"].(json.String)
	id_text, has_id := probe["id"].(json.String)
	if !has_app || !has_id || len(id_text) != 32 || (seconds != -1 && seconds != 299 && seconds != 300) do return false
	fd, dir, plan, key, opened := load_private_draft(string(app), string(id_text), d)
	defer mem.zero_explicit(&key, size_of(key))
	if !opened do return false
	verified := intent.unused(dir, &plan)
	receipt: intent.Receipt
	state: intent.Status
	if verified {
		receipt, state = intent.status(dir, &plan, &key, i64(plan.issued) + seconds)
	}
	dir_closed := posix.close(dir)
	fd_closed := posix.close(fd)
	if !verified || dir_closed != .OK || fd_closed != .OK || receipt != {} do return false
	code: json.Integer = 0
	label: json.String
	switch state {
	case .Unavailable: code, label = 3, "unavailable"
	case .Ready: label = "ready"
	case .Expired: label = "expired"
	case .Outcome_Unknown, .Rejected, .Created: return false
	}
	// All other answer fields come from the observer's empty status result.
	answer^["exitCode"] = code
	answer^["statusExit"] = code
	answer^["familyState"] = label
	return true
}

// Check the exact policy, device, inode and ticket obtained from workflow
// status against the authenticated dispatch at the actual Gmail boundary.
draft_claim_matches :: proc(row: json.Value, d: Difference) -> bool {
	witness, ok := row.(json.Object)
	if !ok || len(witness) != 10 do return false
	app, has_app := witness["app"].(json.String)
	id, has_id := witness["id"].(json.String)
	policy, has_policy := witness["policy"].(json.String)
	if !has_app || !has_id || !has_policy || len(policy) != 64 do return false
	physical: intent.Physical
	if bytes, valid := hex.decode_into_buffer(transmute([]byte)string(policy), physical.policy[:]); !valid || len(bytes) != 32 {
		return false
	}
	for field in ([?]struct {name: string, target: ^u64be}{{"device", &physical.device}, {"inode", &physical.inode}, {"run", &physical.run}}) {
		s, text := witness[field.name].(json.String)
		n, parsed := strconv.parse_u64(string(s), 10)
		if !text || !parsed || n == 0 do return false
		field.target^ = u64be(n)
	}
	for field in ([?]struct {name: string, target: ^u32be}{
		{"serial", &physical.serial}, {"step", &physical.step}, {"wave", &physical.wave}, {"item", &physical.item},
	}) {
		n, present := witness[field.name].(json.Integer)
		if !present || n < 0 || n > i64(max(u32)) do return false
		field.target^ = u32be(n)
	}
	fd, dir, plan, key, opened := load_private_draft(string(app), string(id), d)
	defer mem.zero_explicit(&key, size_of(key))
	if !opened do return false
	matched := intent.dispatch_matches(dir, &plan, &key, physical)
	dir_closed := posix.close(dir)
	app_closed := posix.close(fd)
	return matched && dir_closed == .OK && app_closed == .OK
}


load_private_draft :: proc(app, id: string, d: Difference) -> (posix.FD, posix.FD, intent.Plan, intent.Key, bool) {
	path, safe := private_app(app, d)
	if !safe || len(id) != 32 do return -1, -1, {}, {}, false
	variables: intent.ID
	if n, decoded := hex.decode_into_buffer(transmute([]byte)id, variables[:]); !decoded || len(n) != 16 {
		return -1, -1, {}, {}, false
	}
	encoded, alloc_err := strings.clone_to_cstring(path, d.arena)
	if alloc_err != nil do return -1, -1, {}, {}, false
	fd := posix.open(encoded, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 do return -1, -1, {}, {}, false
	dir := intent.open_at(fd, false)
	if dir < 0 {
		_ = posix.close(fd)
		return -1, -1, {}, {}, false
	}
	key: intent.Key
	defer mem.zero_explicit(&key, size_of(key))
	plan: intent.Plan
	if intent.key_at(dir, false, &key) && intent.load(dir, variables, &key, &plan) {
		return fd, dir, plan, key, true
	}
	_ = posix.close(dir)
	_ = posix.close(fd)
	return -1, -1, {}, {}, false
}
