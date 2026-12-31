package wrike

import "core:crypto/hash"
import "core:encoding/json"
import "core:mem"
import "core:strings"
import "reader"
import "spec"
import "wire"
import "writer"

// The exact independently granted route required for an uncertain effect.
lookup_request :: proc(op: spec.ID, target: spec.Target) -> (reader.Request, bool) {
	read: spec.ID
	#partial switch op {
	case .Tasks_Create: read = .Tasks_List
	case .Tasks_Update: read = .Tasks_Get
	case .Folders_Create: read = .Folders_List
	case .Folders_Update: read = .Folders_Get
	case: return {}, false
	}
	r := reader.Request{op = read, target = target}
	return r, reader.valid(r)
}

@(private)
Lookup :: struct {
	change: writer.Change,
	facts: writer.Facts,
	tag, tenant: string,
	count, matches, unique_size: int,
	unique: [spec.MAX_ID]u8,
	conflict: bool,
	fingerprint: Digest,
	allocator: mem.Allocator,
}

// Ignore unrelated rows, but count every exact-marker candidate. A second
// marked identifier or any mismatch keeps the result unknown.
@(private)
lookup_visit :: proc(ctx: rawptr, row: json.Object, token: string) -> bool {
	state := (^Lookup)(ctx)
	state.count += 1
	if spec.get(state.change.op).method == .Put {
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena)
		defer mem.dynamic_arena_destroy(&arena)
		raw, err := json.unparse(row, {sort_maps_by_key = true}, mem.dynamic_arena_allocator(&arena))
		if err != nil {return false}
		hash.hash_string_to_buffer(.SHA256, raw, state.fingerprint[:])
	}
	description := wire.member(row, "description")
	if !strings.contains(description, state.tag) {return true}
	state.matches += 1
	id, valid := writer.receipt_id(state.change, row, state.tenant)
	if !valid || strings.contains(id, token) || !writer.facts_match(&state.facts, row, state.allocator) {
		state.conflict = true
		return true
	}
	state.unique_size = copy(state.unique[:], id)
	return true
}

@(private)
scan_lookup :: proc(env: ^Env, b: ^Binding, w: ^Binding, change: writer.Change, facts: writer.Facts,
                     right: reader.Request, a: mem.Allocator) -> (Lookup, bool) {
	if b.policy.role != .Reader || b.policy.account == w.policy.account ||
	   b.policy.subject != w.policy.subject || b.policy.host != w.policy.host ||
	   !live(env, w, false) || !live(env, b, false) {return {}, false}
	tag, formed := writer.marker(change.correlation, a)
	if !formed {return {}, false}
	result := Lookup{change = change, facts = facts, tag = tag, tenant = b.policy.subject, allocator = a}
	cursor, complete := read_rows(env, b, right, lookup_visit, &result, a)
	return result, complete && cursor == "" && live(env, w, false) && live(env, b)
}

Correlation_Result :: enum u8 {Invalid, Unique, Unknown}

Correlation :: struct {
	state: Correlation_Result,
	id: [spec.MAX_ID]u8,
	length: int,
}

// Consumer API for a previously issued effect. Both logins are reloaded and
// must still match the caller's frozen snapshots. The public result contains
// only the proved identifier. An empty, incomplete or conflicting scan
// returns Unknown, including when the candidate is on a later page.
lookup_correlation :: proc(env: ^Env, writer_binding, reader_binding: ^Binding,
                           change: writer.Change, a: mem.Allocator) -> Correlation {
	if writer_binding == nil || reader_binding == nil ||
	   !writer.valid_correlation(change.correlation) {return {}}
	w, ws, wst := inspect(env, writer_binding.policy.account, writer_binding.policy.host, a)
	r, rs, rst := inspect(env, reader_binding.policy.account, reader_binding.policy.host, a)
	if wst != .Ok || rst != .Ok || ws != .Active || rs != .Active ||
	   w.auth != writer_binding.auth || r.auth != reader_binding.auth {return {}}
	if _, allowed := right_for(&w.policy, change.op, change.target); !allowed {return {}}
	request, built := writer.build(change, a)
	read, scoped := lookup_request(change.op, change.target)
	if !built || !scoped {return {}}
	result, ok := scan_lookup(env, &r, &w, change, request.facts, read, a)
	if !ok || result.matches != 1 || result.conflict || result.unique_size == 0 {return {state = .Unknown}}
	return {.Unique, result.unique, result.unique_size}
}
