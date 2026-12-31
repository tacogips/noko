package runhost

import rc "../recovery"
import rs "../runstate"
import st "../runstore"

BINDING_MAGIC_WATCH :: "NOKOAW01"
BINDING_MAGIC_WATCH_WINDOW :: "NOKOAW02"

@(private)
watch_binding_mode :: proc(data: []u8) -> rs.Watch_Mode {
	if len(data) != BINDING_BYTES {return .Off}
	switch string(data[:8]) {
	case BINDING_MAGIC_WATCH: return .Normal
	case BINDING_MAGIC_WATCH_WINDOW: return .Window
	}
	return .Off
}

@(private)
watch_binding_policy :: proc(h: rs.Header, boot: [16]u8, manifest: st.Digest) -> st.Digest {
	// The manifest commits compiler, instance, window pin, route and policy.
	// Here the domain and runtime coordinates join that immutable commitment.
	domain :: "noko-attempt-watch/binding/v1"
	coords := policy_digest(manifest, boot, h.limit, h.start_ms, h.deadline_ms, h.stall_ms, .Node_Access_V2)
	buf: [len(domain) + 1 + 32]u8
	copy(buf[:], domain)
	buf[len(domain)] = u8(h.watch)
	copy(buf[len(domain) + 1:], coords[:])
	return sha256(buf[:])
}

@(private)
build_watch_binding :: proc(h: rs.Header, boot: [16]u8, manifest: st.Digest) -> ([BINDING_BYTES]u8, bool) {
	if manifest == {} || h.identity.policy != watch_binding_policy(h, boot, manifest) {
		return {}, false
	}
	bytes, ok := st.encode_watch_header(h)
	if !ok {return {}, false}
	magic := BINDING_MAGIC_WATCH_WINDOW if h.watch == .Window else BINDING_MAGIC_WATCH
	return binding_envelope(magic, bytes, boot, manifest), true
}

// Structural decode is suitable for receipt framing only. An execution
// open also verifies the private manifest, source and prompt.
@(private)
watch_binding_header :: proc(data: []u8) -> (rs.Header, [16]u8, st.Digest, bool) {
	mode := watch_binding_mode(data)
	if mode == .Off {return {}, {}, {}, false}
	sum := sha256(data[:200])
	if string(data[200:]) != string(sum[:]) {return {}, {}, {}, false}
	h, ok := st.decode_watch_header(data[8:8 + st.HEADER_BYTES])
	if !ok || h.watch != mode {return {}, {}, {}, false}
	boot: [16]u8
	manifest: st.Digest
	copy(boot[:], data[152:168])
	copy(manifest[:], data[168:200])
	if manifest == {} || h.identity.policy != watch_binding_policy(h, boot, manifest) {return {}, {}, {}, false}
	return h, boot, manifest, true
}

@(private)
open_watch_binding :: proc(data, manifest_bytes: []u8, prompt: string) -> (rs.Header, st.Watch_Manifest, rc.Policy, bool) {
	h, _, manifest, ok := watch_binding_header(data)
	if !ok {return {}, {}, {}, false}
	pin, valid := st.watch_manifest_decode(manifest_bytes, manifest)
	if !valid || pin.mode != h.watch || pin.run_id != h.identity.run_id ||
	   pin.source != h.identity.definition || pin.root_limit != h.limit ||
	   pin.start_ms != h.start_ms || pin.deadline_ms != h.deadline_ms || pin.stall_ms != h.stall_ms {
		return {}, {}, {}, false
	}
	policy, restored := watch_restore_policy(pin, prompt)
	if !restored {return {}, {}, {}, false}
	return h, pin, policy, true
}
