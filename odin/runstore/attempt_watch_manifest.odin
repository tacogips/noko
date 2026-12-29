package runstore

import fc "../flowcore"
import rs "../runstate"

WATCH_MANIFEST_MAGIC :: "NOKOAWM1"
WATCH_MANIFEST_VERSION :: 1
WATCH_RENDER_VERSION :: 1
WATCH_MANIFEST_BODY :: 16 + 24 + 8 + 6 * size_of(Digest) + 32 + 8 + 36
WATCH_MANIFEST_BYTES :: WATCH_MANIFEST_BODY + size_of(Digest)
WATCH_PROMPT_LIMIT :: 4096

Watch_Mode :: rs.Watch_Mode
Watch_Route :: enum u8 {Claude = 1, Codex = 2}
Watch_Strategy :: enum u8 {Nudge, Rerun}

Watch_Manifest :: struct {
	mode: Watch_Mode,
	route: Watch_Route,
	strategy: Watch_Strategy,
	run_id, start_ms, deadline_ms: u64,
	root_limit, revision_limit: u32,
	compiler, instance, source, window_pin, grant, policy: Digest,
	check_ms, stall_ms, grace_ms, final_limit: u64,
	max_nudges, max_replacements: u32,
	prompt: rs.Ref,
}

// The canonical bytes do not contain the header identity, which commits
// their digest. The window pin is an input commitment, not a journal cursor.
@(private)
watch_manifest_valid :: proc(m: Watch_Manifest) -> bool {
	if m.mode != .Normal && m.mode != .Window {return false}
	if (m.mode == .Window) != (m.window_pin != {}) {return false}
	if m.route != .Claude && m.route != .Codex {return false}
	if m.strategy != .Nudge && m.strategy != .Rerun {return false}
	if m.run_id == 0 || m.root_limit == 0 || m.root_limit > fc.MAX_BUDGET ||
	   m.revision_limit != rs.MAX_REVISION {return false}
	if m.check_ms == 0 || m.stall_ms < m.check_ms || m.stall_ms >= m.deadline_ms ||
	   m.deadline_ms > fc.MAX_DEADLINE_MS || m.grace_ms == 0 ||
	   m.grace_ms > fc.MAX_DEADLINE_MS || m.final_limit == 0 {
		return false
	}
	if m.max_nudges > MONITOR_MAX_REPLACEMENTS || m.max_replacements > MONITOR_MAX_REPLACEMENTS ||
	   m.prompt.size == 0 || m.prompt.size > WATCH_PROMPT_LIMIT || m.prompt.hash == {} {
		return false
	}
	return m.compiler != {} && m.instance != {} && m.source != {} && m.grant != {} && m.policy != {}
}

watch_manifest_encode :: proc(m: Watch_Manifest) -> (bytes: [WATCH_MANIFEST_BYTES]u8, digest: Digest, ok: bool) {
	if !watch_manifest_valid(m) {return {}, {}, false}
	w := Wire{buf = bytes[:], pos = 8}
	copy(bytes[:8], WATCH_MANIFEST_MAGIC)
	wire_put(&w, 2, WATCH_MANIFEST_VERSION)
	wire_put(&w, 2, WATCH_RENDER_VERSION)
	wire_put(&w, 1, u64(m.mode))
	wire_put(&w, 1, u64(m.route))
	wire_put(&w, 1, u64(m.strategy))
	wire_put(&w, 1, 0)
	header_times := [?]u64{m.run_id, m.start_ms, m.deadline_ms}
	for value in header_times {
		wire_put(&w, 8, value)
	}
	wire_put(&w, 4, u64(m.root_limit))
	wire_put(&w, 4, u64(m.revision_limit))
	digests := [?]Digest{m.compiler, m.instance, m.source, m.window_pin, m.grant, m.policy}
	for value in digests {
		wire_put_digest(&w, value)
	}
	times := [?]u64{m.check_ms, m.stall_ms, m.grace_ms, m.final_limit}
	for value in times {
		wire_put(&w, 8, value)
	}
	wire_put(&w, 4, u64(m.max_nudges))
	wire_put(&w, 4, u64(m.max_replacements))
	write_ref(bytes[w.pos:][:36], m.prompt)
	w.pos += 36
	if w.pos != WATCH_MANIFEST_BODY {return {}, {}, false}
	digest = hash_bytes(bytes[:WATCH_MANIFEST_BODY])
	copy(bytes[WATCH_MANIFEST_BODY:], digest[:])
	return bytes, digest, true
}

// Expected is the commitment selected by the runtime binding. A self-consistent
// file supplied from a different run does not pass this check.
watch_manifest_decode :: proc(bytes: []u8, expected: Digest) -> (Watch_Manifest, bool) {
	if len(bytes) != WATCH_MANIFEST_BYTES || string(bytes[:8]) != WATCH_MANIFEST_MAGIC ||
	   expected == {} || hash_bytes(bytes[:WATCH_MANIFEST_BODY]) != expected {
		return {}, false
	}
	for b, i in expected {
		if bytes[WATCH_MANIFEST_BODY+i] != b {return {}, false}
	}
	w := Wire{buf = bytes, pos = 8}
	if wire_get(&w, 2) != WATCH_MANIFEST_VERSION || wire_get(&w, 2) != WATCH_RENDER_VERSION {
		return {}, false
	}
	m: Watch_Manifest
	m.mode = Watch_Mode(wire_get(&w, 1))
	m.route = Watch_Route(wire_get(&w, 1))
	m.strategy = Watch_Strategy(wire_get(&w, 1))
	if wire_get(&w, 1) != 0 {return {}, false}
	m.run_id = wire_get(&w, 8)
	m.start_ms = wire_get(&w, 8)
	m.deadline_ms = wire_get(&w, 8)
	m.root_limit = u32(wire_get(&w, 4))
	m.revision_limit = u32(wire_get(&w, 4))
	m.compiler = wire_get_digest(&w)
	m.instance = wire_get_digest(&w)
	m.source = wire_get_digest(&w)
	m.window_pin = wire_get_digest(&w)
	m.grant = wire_get_digest(&w)
	m.policy = wire_get_digest(&w)
	m.check_ms = wire_get(&w, 8)
	m.stall_ms = wire_get(&w, 8)
	m.grace_ms = wire_get(&w, 8)
	m.final_limit = wire_get(&w, 8)
	m.max_nudges = u32(wire_get(&w, 4))
	m.max_replacements = u32(wire_get(&w, 4))
	m.prompt = read_ref(bytes[w.pos:][:36])
	if !watch_manifest_valid(m) {return {}, false}
	return m, true
}
