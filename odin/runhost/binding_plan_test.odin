#+test
package runhost

import rs "../runstate"
import "core:testing"

@(private = "file")
plan_info :: proc(kind: Binding_Kind, revision, instance: [32]u8) -> (Binding_Info, [BINDING_BYTES]u8) {
	boot := arr16(1)
	fp := arr32(5)
	h := rs.Header{identity = {run_id = 7, definition = revision}, limit = 10, start_ms = 100, deadline_ms = 1000}
	base := policy_digest(fp, boot, h.limit, h.start_ms, h.deadline_ms, h.stall_ms)
	h.identity.policy, _ = plan_policy_digest(kind, revision, instance, base)
	bytes, _ := build_binding_plan(kind, h, boot, fp)
	info, _ := decode_binding_info(bytes[:])
	return info, bytes
}

@(test)
plan_bindings_use_distinct_magic_and_explicit_version :: proc(t: ^testing.T) {
	a, ab := plan_info(.Ordinary, arr32(1), arr32(2))
	m, mb := plan_info(.Model, arr32(1), arr32(2))
	p, pb := plan_info(.Profile, arr32(1), arr32(2))
	testing.expect(t, ab != mb && mb != pb && ab != pb)
	testing.expect(t, a.kind == .Ordinary && m.kind == .Model && p.kind == .Profile)
	testing.expect(t, a.version == .Plan_1 && m.version == .Plan_1 && p.version == .Plan_1)
	testing.expect(t, !binding_is_v2(ab[:]) && binding_is_v2(mb[:]) && binding_is_v3(pb[:]))
	legacy := rs.Header{identity = {run_id = 9, definition = arr32(3), policy = arr32(4)}, limit = 10, start_ms = 100, deadline_ms = 1000}
	lb, _ := build_binding_v2(legacy, arr16(1), arr32(5))
	li, lok := decode_binding_info(lb[:])
	testing.expect(t, lok && li.version == .Legacy && li.kind == .Model)
}

@(test)
plan_policy_needs_exact_pin_and_version :: proc(t: ^testing.T) {
	info, _ := plan_info(.Ordinary, arr32(1), arr32(2))
	testing.expect(t, binding_policy_ok(info, arr32(2)))
	testing.expect(t, !binding_policy_ok(info, nil))
	testing.expect(t, !binding_policy_ok(info, arr32(3)))
	// Changing either committed identity alone breaks the policy.
	other := info
	other.header.identity.definition = arr32(9)
	testing.expect(t, !binding_policy_ok(other, arr32(2)))
	// A different kind never reinterprets the same policy.
	crossed := info
	crossed.kind = .Model
	testing.expect(t, !binding_policy_ok(crossed, arr32(2)))
	// A new policy is never accepted as a legacy one.
	downgraded := info
	downgraded.version = .Legacy
	testing.expect(t, !binding_policy_ok(downgraded, arr32(2)))
	invalid := info
	invalid.version = .Invalid
	testing.expect(t, !binding_policy_ok(invalid, arr32(2)))
}

@(test)
legacy_policy_ignores_pin_and_rejects_plan_policy :: proc(t: ^testing.T) {
	boot := arr16(1)
	fp := arr32(5)
	h := rs.Header{identity = {run_id = 7, definition = arr32(1)}, limit = 10, start_ms = 100, deadline_ms = 1000}
	h.identity.policy = policy_digest(fp, boot, h.limit, h.start_ms, h.deadline_ms, h.stall_ms)
	bytes, _ := build_binding(h, boot, fp)
	info, ok := decode_binding_info(bytes[:])
	testing.expect(t, ok && info.version == .Legacy)
	testing.expect(t, binding_policy_ok(info, nil))
	testing.expect(t, binding_policy_ok(info, arr32(2)))
	// Same bytes under a new magic fail because the policy is not committed.
	h2 := h
	renamed, _ := build_binding_plan(.Ordinary, h2, boot, fp)
	rinfo, rok := decode_binding_info(renamed[:])
	testing.expect(t, rok && !binding_policy_ok(rinfo, arr32(2)))
}
