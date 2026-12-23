#+test
package runhost

// Lineage manifest codec, NOKODRV1 creation and the shared binding hook. All
// fixtures are synthetic values. Old binding versions must keep their exact
// behavior and every derived failure must be the same closed refusal.

import "core:testing"
import fr "../flowrun"
import rs "../runstate"

DERIVED_FANOUT :: `{"format":"noko-local-v1","id":"t","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"copy","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"copy"},{"id":"end","nodeId":"copy"}],"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end","fanoutDecl":{"items":["left","right"],"concurrency":2}}}]}`

JOINED_INPUT :: `["a\"b","c"]`

fixture_origin :: proc(index: u32, text: string) -> Origin_Ref {
	identity := rs.Identity{run_id = 7, definition = arr32(1), policy = arr32(2)}
	return Origin_Ref{
		key = rs.Key{identity = identity, ticket = {run_id = 7, serial = 2 + index, step = 1, wave = 1, item = index}, attempt = u64(1 + index)},
		ref = ref_of(transmute([]u8)text),
	}
}

fixture_lineage :: proc(kind: rs.Seed_Kind, form: Input_Form) -> Lineage {
	l := Lineage{
		child = 88, parent = 7, revision = 9, chain = arr32(3), parent_definition = arr32(1),
		definition = arr32(4), boot = arr16(5), grant = arr32(6),
		limit = 16, start_ms = 1000, deadline_ms = 5000, kind = kind, form = form,
	}
	input: []u8
	switch form {
	case .Empty:
		l.step = 0
	case .Single:
		l.step, l.count = 2, 1
		l.origins[0] = fixture_origin(0, "only")
		input = transmute([]u8)string("only")
	case .Joined:
		l.step, l.count = 2, 2
		l.origins[0] = fixture_origin(0, "a\"b")
		l.origins[1] = fixture_origin(1, "c")
		input = transmute([]u8)string(JOINED_INPUT)
	}
	ok := lineage_seal(&l, input)
	assert(ok)
	return l
}

@(test)
lineage_layout_is_fixed :: proc(t: ^testing.T) {
	testing.expect_value(t, LINEAGE_BYTES, 1438)
	l := fixture_lineage(.Ready, .Joined)
	bytes, ok := lineage_encode(l)
	testing.expect(t, ok)
	testing.expect_value(t, string(bytes[:8]), LINEAGE_MAGIC)
}

@(test)
lineage_roundtrip_and_every_byte_is_covered :: proc(t: ^testing.T) {
	cases := [?]Lineage{
		fixture_lineage(.Ready, .Empty), fixture_lineage(.Ready, .Single),
		fixture_lineage(.Ready, .Joined), fixture_lineage(.Wave, .Empty),
	}
	for l in cases {
		bytes, ok := lineage_encode(l)
		testing.expect(t, ok)
		decoded, dok := lineage_decode(bytes[:])
		testing.expect(t, dok && decoded == l)
		for i in 0 ..< len(bytes) {
			bad := bytes
			bad[i] ~= 1
			_, accepted := lineage_decode(bad[:])
			testing.expectf(t, !accepted, "byte %d changed unnoticed", i)
		}
		_, short := lineage_decode(bytes[:len(bytes) - 1])
		testing.expect(t, !short)
		long: [LINEAGE_BYTES + 1]u8
		copy(long[:], bytes[:])
		_, extra := lineage_decode(long[:])
		testing.expect(t, !extra)
		_, empty := lineage_decode(nil)
		testing.expect(t, !empty)
	}
}

@(test)
lineage_rejects_invalid_shapes :: proc(t: ^testing.T) {
	good := fixture_lineage(.Ready, .Joined)
	testing.expect(t, lineage_valid(&good))
	bad: Lineage
	bad = good; bad.child = 0
	testing.expect(t, !lineage_valid(&bad))
	bad = good; bad.child = bad.parent
	testing.expect(t, !lineage_valid(&bad))
	bad = good; bad.revision = rs.MAX_REVISION + 1
	testing.expect(t, !lineage_valid(&bad))
	bad = good; bad.grant = {}
	testing.expect(t, !lineage_valid(&bad))
	bad = good; bad.commitment = {}
	testing.expect(t, !lineage_valid(&bad))
	bad = good; bad.count = 3
	testing.expect(t, !lineage_valid(&bad))
	bad = good; bad.count = 1
	testing.expect(t, !lineage_valid(&bad))
	bad = good; bad.origins[1] = bad.origins[0]
	testing.expect(t, !lineage_valid(&bad))
	bad = good; bad.origins[5] = good.origins[0]
	testing.expect(t, !lineage_valid(&bad))
	bad = good; bad.origins[0].ref.size = 0
	testing.expect(t, !lineage_valid(&bad))
	bad = good; bad.origins[0].key.attempt = 0
	testing.expect(t, !lineage_valid(&bad))
	bad = good; bad.origins[0].key.ticket.run_id = 8
	testing.expect(t, !lineage_valid(&bad))
	bad = good; bad.input = {}
	testing.expect(t, !lineage_valid(&bad))
	bad = good; bad.base_used = 1
	testing.expect(t, !lineage_valid(&bad))
	bad = good; bad.limit = 0
	testing.expect(t, !lineage_valid(&bad))
	bad = good; bad.step = fr.MAX_STEPS
	testing.expect(t, !lineage_valid(&bad))
	wave := fixture_lineage(.Wave, .Empty)
	testing.expect_value(t, wave.base_used, u32(1))
	bad = wave; bad.base_used = 0
	testing.expect(t, !lineage_valid(&bad))
	bad = wave; bad.form = .Single
	testing.expect(t, !lineage_valid(&bad))
	bad = wave; bad.limit = 1
	testing.expect(t, !lineage_valid(&bad))
	entry := fixture_lineage(.Ready, .Empty)
	testing.expect_value(t, entry.base_used, u32(0))
	bad = entry; bad.input = ref_of(transmute([]u8)string("x"))
	testing.expect(t, !lineage_valid(&bad))
	single := fixture_lineage(.Ready, .Single)
	bad = single; bad.input.hash[0] ~= 1
	testing.expect(t, !lineage_valid(&bad))
	// Sealing refuses an input that does not fit the form.
	bad = entry
	testing.expect(t, !lineage_seal(&bad, transmute([]u8)string("x")))
	bad = single
	testing.expect(t, !lineage_seal(&bad, nil))
}

@(test)
derived_binding_builds_and_checks :: proc(t: ^testing.T) {
	cases := [?]Lineage{
		fixture_lineage(.Ready, .Empty), fixture_lineage(.Ready, .Single),
		fixture_lineage(.Ready, .Joined), fixture_lineage(.Wave, .Empty),
	}
	for l in cases {
		binding, manifest, ok := derived_binding_build(l)
		testing.expect(t, ok)
		testing.expect(t, binding_is_derived(binding[:]))
		value, checked := derived_binding_check(binding[:], manifest[:], l.definition, l.grant)
		testing.expect(t, checked)
		testing.expect_value(t, value.kind, Derived_Binding_Kind.Derived)
		testing.expect_value(t, value.base_used, rs.seed_base(l.kind))
		testing.expect_value(t, value.manifest, lineage_digest(manifest[:]))
		header, boot, fingerprint, decoded := decode_binding(binding[:])
		testing.expect(t, decoded)
		testing.expect_value(t, boot, l.boot)
		testing.expect_value(t, fingerprint, l.grant)
		testing.expect_value(t, header.identity.policy, rs.derived_policy(value.manifest, l.grant, l.commitment))
		testing.expect_value(t, header.identity.run_id, l.child)
		testing.expect_value(t, header.limit, l.limit)
		// The plain policy never matches, so an ordinary check cannot accept it.
		plain := policy_digest(fingerprint, boot, header.limit, header.start_ms, header.deadline_ms, header.stall_ms)
		testing.expect(t, plain != header.identity.policy)
	}
}

@(test)
derived_check_fails_closed :: proc(t: ^testing.T) {
	l := fixture_lineage(.Wave, .Empty)
	binding, manifest, ok := derived_binding_build(l)
	testing.expect(t, ok)
	// Missing, short, extra and tampered manifests.
	_, missing := derived_binding_check(binding[:], nil, l.definition, l.grant)
	testing.expect(t, !missing)
	_, short := derived_binding_check(binding[:], manifest[:LINEAGE_BYTES - 1], l.definition, l.grant)
	testing.expect(t, !short)
	long: [LINEAGE_BYTES + 1]u8
	copy(long[:], manifest[:])
	_, extra := derived_binding_check(binding[:], long[:], l.definition, l.grant)
	testing.expect(t, !extra)
	for i in 0 ..< len(manifest) {
		bad := manifest
		bad[i] ~= 1
		_, accepted := derived_binding_check(binding[:], bad[:], l.definition, l.grant)
		testing.expectf(t, !accepted, "manifest byte %d accepted", i)
	}
	// A valid manifest of another lineage is a substitution.
	other := fixture_lineage(.Wave, .Empty)
	other.step = 1
	testing.expect(t, lineage_seal(&other, nil))
	_, other_manifest, other_ok := derived_binding_build(other)
	testing.expect(t, other_ok && other_manifest != manifest)
	_, swapped := derived_binding_check(binding[:], other_manifest[:], l.definition, l.grant)
	testing.expect(t, !swapped)
	// Wrong definition and grant.
	_, wrong_definition := derived_binding_check(binding[:], manifest[:], arr32(9), l.grant)
	testing.expect(t, !wrong_definition)
	_, wrong_grant := derived_binding_check(binding[:], manifest[:], l.definition, arr32(9))
	testing.expect(t, !wrong_grant)
	// Every binding byte is covered by its own digest.
	for i in 0 ..< len(binding) {
		bad := binding
		bad[i] ~= 1
		_, accepted := derived_binding_check(bad[:], manifest[:], l.definition, l.grant)
		testing.expectf(t, !accepted, "binding byte %d accepted", i)
	}
	// A manifest that disagrees with the header on a pinned field.
	header, boot, _, _ := decode_binding(binding[:])
	changed := header
	changed.deadline_ms += 1
	rebuilt, built := build_binding_derived(changed, boot, l.grant)
	testing.expect(t, built)
	_, deadline := derived_binding_check(rebuilt[:], manifest[:], l.definition, l.grant)
	testing.expect(t, !deadline)
	// The plain policy on a derived magic never falls back.
	plain_header := header
	plain_header.identity.policy = policy_digest(l.grant, boot, header.limit, header.start_ms, header.deadline_ms, header.stall_ms)
	fallback, fb_built := build_binding_derived(plain_header, boot, l.grant)
	testing.expect(t, fb_built)
	_, fell_back := derived_binding_check(fallback[:], manifest[:], l.definition, l.grant)
	testing.expect(t, !fell_back)
	_, plain_no_manifest := derived_binding_check(fallback[:], nil, l.definition, l.grant)
	testing.expect(t, !plain_no_manifest)
	// A policy that omits the manifest digest is refused.
	forged := header
	forged.identity.policy = rs.derived_policy(arr32(7), l.grant, l.commitment)
	forged_binding, forged_built := build_binding_derived(forged, boot, l.grant)
	testing.expect(t, forged_built)
	_, forged_ok := derived_binding_check(forged_binding[:], manifest[:], l.definition, l.grant)
	testing.expect(t, !forged_ok)
}

@(test)
unknown_binding_magic_is_refused :: proc(t: ^testing.T) {
	l := fixture_lineage(.Ready, .Single)
	binding, manifest, ok := derived_binding_build(l)
	testing.expect(t, ok)
	// NOKOHST4 belongs to monitored execution: its envelope decodes, but it is
	// never accepted as a derived child (checked below).
	for magic in ([?]string{"NOKOHST0", "NOKOHST5", "NOKOHST\x00", "nokohst4", "NOKODRV0", "NOKODRV2", "nokodrv1", "NOKODRV\x00", "NOKODRV\xff"}) {
		bad := binding
		copy(bad[:8], magic)
		digest := sha256(bad[:200])
		copy(bad[200:], digest[:])
		_, _, _, decoded := decode_binding(bad[:])
		testing.expectf(t, !decoded, "magic %q decoded", magic)
		_, accepted := derived_binding_check(bad[:], manifest[:], l.definition, l.grant)
		testing.expectf(t, !accepted, "magic %q accepted", magic)
	}
	monitored := binding
	copy(monitored[:8], BINDING_MAGIC_V4)
	mdigest := sha256(monitored[:200])
	copy(monitored[200:], mdigest[:])
	_, monitored_accepted := derived_binding_check(monitored[:], manifest[:], l.definition, l.grant)
	testing.expect(t, !monitored_accepted, "monitored NOKOHST4 accepted as derived")
}

plain_build_binding_v1 :: proc(header: rs.Header, boot: [16]u8, fingerprint: [32]u8) -> ([BINDING_BYTES]u8, bool) {
	return build_binding(header, boot, fingerprint)
}

@(test)
plain_bindings_keep_their_exact_check :: proc(t: ^testing.T) {
	boot := arr16(5)
	fp := arr32(6)
	header := rs.Header{identity = {run_id = 21, definition = arr32(1)}, limit = 10, start_ms = 100, deadline_ms = 1000, stall_ms = 0}
	header.identity.policy = policy_digest(fp, boot, header.limit, header.start_ms, header.deadline_ms, header.stall_ms)
	builders := [?]proc(rs.Header, [16]u8, [32]u8) -> ([BINDING_BYTES]u8, bool){plain_build_binding_v1, build_binding_v2, build_binding_v3}
	for build in builders {
		binding, ok := build(header, boot, fp)
		testing.expect(t, ok)
		value, checked := derived_binding_check(binding[:], nil, header.identity.definition, fp)
		testing.expect(t, checked)
		testing.expect_value(t, value, Binding_Check{})
		// The definition and grant arguments never matter to a plain binding.
		_, ignored := derived_binding_check(binding[:], nil, {}, {})
		testing.expect(t, ignored)
		// A plain binding that names a manifest fails closed.
		manifest, mok := lineage_encode(fixture_lineage(.Ready, .Single))
		testing.expect(t, mok)
		_, named := derived_binding_check(binding[:], manifest[:], header.identity.definition, fp)
		testing.expect(t, !named)
		_, one_byte := derived_binding_check(binding[:], []u8{0}, header.identity.definition, fp)
		testing.expect(t, !one_byte)
		// A wrong policy is the old refusal.
		wrong := header
		wrong.identity.policy[0] ~= 1
		bad, bad_ok := build(wrong, boot, fp)
		testing.expect(t, bad_ok)
		_, accepted := derived_binding_check(bad[:], nil, header.identity.definition, fp)
		testing.expect(t, !accepted)
	}
}

@(test)
derived_policy_and_seed_agree_with_runstate :: proc(t: ^testing.T) {
	plan, code := fr.plan_compile(transmute([]u8)string(DERIVED_FANOUT), context.allocator)
	testing.expect_value(t, code, fr.Code.None)
	if plan == nil {return}
	defer fr.plan_release(&plan)
	cases := [?]Lineage{
		fixture_lineage(.Ready, .Empty), fixture_lineage(.Ready, .Single),
		fixture_lineage(.Ready, .Joined), fixture_lineage(.Wave, .Empty),
	}
	inputs := [?]string{"", "only", JOINED_INPUT, ""}
	for l, i in cases {
		binding, manifest, ok := derived_binding_build(l)
		testing.expect(t, ok)
		value, checked := derived_binding_check(binding[:], manifest[:], l.definition, l.grant)
		testing.expect(t, checked)
		header, _, _, _ := decode_binding(binding[:])
		text := inputs[i]
		input := transmute([]u8)text
		seed := rs.Seed{kind = l.kind, step = l.step, input = input, manifest = value.manifest, grant = l.grant}
		commitment, committed := rs.seed_commitment(header.identity, seed)
		testing.expect(t, committed)
		testing.expect_value(t, commitment, l.commitment)
		testing.expect(t, rs.seed_valid(plan, header, seed))
		// A changed seed field changes the commitment and fails the policy.
		changed := seed
		changed.step = 1 if l.kind == .Wave else 0
		if l.kind == .Ready && l.step == 0 {changed.step = 2}
		testing.expect(t, !rs.seed_valid(plan, header, changed))
		if len(input) > 0 {
			other := seed
			other.input = input[:len(input) - 1]
			testing.expect(t, !rs.seed_valid(plan, header, other))
		}
		testing.expect_value(t, seed_base_of(seed), value.base_used)
	}
}

seed_base_of :: proc(seed: rs.Seed) -> u32 {
	return rs.seed_base(seed.kind)
}

@(test)
joined_input_matches_the_canonical_encoder :: proc(t: ^testing.T) {
	slots: [fr.MAX_ITEMS][fr.MAX_TEXT_BYTES]u8
	lens: [fr.MAX_ITEMS]int
	lens[0] = copy(slots[0][:], "a\"b")
	lens[1] = copy(slots[1][:], "c")
	out: [64]u8
	n, ok := fr.join_array(&slots, &lens, 2, out[:])
	testing.expect(t, ok)
	testing.expect_value(t, string(out[:n]), JOINED_INPUT)
}
