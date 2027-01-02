#+test
#+build darwin
package runhost

// Host helper tests over a real private store. The parent is a real committed
// run produced by execute. Its origin blobs are staged through the production
// stage_result, so the canonical key and Ref reader serves them back. Nothing
// here uses a provider or the network.

import "core:mem"
import "core:sys/posix"
import "core:testing"
import fr "../flowrun"
import rs "../runstate"
import st "../runstore"

st_none :: proc() -> st.Reason {return .None}
st_bad_result :: proc() -> st.Reason {return .Bad_Result}
st_invalid :: proc() -> st.Reason {return .Invalid}

PARENT_ID :: 77
PARENT_HOST :: "h-000000000000004d"

Derived_Fixture :: struct {
	root:      string,
	root_fd:   i32,
	device:    u64,
	host_fd:   i32,
	parent:    rs.Header,
	revision:  u64,
	chain:     [32]u8,
	plan:      ^fr.Plan,
}

derived_fixture_open :: proc(t: ^testing.T, f: ^Derived_Fixture, buf: ^[posix.PATH_MAX + 1]u8) -> bool {
	f.root = fixture_store(t, buf, "/rh-derived-XXXXXX")
	bp: Bar_Ctx
	platform := Platform{
		ctx = &bp, write = bar_write, snapshot = bar_snapshot,
		arm = fake_arm, disarm = fake_disarm, signalled = fake_signalled,
		wait_ms = fake_wait, now_ms = fake_now, boot_uuid = fake_boot,
	}
	req, kind := parse_request("run", {"--store", f.root, "--run-id", "77", "wf.json"})
	if !testing.expect(t, kind == .Ok) {return false}
	out: Report
	if !testing.expect(t, execute(req, platform, context.allocator, &out) == 0) {return false}
	receipt, reason := session_read(f.root, PARENT_ID)
	if !testing.expect_value(t, reason, st_none()) {return false}
	header, _, _, decoded := decode_binding(receipt.binding[:])
	if !testing.expect(t, decoded && receipt.terminal.cause == .Succeeded) {return false}
	f.parent, f.revision, f.chain = header, receipt.revision, receipt.chain
	root_fd, device, _, walked := walk_root(f.root)
	if !testing.expect_value(t, walked, st_none()) {return false}
	f.root_fd, f.device = root_fd, device
	host, hreason := open_named_dir(root_fd, PARENT_HOST)
	if !testing.expect_value(t, hreason, st_none()) {return false}
	f.host_fd = host
	plan, code := fr.plan_compile(transmute([]u8)string(DERIVED_FANOUT), context.allocator)
	if !testing.expect_value(t, code, fr.Code.None) {return false}
	f.plan = plan
	return true
}

derived_fixture_close :: proc(f: ^Derived_Fixture) {
	if f.plan != nil {fr.plan_release(&f.plan)}
	close_fd(f.host_fd)
	close_fd(f.root_fd)
}

// Stage one agent result of the parent and return its origin.
derived_stage_origin :: proc(t: ^testing.T, f: ^Derived_Fixture, index: u32, text: string) -> Origin_Ref {
	key := rs.Key{
		identity = f.parent.identity,
		ticket = {run_id = PARENT_ID, serial = 2 + index, step = 1, wave = 1, item = index},
		attempt = u64(1 + index),
	}
	ref := ref_of(transmute([]u8)text)
	ctx := Result_Ctx{host_fd = f.host_fd, device = f.device, identity = f.parent.identity}
	testing.expect_value(t, stage_result(&ctx, key, ref, transmute([]u8)text), st_none())
	return Origin_Ref{key = key, ref = ref}
}

derived_lineage :: proc(f: ^Derived_Fixture, kind: rs.Seed_Kind, form: Input_Form, step: u32, origins: []Origin_Ref, input: string) -> Lineage {
	l := Lineage{
		child = 88, parent = PARENT_ID, revision = f.revision, chain = f.chain,
		parent_definition = f.parent.identity.definition, definition = arr32(4), boot = arr16(5), grant = arr32(6),
		limit = 16, start_ms = 1000, deadline_ms = 5000, kind = kind, form = form, step = step,
		count = u32(len(origins)),
	}
	for o, i in origins {l.origins[i] = o}
	sealed := lineage_seal(&l, transmute([]u8)input)
	assert(sealed)
	return l
}

@(test)
seed_reconstructs_joined_input_from_origin_blobs :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	f: Derived_Fixture
	defer derived_fixture_close(&f)
	if !derived_fixture_open(t, &f, &tmpl) {return}
	first := derived_stage_origin(t, &f, 0, "a\"b")
	second := derived_stage_origin(t, &f, 1, "c")
	l := derived_lineage(&f, .Ready, .Joined, 2, []Origin_Ref{first, second}, JOINED_INPUT)
	binding, manifest, ok := derived_binding_build(l)
	testing.expect(t, ok)
	seed := new(Derived_Seed)
	defer free(seed)
	defer derived_seed_release(seed)
	testing.expect_value(t, derived_seed_reconstruct(seed, f.root_fd, f.device, binding[:], manifest[:], f.plan), st_none())
	testing.expect_value(t, string(seed.seed.input), JOINED_INPUT)
	testing.expect_value(t, seed.seed.kind, rs.Seed_Kind.Ready)
	testing.expect_value(t, seed.seed.step, u32(2))
	testing.expect_value(t, seed.base_used, u32(0))
	testing.expect_value(t, seed.manifest, lineage_digest(manifest[:]))
	testing.expect_value(t, seed.seed.manifest, seed.manifest)
	testing.expect_value(t, seed.seed.grant, l.grant)
	header, _, _, _ := decode_binding(binding[:])
	testing.expect(t, rs.seed_valid(f.plan, header, seed.seed))

	// The same evidence under a changed order or a missing blob never seeds.
	swapped := derived_lineage(&f, .Ready, .Joined, 2, []Origin_Ref{second, first}, JOINED_INPUT)
	sbinding, smanifest, sok := derived_binding_build(swapped)
	testing.expect(t, sok)
	testing.expect_value(t, derived_seed_reconstruct(seed, f.root_fd, f.device, sbinding[:], smanifest[:], f.plan), st_bad_result())
	testing.expect(t, seed_is_zero(seed))
	ghost := Origin_Ref{key = second.key, ref = ref_of(transmute([]u8)string("never staged"))}
	missing := derived_lineage(&f, .Ready, .Joined, 2, []Origin_Ref{first, ghost}, JOINED_INPUT)
	mbinding, mmanifest, mok := derived_binding_build(missing)
	testing.expect(t, mok)
	testing.expect(t, derived_seed_reconstruct(seed, f.root_fd, f.device, mbinding[:], mmanifest[:], f.plan) != st_none())
	testing.expect(t, seed_is_zero(seed))
}

@(test)
seed_reconstructs_single_entry_and_wave_children :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	f: Derived_Fixture
	defer derived_fixture_close(&f)
	if !derived_fixture_open(t, &f, &tmpl) {return}
	only := derived_stage_origin(t, &f, 0, "only")
	seed := new(Derived_Seed)
	defer free(seed)
	defer derived_seed_release(seed)

	single := derived_lineage(&f, .Ready, .Single, 2, []Origin_Ref{only}, "only")
	binding, manifest, ok := derived_binding_build(single)
	testing.expect(t, ok)
	testing.expect_value(t, derived_seed_reconstruct(seed, f.root_fd, f.device, binding[:], manifest[:], f.plan), st_none())
	testing.expect_value(t, string(seed.seed.input), "only")
	testing.expect_value(t, seed.base_used, u32(0))

	// An entry selection has empty carryover and still names its parent.
	entry := derived_lineage(&f, .Ready, .Empty, 0, []Origin_Ref{}, "")
	ebinding, emanifest, eok := derived_binding_build(entry)
	testing.expect(t, eok)
	testing.expect_value(t, derived_seed_reconstruct(seed, f.root_fd, f.device, ebinding[:], emanifest[:], f.plan), st_none())
	testing.expect_value(t, len(seed.seed.input), 0)
	testing.expect_value(t, seed.base_used, u32(0))

	// A worker wave child reserves serial 1 and carries no input.
	wave := derived_lineage(&f, .Wave, .Empty, 0, []Origin_Ref{}, "")
	wbinding, wmanifest, wok := derived_binding_build(wave)
	testing.expect(t, wok)
	testing.expect_value(t, derived_seed_reconstruct(seed, f.root_fd, f.device, wbinding[:], wmanifest[:], f.plan), st_none())
	testing.expect_value(t, seed.seed.kind, rs.Seed_Kind.Wave)
	testing.expect_value(t, seed.base_used, u32(1))
	testing.expect_value(t, len(seed.seed.input), 0)

	// A wave on a step that is not a fanout trigger fails the plan check.
	wrong := derived_lineage(&f, .Wave, .Empty, 1, []Origin_Ref{}, "")
	xbinding, xmanifest, xok := derived_binding_build(wrong)
	testing.expect(t, xok)
	testing.expect_value(t, derived_seed_reconstruct(seed, f.root_fd, f.device, xbinding[:], xmanifest[:], f.plan), st_bad_result())
	testing.expect(t, seed_is_zero(seed))
}

@(test)
seed_refuses_stale_parent_and_bad_inputs :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	f: Derived_Fixture
	defer derived_fixture_close(&f)
	if !derived_fixture_open(t, &f, &tmpl) {return}
	only := derived_stage_origin(t, &f, 0, "only")
	seed := new(Derived_Seed)
	defer free(seed)
	defer derived_seed_release(seed)
	good := derived_lineage(&f, .Ready, .Single, 2, []Origin_Ref{only}, "only")
	binding, manifest, ok := derived_binding_build(good)
	testing.expect(t, ok)
	testing.expect_value(t, derived_seed_reconstruct(seed, f.root_fd, f.device, binding[:], manifest[:], f.plan), st_none())

	stale := good
	stale.revision += 1
	b1, m1, ok1 := derived_binding_build(stale)
	testing.expect(t, ok1)
	testing.expect_value(t, derived_seed_reconstruct(seed, f.root_fd, f.device, b1[:], m1[:], f.plan), st_bad_result())
	other_chain := good
	other_chain.chain = arr32(9)
	b2, m2, ok2 := derived_binding_build(other_chain)
	testing.expect(t, ok2)
	testing.expect_value(t, derived_seed_reconstruct(seed, f.root_fd, f.device, b2[:], m2[:], f.plan), st_bad_result())
	other_definition := good
	other_definition.parent_definition = arr32(9)
	b3, m3, ok3 := derived_binding_build(other_definition)
	testing.expect(t, ok3)
	testing.expect_value(t, derived_seed_reconstruct(seed, f.root_fd, f.device, b3[:], m3[:], f.plan), st_bad_result())
	absent_parent := good
	absent_parent.parent = 99
	b4, m4, ok4 := derived_binding_build(absent_parent)
	testing.expect(t, ok4)
	testing.expect(t, derived_seed_reconstruct(seed, f.root_fd, f.device, b4[:], m4[:], f.plan) != st_none())

	// Tampered manifest bytes, a missing manifest and a nil plan never seed.
	bad := manifest
	bad[100] ~= 1
	testing.expect_value(t, derived_seed_reconstruct(seed, f.root_fd, f.device, binding[:], bad[:], f.plan), st_bad_result())
	testing.expect_value(t, derived_seed_reconstruct(seed, f.root_fd, f.device, binding[:], nil, f.plan), st_bad_result())
	testing.expect_value(t, derived_seed_reconstruct(seed, f.root_fd, f.device, binding[:], manifest[:], nil), st_invalid())
	testing.expect_value(t, derived_seed_reconstruct(nil, f.root_fd, f.device, binding[:], manifest[:], f.plan), st_invalid())

	// A plain binding is not a derived child and never yields a seed.
	plain, pok := build_binding(f.parent, arr16(1), arr32(1))
	testing.expect(t, pok)
	testing.expect_value(t, derived_seed_reconstruct(seed, f.root_fd, f.device, plain[:], nil, f.plan), st_bad_result())
	testing.expect(t, seed_is_zero(seed))
}

@(test)
pair_hook_serves_every_reader :: proc(t: ^testing.T) {
	wave := fixture_lineage(.Wave, .Empty)
	binding, manifest, ok := derived_binding_build(wave)
	testing.expect(t, ok)
	header, _, _, _ := decode_binding(binding[:])
	receipt_data := Receipt_Data{binding = binding, revision = 1, run_id = wave.child, chain = arr32(3)}
	receipt, rok := encode_receipt(receipt_data)
	testing.expect(t, rok)

	_, _, _, _, value, valid := session_pair_valid(&binding, &receipt, manifest[:], wave.child)
	testing.expect(t, valid)
	testing.expect_value(t, value.kind, Derived_Binding_Kind.Derived)
	testing.expect_value(t, value.base_used, u32(1))
	testing.expect_value(t, value.manifest, lineage_digest(manifest[:]))
	testing.expect_value(t, header.identity.run_id, wave.child)

	// Missing, short, extra, tampered and substituted manifests, a wrong ID.
	_, _, _, _, _, missing := session_pair_valid(&binding, &receipt, nil, wave.child)
	testing.expect(t, !missing)
	_, _, _, _, _, short := session_pair_valid(&binding, &receipt, manifest[:LINEAGE_BYTES - 1], wave.child)
	testing.expect(t, !short)
	long: [LINEAGE_BYTES + 1]u8
	copy(long[:], manifest[:])
	_, _, _, _, _, extra := session_pair_valid(&binding, &receipt, long[:], wave.child)
	testing.expect(t, !extra)
	tampered := manifest
	tampered[LINEAGE_BYTES - 1] ~= 1
	_, _, _, _, _, bad := session_pair_valid(&binding, &receipt, tampered[:], wave.child)
	testing.expect(t, !bad)
	_, _, _, _, _, wrong_id := session_pair_valid(&binding, &receipt, manifest[:], wave.child + 1)
	testing.expect(t, !wrong_id)

	// Entry and single-origin children keep base 0.
	entry := fixture_lineage(.Ready, .Empty)
	ebinding, emanifest, eok := derived_binding_build(entry)
	testing.expect(t, eok)
	ereceipt, erok := encode_receipt(Receipt_Data{binding = ebinding, revision = 1, run_id = entry.child, chain = arr32(3)})
	testing.expect(t, erok)
	_, _, _, _, evalue, evalid := session_pair_valid(&ebinding, &ereceipt, emanifest[:], entry.child)
	testing.expect(t, evalid)
	testing.expect_value(t, evalue.base_used, u32(0))
	testing.expect_value(t, evalue.kind, Derived_Binding_Kind.Derived)

	// A plain pair takes the old path and must not name a manifest.
	boot, fp := arr16(1), arr32(2)
	plain_header := rs.Header{identity = {run_id = 21, definition = arr32(1)}, limit = 10, start_ms = 100, deadline_ms = 1000}
	plain_header.identity.policy = policy_digest(fp, boot, plain_header.limit, plain_header.start_ms, plain_header.deadline_ms, plain_header.stall_ms)
	plain, pok := build_binding(plain_header, boot, fp)
	testing.expect(t, pok)
	plain_receipt, prok := encode_receipt(Receipt_Data{binding = plain, revision = 1, run_id = 21, chain = arr32(3)})
	testing.expect(t, prok)
	_, _, _, _, pvalue, pvalid := session_pair_valid(&plain, &plain_receipt, nil, 21)
	testing.expect(t, pvalid)
	testing.expect_value(t, pvalue, Binding_Check{})
	_, _, _, _, _, named := session_pair_valid(&plain, &plain_receipt, manifest[:], 21)
	testing.expect(t, !named)
}

@(test)
manifest_pin_is_read_once_and_rechecked :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	f: Derived_Fixture
	defer derived_fixture_close(&f)
	if !derived_fixture_open(t, &f, &tmpl) {return}
	l := fixture_lineage(.Wave, .Empty)
	binding, manifest, ok := derived_binding_build(l)
	testing.expect(t, ok)
	testing.expect_value(t, write_immutable(f.host_fd, LINEAGE_NAME, manifest[:], f.device), st_none())

	pinned: Pinned_Manifest
	testing.expect_value(t, derived_manifest_open(f.host_fd, f.device, &binding, &pinned), st_none())
	testing.expect(t, pinned.present && pinned.fd >= 0)
	testing.expect(t, pinned.bytes == manifest)
	testing.expect(t, derived_manifest_unchanged(f.host_fd, f.device, &pinned))
	testing.expect_value(t, len(derived_manifest_slice(&pinned)), LINEAGE_BYTES)

	// Unlinking the pinned file is a stale pin.
	testing.expect(t, posix.unlinkat(posix.FD(f.host_fd), LINEAGE_NAME, {}) == .OK)
	testing.expect(t, !derived_manifest_unchanged(f.host_fd, f.device, &pinned))
	derived_manifest_close(&pinned)
	testing.expect(t, !pinned.present && pinned.fd == -1)
	testing.expect_value(t, len(derived_manifest_slice(&pinned)), 0)

	// A derived binding without a manifest file is the bad pair refusal.
	testing.expect_value(t, derived_manifest_open(f.host_fd, f.device, &binding, &pinned), st_bad_result())
	testing.expect(t, !pinned.present)

	// A plain binding never opens a manifest.
	plain, pok := build_binding(f.parent, arr16(1), arr32(1))
	testing.expect(t, pok)
	testing.expect_value(t, derived_manifest_open(f.host_fd, f.device, &plain, &pinned), st_none())
	testing.expect(t, !pinned.present)
	testing.expect(t, derived_manifest_unchanged(f.host_fd, f.device, &pinned))
}

seed_is_zero :: proc(d: ^Derived_Seed) -> bool {
	zero := new(Derived_Seed)
	defer free(zero)
	return mem.compare_ptrs(d, zero, size_of(Derived_Seed)) == 0
}
