#+build darwin
package runhost

// Host side of a derived child. The pinned manifest file is read once under
// the reader pins. The single seed helper authenticates the manifest through
// derived_binding_check, re-reads every referenced origin through the
// canonical key and Ref reader, rebuilds the exact input with the join
// encoder, and requires the recorded input Ref and seed commitment. Nothing
// is parsed or reserialized, and a failure leaves no seed.

import fr "../flowrun"
import rs "../runstate"
import st "../runstore"
import "core:mem"

LINEAGE_NAME :: "lineage"

// The lineage manifest of a derived child, pinned beside binding and receipt.
// A plain binding never has one. The zero value is an absent manifest.
Pinned_Manifest :: struct {
	present: bool,
	fd:      i32,
	bytes:   [LINEAGE_BYTES]u8,
}

// Open and read the manifest of a derived binding. Plain bindings return None
// with no manifest. A missing, short, long or unsafe manifest of a derived
// binding is the same refusal as any other bad pair.
derived_manifest_open :: proc(host: i32, device: u64, binding: ^[BINDING_BYTES]u8, m: ^Pinned_Manifest) -> st.Reason {
	m^ = {fd = -1}
	if !binding_is_derived(binding[:]) {return .None}
	fd, reason := session_open_file(host, LINEAGE_NAME, device, m.bytes[:])
	if reason != .None {
		mem.zero_explicit(m, size_of(Pinned_Manifest))
		m.fd = -1
		return .IO if reason == .IO else .Bad_Result
	}
	m.present, m.fd = true, fd
	return .None
}

derived_manifest_close :: proc(m: ^Pinned_Manifest) {
	if m == nil {return}
	if m.present {close_fd(m.fd)}
	m^ = {fd = -1}
}

// The bytes the hook takes. Empty for a plain binding.
@(private)
derived_manifest_slice :: proc(m: ^Pinned_Manifest) -> []u8 {
	return m.bytes[:] if m.present else nil
}

// The pinned manifest must still be the same file with the same bytes.
@(private)
derived_manifest_unchanged :: proc(host: i32, device: u64, m: ^Pinned_Manifest) -> bool {
	if !m.present {return true}
	fresh: [LINEAGE_BYTES]u8
	fd, reason := session_open_file(host, LINEAGE_NAME, device, fresh[:])
	if fd >= 0 {close_fd(fd)}
	_, _, _, size, _, _, ok := fd_meta(m.fd)
	return reason == .None && ok && size == LINEAGE_BYTES && fresh == m.bytes &&
		file_binding_size_ok(host, LINEAGE_NAME, m.fd, device, LINEAGE_BYTES)
}

// Everything the scheduler seed borrows. Seed.input points into `input`, so
// this value must stay in place while the seed is in use. Release zeroes it.
Derived_Seed :: struct {
	seed:      rs.Seed,
	history:   [rs.DERIVED_PREFIX_MAX]rs.Imported_Closure,
	base_used: u32,
	manifest:  [32]u8,
	input:     [fr.MAX_JOINED_BYTES]u8,
	slots:     [fr.MAX_ITEMS][fr.MAX_TEXT_BYTES]u8,
	lens:      [fr.MAX_ITEMS]int,
}

derived_seed_release :: proc(d: ^Derived_Seed) {
	if d != nil {mem.zero_explicit(d, size_of(Derived_Seed))}
}

// Authenticate the derived binding and rebuild its exact seed from evidence.
// `root_fd` is the pinned private store root and `plan` the plan compiled from
// the sealed definition. The parent head is checked against the selected
// revision and chain of the manifest. Every origin is read from the host
// directory of its own run. On any failure the output is zeroed.
derived_seed_reconstruct :: proc(out: ^Derived_Seed, root_fd: i32, device: u64, binding, manifest: []u8, plan: ^fr.Plan) -> st.Reason {
	if out == nil {return .Invalid}
	derived_seed_release(out)
	reason := derived_seed_fill(out, root_fd, device, binding, manifest, plan)
	if reason != .None {derived_seed_release(out)}
	return reason
}

@(private)
derived_seed_fill :: proc(out: ^Derived_Seed, root_fd: i32, device: u64, binding, manifest: []u8, plan: ^fr.Plan) -> st.Reason {
	if root_fd < 0 || plan == nil || !plan.admitted {return .Invalid}
	header, _, grant, decoded := decode_binding(binding)
	if !decoded || !binding_is_derived(binding) {return .Bad_Result}
	value, checked := derived_binding_check(binding, manifest, header.identity.definition, grant)
	if !checked || value.kind != .Derived {return .Bad_Result}
	l, valid := lineage_decode(manifest)
	if !valid {return .Bad_Result}
	if l.prefix.mode != .Invalid {
		return derived_prefix_reconstruct(out, root_fd, device, binding, manifest, plan, header, value, &l)
	}
	if r := derived_parent_check(root_fd, &l); r != .None {return r}
	for i in 0 ..< int(l.count) {
		n, r := derived_origin_read(root_fd, device, l.origins[i], out.slots[i][:])
		if r != .None {return r}
		out.lens[i] = n
	}
	size := 0
	switch l.form {
	case .Empty:
	case .Single:
		size = out.lens[0]
		copy(out.input[:], out.slots[0][:size])
	case .Joined:
		joined, ok := fr.join_array(&out.slots, &out.lens, int(l.count), out.input[:])
		if !ok {return .Bad_Result}
		size = joined
	}
	input := out.input[:size]
	if l.form == .Empty {
		if size != 0 {return .Bad_Result}
	} else if ref_of(input) != l.input {
		return .Bad_Result
	}
	seed := rs.Seed{kind = l.kind, step = l.step, input = input, manifest = value.manifest, grant = l.grant, node_access = value.rule == .Node_Access_V2}
	commitment, committed := rs.seed_commitment(header.identity, seed)
	if !committed || commitment != l.commitment || !rs.seed_valid(plan, header, seed) {return .Bad_Result}
	out.seed, out.base_used, out.manifest = seed, value.base_used, value.manifest
	return .None
}

// Only callers that have authenticated the ancestry may enter this branch.
// Bytes come from the sealed child source's compiled literal.
@(private)
derived_seed_pure :: proc(out: ^Derived_Seed, l: ^Lineage, header: rs.Header, rule: Access_Rule,
                        manifest: [32]u8, plan: ^fr.Plan) -> bool {
	_, _, text, pure := rs.derived_pure_path(plan, l.step)
	if !pure || l.prefix.count > rs.DERIVED_PREFIX_MAX || ref_of(transmute([]u8)text) != l.input {return false}
	copy(out.input[:], text)
	out.history = l.prefix.rows
	seed := lineage_seed(l, out.input[:len(text)])
	seed.history = out.history[:l.prefix.count]
	seed.manifest, seed.grant = manifest, l.grant
	seed.node_access = rule == .Node_Access_V2
	commitment, valid := rs.seed_commitment(header.identity, seed)
	if !valid || commitment != l.commitment || !rs.seed_valid(plan, header, seed) {return false}
	out.seed, out.base_used, out.manifest = seed, l.base_used, manifest
	return true
}

// The selected parent head must be the settled one the manifest names.
@(private)
derived_parent_check :: proc(root_fd: i32, l: ^Lineage) -> st.Reason {
	header, summary, status := st.committed(root_fd, l.parent)
	if status.reason != .None {return status.reason}
	if header.identity.run_id != l.parent || header.identity.definition != l.parent_definition ||
	   summary.revision != l.revision || summary.digest != l.chain || summary.terminal.cause == .None {
		return .Bad_Result
	}
	return .None
}

// One origin text through the canonical key and Ref reader. The origin run
// owns the blob, so its own host directory is opened for the read.
@(private)
derived_origin_read :: proc(root_fd: i32, device: u64, o: Origin_Ref, dst: []u8) -> (int, st.Reason) {
	name: [18]u8
	copy(name[:2], "h-")
	hex := id_hex(o.key.identity.run_id)
	copy(name[2:], hex[:])
	fd, opened := open_named_dir(root_fd, string(name[:]))
	if opened != .None {return 0, opened}
	defer close_fd(fd)
	ctx := Result_Ctx{host_fd = fd, device = device, identity = o.key.identity}
	n, reason := result_reader(&ctx, o.key, o.ref, dst)
	if reason != .None {return 0, reason}
	if n != int(o.ref.size) {return 0, .Bad_Result}
	return n, .None
}

// Reopen of a committed pure child, including read-only replay consumers.
// The verifier measures ancestors without write authority for readers and
// includes the live owner checks when the caller owns rebuild.
@(private)
derived_prefix_reconstruct :: proc(
	out: ^Derived_Seed, root_fd: i32, device: u64, binding, manifest: []u8, plan: ^fr.Plan,
	header: rs.Header, value: Binding_Check, l: ^Lineage, owner: ^st.Owner = nil, token: u64 = 0,
	a := context.allocator,
) -> st.Reason {
	if l == nil || l.prefix.mode == .Invalid || l.step >= u32(plan.n_steps) {return .Bad_Result}
	name: [18]u8
	copy(name[:2], "h-")
	hex := id_hex(header.identity.run_id)
	copy(name[2:], hex[:])
	host, opened := open_named_dir(root_fd, string(name[:]))
	if opened != .None {return opened}
	defer close_fd(host)
	id: Identity_Record
	if _, reason := read_private_file(host, IDENTITY_NAME, id[:], len(id), device); reason != .None {
		return reason
	}
	grant := grant_fingerprint(false, {})
	if l.grant != grant || value.kind != .Derived {return .Bad_Result}
	req := Select_Request{owner = owner, token = token, parent = l.parent, step_id = fr.plan_step_id(plan, l.step)}
	checked, status := prefix_verify(req, &id, l.revision, l.prefix.recovery_root, a, read_only = owner == nil, pinned_root = root_fd)
	if status.reason != .None {
		if status.reason == .Store {return status.store}
		return .Bad_Result
	}
	defer prefix_release(&checked, a)
	expected := checked.witness
	source := &checked.hops[0]
	if l.prefix.mode == .Fresh {
		expected.overlay = prefix_suffix_projection(&id, expected.rows[:expected.count])
		expected.mode, expected.count, expected.rows = .Fresh, 0, {}
		expected.family_parent = source.lineage.prefix.family_parent
		expected.family_root = l.child if expected.family_parent == 0 else source.lineage.prefix.family_root
	} else if source.lineage.prefix.mode == .Fresh {
		return .Bad_Result
	}
	if l.prefix != expected || l.origins[0] != checked.delivery || l.chain != source.parent.data.chain ||
	   l.boot != source.parent.info.boot || l.limit > source.parent.header.limit ||
	   l.deadline_ms != source.parent.header.deadline_ms || l.stall_ms != source.parent.header.stall_ms ||
	   l.start_ms < source.parent.header.start_ms ||
	   value.rule != (source.parent.value.rule if source.parent.check.manifest.present else source.parent.info.rule) ||
	   !derived_prefix_child_unchanged(root_fd, device, header.identity.run_id, binding, manifest, checked, a) {
		return .Bad_Result
	}
	if !derived_seed_pure(out, l, header, value.rule, value.manifest, plan) {return .Bad_Result}
	return .None
}

// The child stores its own sealed literal. Refuse a changed source or a
// supplied manifest/binding that differs from the committed host's bytes.
@(private)
derived_prefix_child_unchanged :: proc(root: i32, device, id: u64, binding, manifest: []u8, checked: ^Prefix_Checked, a: mem.Allocator) -> bool {
	name: [18]u8
	copy(name[:2], "h-")
	hex := id_hex(id)
	copy(name[2:], hex[:])
	host, reason := open_named_dir(root, string(name[:]))
	if reason != .None {return false}
	defer close_fd(host)
	raw_binding: [BINDING_BYTES]u8
	raw_manifest: [LINEAGE_BYTES]u8
	_, br := read_private_file(host, "binding", raw_binding[:], BINDING_BYTES, device)
	_, mr := read_private_file(host, LINEAGE_NAME, raw_manifest[:], LINEAGE_BYTES, device)
	if br != .None || mr != .None || string(raw_binding[:]) != string(binding) || string(raw_manifest[:]) != string(manifest) {
		return false
	}
	// Use the caller's allocator and exact length. A failed allocation refuses.
	raw, err := make([]u8, checked.source_len, a)
	if err != .None {return false}
	defer delete(raw, a)
	_, sr := read_private_file(host, "source", raw, len(raw), device)
	return sr == .None && string(raw) == string(checked.source[:checked.source_len])
}
