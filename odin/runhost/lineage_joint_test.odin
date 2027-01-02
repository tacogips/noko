#+test
package runhost

// Cross-feature regressions of the joined rerun lineage and durable plan
// features. A derived child (NOKODRV1) and a plan binding (NOKOPLN1 to 3) or a
// legacy binding (NOKOHST1 to 3) must never be read as one another, whatever a
// forger does with the magic or the trailing digest. NOKOHST4 belongs to
// monitored execution and is never a derived child. All values are synthetic.

import rs "../runstate"
import "core:testing"

@(private = "file")
reseal :: proc(binding: [BINDING_BYTES]u8, magic: string) -> [BINDING_BYTES]u8 {
	out := binding
	copy(out[:8], magic)
	digest := sha256(out[:200])
	copy(out[200:], digest[:])
	return out
}

@(private = "file")
joint_header :: proc() -> (rs.Header, [16]u8, [32]u8) {
	boot, fp := arr16(5), arr32(6)
	h := rs.Header{identity = {run_id = 21, definition = arr32(1)}, limit = 10, start_ms = 100, deadline_ms = 1000}
	h.identity.policy = policy_digest(fp, boot, h.limit, h.start_ms, h.deadline_ms, h.stall_ms)
	return h, boot, fp
}

@(private = "file")
joint_plan_binding :: proc(kind: Binding_Kind, pin: [32]u8) -> [BINDING_BYTES]u8 {
	h, boot, fp := joint_header()
	base := h.identity.policy
	h.identity.policy, _ = plan_policy_digest(kind, h.identity.definition, pin, base)
	bytes, ok := build_binding_plan(kind, h, boot, fp)
	assert(ok)
	return bytes
}

@(test)
derived_magic_is_nokodrv1_and_never_nokohst4 :: proc(t: ^testing.T) {
	testing.expect_value(t, BINDING_MAGIC_DERIVED, "NOKODRV1")
	testing.expect_value(t, len(BINDING_MAGIC_DERIVED), 8)
	l := fixture_lineage(.Ready, .Single)
	binding, manifest, ok := derived_binding_build(l)
	testing.expect(t, ok)
	testing.expect_value(t, string(binding[:8]), "NOKODRV1")
	testing.expect(t, binding_is_derived(binding[:]))
	// The monitored execution magic is a real binding family of its own: it
	// decodes and classifies as Monitored, but never as derived, and the derived
	// check refuses it.
	forged := reseal(binding, "NOKOHST4")
	testing.expect(t, !binding_is_derived(forged[:]))
	_, _, _, decoded := decode_binding(forged[:])
	testing.expect(t, decoded)
	kind, version := binding_class(forged[:])
	testing.expect(t, kind == .Monitored && version == .Legacy)
	_, accepted := derived_binding_check(forged[:], manifest[:], l.definition, l.grant)
	testing.expect(t, !accepted)
	_, bare := derived_binding_check(forged[:], nil, l.definition, l.grant)
	testing.expect(t, !bare)
}

@(test)
derived_binding_kind_is_distinct_from_the_plan_kind :: proc(t: ^testing.T) {
	// Two different enums: the hook kind and the plan magic family.
	testing.expect_value(t, Derived_Binding_Kind.Plain, Derived_Binding_Kind(0))
	testing.expect_value(t, Derived_Binding_Kind.Derived, Derived_Binding_Kind(1))
	testing.expect_value(t, Binding_Kind.Ordinary, Binding_Kind(1))
	l := fixture_lineage(.Ready, .Empty)
	binding, _, ok := derived_binding_build(l)
	testing.expect(t, ok)
	// A derived binding is no plan binding: the plan classification refuses it.
	kind, version := binding_class(binding[:])
	testing.expect(t, kind == .Invalid && version == .Invalid)
	_, info_ok := decode_binding_info(binding[:])
	testing.expect(t, !info_ok)
}

@(test)
ordinary_plan_and_legacy_receipts_are_not_derived_children :: proc(t: ^testing.T) {
	l := fixture_lineage(.Ready, .Single)
	_, manifest, ok := derived_binding_build(l)
	testing.expect(t, ok)
	h, boot, fp := joint_header()
	legacy, lok := build_binding(h, boot, fp)
	testing.expect(t, lok)
	testing.expect(t, !binding_is_derived(legacy[:]))
	pin := arr32(7)
	for kind in ([]Binding_Kind{.Ordinary, .Model, .Profile}) {
		plan := joint_plan_binding(kind, pin)
		testing.expect(t, !binding_is_derived(plan[:]))
		header, _, fingerprint, decoded := decode_binding(plan[:])
		testing.expect(t, decoded)
		// The plan binding is judged by binding_policy_ok with its pin only. The
		// derived hook neither accepts it as plain nor as derived, with or without
		// a manifest.
		_, named := derived_binding_check(plan[:], manifest[:], header.identity.definition, fingerprint)
		testing.expect(t, !named)
		_, bare := derived_binding_check(plan[:], nil, header.identity.definition, fingerprint)
		testing.expect(t, !bare)
		info, iok := decode_binding_info(plan[:])
		testing.expect(t, iok && info.version == .Plan_1 && binding_policy_ok(info, pin))
	}
	// A legacy binding keeps the plain contract and never takes a manifest.
	value, checked := derived_binding_check(legacy[:], nil, h.identity.definition, fp)
	testing.expect(t, checked)
	testing.expect_value(t, value, Binding_Check{})
	_, with_manifest := derived_binding_check(legacy[:], manifest[:], h.identity.definition, fp)
	testing.expect(t, !with_manifest)
}

@(test)
forged_magic_swaps_between_the_features_are_refused :: proc(t: ^testing.T) {
	l := fixture_lineage(.Ready, .Joined)
	derived, manifest, ok := derived_binding_build(l)
	testing.expect(t, ok)
	h, boot, fp := joint_header()
	legacy, _ := build_binding(h, boot, fp)
	pin := arr32(7)
	plan := joint_plan_binding(.Ordinary, pin)

	// Derived bytes renamed to a legacy or plan magic. The old policy rules reject
	// the derived policy, and the plan rule needs the pin and its own digest.
	for magic in ([]string{BINDING_MAGIC, BINDING_MAGIC_V2, BINDING_MAGIC_V3, BINDING_MAGIC_PLAN, BINDING_MAGIC_PLAN_MODEL, BINDING_MAGIC_PLAN_PROFILE}) {
		renamed := reseal(derived, magic)
		_, accepted := derived_binding_check(renamed[:], manifest[:], l.definition, l.grant)
		testing.expectf(t, !accepted, "derived renamed to %q accepted by the hook", magic)
		_, plain := derived_binding_check(renamed[:], nil, l.definition, l.grant)
		testing.expectf(t, !plain, "derived renamed to %q accepted as plain", magic)
		info, iok := decode_binding_info(renamed[:])
		testing.expect(t, iok)
		testing.expectf(t, !binding_policy_ok(info, pin) && !binding_policy_ok(info, nil), "derived renamed to %q passed the plan policy", magic)
	}

	// Legacy and plan bytes renamed to the derived magic never reach a manifest
	// based success: the hook needs the derived policy of exactly that manifest.
	for source in ([][BINDING_BYTES]u8{legacy, plan}) {
		renamed := reseal(source, BINDING_MAGIC_DERIVED)
		testing.expect(t, binding_is_derived(renamed[:]))
		_, accepted := derived_binding_check(renamed[:], manifest[:], l.definition, l.grant)
		testing.expect(t, !accepted)
		_, bare := derived_binding_check(renamed[:], nil, h.identity.definition, fp)
		testing.expect(t, !bare)
		// And the plan classification still refuses the derived magic.
		_, info_ok := decode_binding_info(renamed[:])
		testing.expect(t, !info_ok)
	}
}

@(test)
derived_binding_with_any_flipped_byte_is_never_plain_or_plan :: proc(t: ^testing.T) {
	l := fixture_lineage(.Wave, .Empty)
	derived, manifest, ok := derived_binding_build(l)
	testing.expect(t, ok)
	for i in 0 ..< BINDING_BYTES {
		bad := derived
		bad[i] ~= 1
		_, accepted := derived_binding_check(bad[:], manifest[:], l.definition, l.grant)
		testing.expectf(t, !accepted, "byte %d accepted", i)
		_, info_ok := decode_binding_info(bad[:])
		testing.expectf(t, !info_ok, "byte %d decoded as a plan or legacy binding", i)
	}
}
