#+build darwin
package runhost

// Native selection for a rerun. One confirmed, settled parent is pinned under
// a live runstore owner of the same private root. Its complete selected image
// is replayed and folded, the selected step is resolved against the actual
// route history, and every carried origin is re-read through the canonical key
// and Ref reader and confirmed in the committed journal of its own run. The
// result is a checked Selection the publisher turns into a lineage and seed.
// This file never writes, repairs, dispatches or calls a provider.
//
// A refusal leaves no Selection. Nothing here prints input, grant, path or raw
// error data.

import fr "../flowrun"
import re "../rerunevidence"
import rs "../runstate"
import st "../runstore"
import "core:mem"
import "core:sys/posix"

// The one input of the hook. The owner and token belong to the caller, who
// holds them through validation and publication. Borrowed for the call only.
Select_Request :: struct {
	root:    string,
	owner:   ^st.Owner,
	token:   u64,
	parent:  u64,
	step_id: string,
	max_steps: u32, // typed local limit, zero inherits
	// A caller that may show a blocker sets disclose and its launch grant. The
	// zero value never releases detail.
	disclose:  bool,
	has_grant: bool,
	grant:     fr.Grant,
}

// Checked evidence for the publisher. Everything is a value. Origins are
// bound to their own run, so an imported origin keeps its original identity
// while Parent names the immediate source. Release zeroes the whole value.
Selection :: struct {
	parent, revision:                         u64,
	chain, parent_definition, parent_policy: [32]u8,
	parent_derived:                           bool,
	depth:                                    u32, // checked ancestor hops
	target:                                   re.Instance,
	kind:                                     rs.Seed_Kind,
	form:                                     Input_Form,
	step, count:                              u32, // seed step and carried origins
	origins:                                  [fr.MAX_ITEMS]Origin_Ref,
	carry:                                    [fr.MAX_ITEMS]re.Origin,
	verified:                                 [re.MAX_SLOTS]re.Origin,
	n_verified:                               u32,
	imported:                                 bool,
	invalidated:                              [fr.MAX_STEPS]bool,
	input_len:                                int,
	input:                                    [fr.MAX_JOINED_BYTES]u8,
}

selection_release :: proc(sel: ^^Selection, a: mem.Allocator) {
	if sel == nil || sel^ == nil {return}
	mem.zero_explicit(sel^, size_of(Selection))
	free(sel^, a)
	sel^ = nil
}

// Fill the parent side of a lineage and seal it with the carried input. The
// caller sets child, definition, boot, grant, limit and times first, because
// the seed commitment covers the child and its definition.
selection_lineage :: proc(sel: ^Selection, l: ^Lineage) -> bool {
	if sel == nil || l == nil {return false}
	l.parent, l.revision, l.chain, l.parent_definition = sel.parent, sel.revision, sel.chain, sel.parent_definition
	l.kind, l.form, l.step, l.count = sel.kind, sel.form, sel.step, sel.count
	l.origins = sel.origins
	return lineage_seal(l, sel.input[:sel.input_len])
}

// Fresh delivery keys of one child, one per ordered input slot, each citing
// its origin. Equal bytes never merge two deliveries.
selection_deliveries :: proc(sel: ^Selection, child: u64, out: []re.Delivery) -> (n: int, ok: bool) {
	if sel == nil {return 0, false}
	return re.deliveries(child, sel.parent, sel.carry[:sel.count], out)
}

@(private)
Select_Parent :: struct {
	root_fd:  i32,
	device:   u64,
	inode:    u64,
	host:     i32,
	run:      i32,
	binding:  i32,
	receipt:  i32,
	host_name: [18]u8,
	check:    Session_Read_Check,
	header:   rs.Header,
	data:     Receipt_Data,
	value:    Binding_Check,
	info:     Binding_Info,
}

// Large state of one selection. The caller allocator owns it and the call
// zeroes it before release.
@(private)
Select_Work :: struct {
	parent:  Select_Parent,
	fold:    Select_Fold,
	trace:   Result_Trace,
	derived: Derived_Seed,
	lineage: Lineage,
	ws_a:    rs.Workspace,
	ws_b:    rs.Workspace,
	texts:   [fr.MAX_ITEMS][fr.MAX_TEXT_BYTES]u8,
	lens:    [fr.MAX_ITEMS]int,
	source:  [fr.MAX_INPUT_BYTES]u8,
	recheck: [fr.MAX_INPUT_BYTES]u8,
}

@(private)
select_store :: proc(r: st.Reason) -> Select_Status {
	return Select_Status{reason = .Store, store = r}
}

@(private)
select_owner_ok :: proc(req: Select_Request, device, inode: u64) -> bool {
	o := req.owner
	return o != nil && o.self == o && o.live && !o.poisoned && req.token != 0 && o.generation == req.token &&
		o.pid == i32(posix.getpid()) && o.root_device == device && o.root_inode == inode
}

@(private)
select_parent_close :: proc(p: ^Select_Parent) {
	for fd in ([]i32{p.binding, p.receipt, p.run, p.host, p.root_fd}) {
		if fd >= 0 {close_fd(fd)}
	}
	session_check_release(&p.check)
	p.binding, p.receipt, p.run, p.host, p.root_fd = -1, -1, -1, -1, -1
}

// Neither a pending image nor receipt staging may exist for the parent.
@(private)
select_staging_clean :: proc(host, run: i32, max_entries := 0) -> st.Reason {
	entry: posix.stat_t
	if sys_lstatat(posix.FD(run), "pending", &entry) == .OK {return .Stale}
	if rh_errno()^ != ENOENT {return .IO}
	duplicate := posix.dup(posix.FD(host))
	if duplicate < 0 {return .IO}
	note_scan(i32(duplicate))
	dir := posix.fdopendir(duplicate)
	if dir == nil {
		posix.close(duplicate)
		return .IO
	}
	defer {
		_ = posix.closedir(dir)
	}
	posix.rewinddir(dir)
	entries := 0
	for {
		rh_errno()^ = 0
		item := posix.readdir(dir)
		if item == nil {
			if rh_errno()^ != 0 {return .IO}
			return .None
		}
		entries += 1
		if max_entries != 0 && entries > max_entries {return .Limit}
		leaf := string(cstring(rawptr(&item.d_name[0])))
		if len(leaf) >= 2 && leaf[:2] == "t-" {return .Stale}
	}
}

@(private)
select_parent_open :: proc(p: ^Select_Parent, req: Select_Request, read_only := false, pinned_root: i32 = -1, max_entries := 0) -> st.Reason {
	p^ = {root_fd = -1, host = -1, run = -1, binding = -1, receipt = -1}
	reason: st.Reason
	if pinned_root >= 0 {
		p.root_fd = i32(posix.dup(posix.FD(pinned_root)))
		if p.root_fd < 0 {return .IO}
		device, inode, _, _, _, _, valid := fd_meta(p.root_fd)
		if !valid {return .IO}
		p.device, p.inode = device, inode
	} else {
		p.root_fd, p.device, p.inode, reason = walk_root(req.root)
	}
	if reason != .None {
		p.root_fd = -1
		return reason
	}
	if !read_only && !select_owner_ok(req, p.device, p.inode) {return .Ownership_Lost}
	copy(p.host_name[:2], "h-")
	hex := id_hex(req.parent)
	copy(p.host_name[2:], hex[:])
	p.host, reason = open_named_dir(p.root_fd, string(p.host_name[:]))
	if reason != .None {return reason}
	binding_bytes: [BINDING_BYTES]u8
	receipt_bytes: [RECEIPT_BYTES]u8
	p.binding, reason = session_open_file(p.host, "binding", p.device, binding_bytes[:])
	if reason != .None {return reason}
	p.receipt, reason = session_open_file(p.host, "receipt", p.device, receipt_bytes[:])
	if reason != .None {return reason}
	p.check = Session_Read_Check{
		root = p.root_fd, host = p.host, binding = p.binding, receipt = p.receipt, device = p.device,
		root_path = req.root, host_name = string(p.host_name[:]), binding_size = BINDING_BYTES, receipt_size = RECEIPT_BYTES,
		binding_bytes = binding_bytes, receipt_bytes = receipt_bytes, pin_fd = -1,
	}
	// The one shared verification: plan bindings need their committed pin, derived
	// bindings their pinned manifest, and a forged magic is refused for both.
	p.data, p.info, reason = session_pair_verified(p.host, p.device, &p.check, req.parent)
	if reason != .None {return reason}
	p.header, p.value = p.info.header, p.check.value
	name, named := st.run_directory_name(req.parent)
	if !named {return .Invalid}
	p.run, reason = open_named_dir(p.root_fd, string(name[:]))
	if reason != .None {return reason}
	if reason = select_staging_clean(p.host, p.run, max_entries); reason != .None {return reason}
	return .None
}

// One accepted agent success must be committed exactly once in the journal of
// its own run, under the key and Ref the origin names.
@(private)
Origin_Probe :: struct {
	key:   rs.Key,
	ref:   rs.Ref,
	found: int,
}

@(private)
origin_probe_observe :: proc(ctx: rawptr, revision: u64, digest: st.Digest, record: ^rs.Record) {
	p := (^Origin_Probe)(ctx)
	if p == nil || record == nil {return}
	if record.event.op == .Complete && record.event.outcome == .Success && record.event.key == p.key &&
	   record.closed_count == 1 && record.closed[0].disposition == .Success && record.closed[0].output == p.ref &&
	   record.closed[0].ticket == p.key.ticket && record.closed[0].attempt == p.key.attempt {
		p.found += 1
	}
}

@(private)
select_confirm_origin :: proc(root: string, o: Origin_Ref) -> Select_Status {
	probe := Origin_Probe{key = o.key, ref = o.ref}
	receipt, reason := session_read_observed(root, o.key.identity.run_id, origin_probe_observe, &probe)
	if reason != .None {return select_store(reason)}
	header, _, _, decoded := decode_binding(receipt.binding[:])
	if !decoded || header.identity != o.key.identity || receipt.terminal.cause == .None || probe.found != 1 {
		return refuse(.Evidence)
	}
	return {}
}

// Walk the derived ancestry of a derived parent. Every hop is a confirmed
// settled run whose head matches the manifest that names it. The walk stops
// at a plain run. Cycles and more than MAX_DEPTH hops are refused.
@(private)
select_ancestors :: proc(req: Select_Request, p: ^Select_Parent, first: Lineage) -> (depth: u32, status: Select_Status) {
	seen: [re.MAX_DEPTH + 1]u64
	seen[0] = req.parent
	cur := first
	for hops in u32(1) ..= re.MAX_DEPTH + 1 {
		if d := re.depth_ok(hops); !d.ok {return 0, refuse(.Depth)}
		for i in 0 ..< int(hops) {
			if seen[i] == cur.parent {return 0, refuse(.Cycle)}
		}
		seen[hops] = cur.parent
		receipt, reason := session_read(req.root, cur.parent)
		if reason != .None {return 0, select_store(reason)}
		header, _, fingerprint, decoded := decode_binding(receipt.binding[:])
		if !decoded || receipt.revision != cur.revision || receipt.chain != cur.chain || receipt.terminal.cause == .None ||
		   header.identity.definition != cur.parent_definition {
			return 0, refuse(.Evidence)
		}
		if !binding_is_derived(receipt.binding[:]) {return hops, {}}
		hname: [18]u8
		copy(hname[:2], "h-")
		hex := id_hex(cur.parent)
		copy(hname[2:], hex[:])
		host, hr := open_named_dir(p.root_fd, string(hname[:]))
		if hr != .None {return 0, select_store(hr)}
		pinned: Pinned_Manifest
		mr := derived_manifest_open(host, p.device, &receipt.binding, &pinned)
		close_fd(host)
		if mr != .None {return 0, select_store(mr)}
		value, checked := derived_binding_check(receipt.binding[:], pinned.bytes[:], header.identity.definition, fingerprint)
		next, valid := lineage_decode(pinned.bytes[:])
		derived_manifest_close(&pinned)
		if !checked || value.kind != .Derived || !valid {return 0, refuse(.Evidence)}
		cur = next
	}
	return 0, refuse(.Depth)
}

// The parent was admitted. Replay it completely, fold its records and bind the
// two to the confirmed receipt.
@(private)
select_replay :: proc(w: ^Select_Work, plan: ^fr.Plan, seed: ^rs.Seed, req: Select_Request, pinned: ^Select_Parent = nil) -> Select_Status {
	p := pinned if pinned != nil else &w.parent
	check := prefix_read_final_check if pinned != nil else session_read_final_check
	selected, summary, status := st.committed(p.root_fd, req.parent, check, &p.check, select_fold_observe, &w.fold)
	if status.reason != .None {return select_store(status.reason)}
	if !session_stream_matches(selected, summary, p.header, p.data) {return refuse(.Evidence)}
	w.trace.inner = {host_fd = p.host, device = p.device, identity = p.header.identity}
	head, replayed, rstatus := st.committed_replay(p.root_fd, p.header, plan, p.data.revision, p.data.chain, trace_reader, &w.trace, &w.ws_a, &w.ws_b, check, &p.check, seed)
	if rstatus.reason != .None {return select_store(rstatus.reason)}
	if head == nil || replayed.identity != p.header.identity || replayed.revision != p.data.revision ||
	   replayed.digest != p.data.chain || replayed.terminal != p.data.terminal || w.trace.overflow {
		return refuse(.Evidence)
	}
	terminal, _, ok := rs.terminal_result(head)
	if !ok || terminal != p.data.terminal || !select_fold_finish(&w.fold) || w.fold.terminal != p.data.terminal ||
	   head.scheduler.used != w.fold.next_serial - 1 {
		return refuse(.Evidence)
	}
	return {}
}

// Read every carried origin through the canonical key and Ref reader, rebuild
// the exact input with the join encoder and compare it with the recorded one.
@(private)
select_materialize :: proc(w: ^Select_Work, out: ^Selection, res: ^Resolution) -> Select_Status {
	p := &w.parent
	out.kind, out.step, out.form, out.target, out.imported = res.kind, res.step, res.form, res.target, res.imported
	switch {
	case res.imported:
		l := &w.lineage
		if !p.check.manifest.present || w.lineage.kind != .Ready {return refuse(.Corrupt)}
		out.form, out.count, out.origins = l.form, l.count, l.origins
		if res.has_expected && (l.form == .Empty || res.expected != l.input) {return refuse(.Corrupt)}
	case res.n_origins > 0:
		for i in 0 ..< res.n_origins {
			origin, found := select_origin(&w.fold, res.slots[res.n_slots - res.n_origins + i])
			if !found {return refuse(.Corrupt)}
			out.origins[i] = origin
		}
		out.count = u32(res.n_origins)
	}
	for i in 0 ..< int(out.count) {
		n, reason := derived_origin_read(p.root_fd, p.device, out.origins[i], w.texts[i][:])
		if reason != .None {return select_store(reason)}
		w.lens[i] = n
		if res.imported || out.origins[i].key.identity.run_id != out.parent {
			if s := select_confirm_origin(w.parent.check.root_path, out.origins[i]); s.reason != .None {return s}
		}
	}
	switch out.form {
	case .Empty:
		out.input_len = 0
	case .Single:
		out.input_len = w.lens[0]
		copy(out.input[:], w.texts[0][:out.input_len])
	case .Joined:
		joined, ok := fr.join_array(&w.texts, &w.lens, int(out.count), out.input[:])
		if !ok {return refuse(.Corrupt)}
		out.input_len = joined
	}
	if out.form != .Empty && res.has_expected && ref_of(out.input[:out.input_len]) != res.expected {return refuse(.Evidence)}
	if res.imported && out.form != .Empty && ref_of(out.input[:out.input_len]) != w.lineage.input {return refuse(.Evidence)}
	for i in 0 ..< int(out.count) {
		o := out.origins[i]
		out.carry[i] = re.Origin{slot = u32(i), attempt = re.Attempt{
			instance = {o.key.ticket.step, o.key.ticket.wave, o.key.ticket.item}, attempt = u32(o.key.attempt),
			serial = o.key.ticket.serial, outcome = .Success, ref_size = u64(o.ref.size), ref_digest = o.ref.hash,
		}}
	}
	out.verified, out.n_verified, out.invalidated = res.verified, u32(res.n_slots), res.invalidated
	return {}
}

// The grant rule shared by the derive path and blocker disclosure.
@(private)
rerun_grant_matches :: proc(plan: ^fr.Plan, has_grant: bool, grant: fr.Grant, sealed: [32]u8) -> bool {
	return (plan.agents > 0) == has_grant && grant_fingerprint(has_grant, grant) == sealed
}

// Release blocker detail only after the checks the success path makes before a
// child can exist, while the parent is still pinned. Any failed check returns
// nothing, so the prior generic refusal stands.
@(private)
select_disclose :: proc(w: ^Select_Work, plan: ^fr.Plan, req: Select_Request, status: Select_Status, seeded: bool) -> re.Blocker {
	p := &w.parent
	if !req.disclose || status.reason != .Blocked {return {}}
	if p.info.kind != .Ordinary || p.header.identity.run_id != req.parent {return {}}
	if !rerun_grant_matches(plan, req.has_grant, req.grant, p.info.fingerprint) {return {}}
	if !select_blocker_admitted(&w.fold, status.blocking, status.blocked_by) {return {}}
	if seeded {
		if _, ancestry := select_ancestors(req, p, w.lineage); ancestry.reason != .None {return {}}
	}
	size, reason := read_private_file(p.host, "source", w.recheck[:], 0, p.device)
	if reason != .None || sha256(w.recheck[:size]) != p.header.identity.definition {return {}}
	if !session_read_final_check(&p.check) || !select_owner_ok(req, p.device, p.inode) {return {}}
	_, again, committed := st.committed(p.root_fd, req.parent, session_read_final_check, &p.check)
	if committed.reason != .None || again.revision != p.data.revision || again.digest != p.data.chain {return {}}
	blocker, _ := re.disclose(re.Decision{reason = status.blocked_by, blocking = status.blocking}, true)
	return blocker
}

@(private)
select_run :: proc(w: ^Select_Work, out: ^Selection, req: Select_Request, a: mem.Allocator) -> Select_Status {
	p := &w.parent
	defer select_parent_close(p)
	if reason := select_parent_open(p, req); reason != .None {return select_store(reason)}
	if p.data.terminal.cause == .None {return refuse(.Unsettled)}
	if p.data.terminal.cause == .Ambiguous || p.data.terminal.uncertain_count != 0 {return refuse(.Uncertain_Work)}
	size, sreason := read_private_file(p.host, "source", w.source[:], 0, p.device)
	if sreason != .None {return select_store(sreason)}
	if sha256(w.source[:size]) != p.header.identity.definition {return select_store(.Corrupt)}
	// Admit through the same pinned path as execution. A question source has no
	// rerun semantics and is refused, never replayed as an ordinary plan.
	ad, qplan, acode := admit_or_question(w.source[:size], true, a, p.info.version)
	if qplan != nil {
		question_release(&qplan)
		return refuse(.Unsupported_Carry)
	}
	if acode != "" {return select_store(.Bad_Result)}
	defer admitted_release(&ad)
	if plan_has_question(admitted_plan(&ad)) {return refuse(.Unsupported_Carry)}
	// A derived child writes no version 4 records, so a plan that needs them is
	// refused here, before anything durable exists.
	if fr.plan_versioned(admitted_plan(&ad)) {return refuse(.Unsupported_Carry)}
	if ad.revision != p.header.identity.definition {return select_store(.Corrupt)}
	pin: Maybe([32]u8)
	if p.check.has_pin {pin = p.check.pin_bytes}
	if pr := check_admitted_pin(p.info, pin, &ad); pr != .None {return select_store(pr)}
	plan := admitted_plan(&ad)

	seed: ^rs.Seed
	seeded := p.value.kind == .Derived
	seed_kind := rs.Seed_Kind.Ready
	seed_step: u32
	if seeded {
		// The seed lives in the work value, which the caller zeroes on exit.
		if r := derived_seed_reconstruct(&w.derived, p.root_fd, p.device, p.check.binding_bytes[:], p.check.manifest.bytes[:], plan); r != .None {return select_store(r)}
		l, valid := lineage_decode(p.check.manifest.bytes[:])
		if !valid {return refuse(.Evidence)}
		w.lineage, seed = l, &w.derived.seed
		seed_kind, seed_step = l.kind, l.step
	}
	if !select_fold_init(&w.fold, plan, p.header, seeded, seed_kind, seed_step) {return refuse(.Corrupt)}
	if s := select_replay(w, plan, seed, req); s.reason != .None {return s}

	step, known := select_step(plan, req.step_id)
	if !known {return refuse(.Unknown_Step)}
	res, resolved := select_resolve(&w.fold, step)
	if resolved.reason != .None {
		resolved.disclosure = select_disclose(w, plan, req, resolved, seeded)
		return resolved
	}
	out.parent, out.revision, out.chain = req.parent, p.data.revision, p.data.chain
	out.parent_definition, out.parent_policy, out.parent_derived = p.header.identity.definition, p.header.identity.policy, seeded
	if seeded {
		depth, ancestry := select_ancestors(req, p, w.lineage)
		if ancestry.reason != .None {return ancestry}
		out.depth = depth
	}
	if s := select_materialize(w, out, &res); s.reason != .None {return s}

	// Recheck the pins, the head and the owner immediately before returning.
	if !session_read_final_check(&p.check) || !select_owner_ok(req, p.device, p.inode) {return select_store(.Ownership_Lost)}
	_, again, status := st.committed(p.root_fd, req.parent, session_read_final_check, &p.check)
	if status.reason != .None {return select_store(status.reason)}
	if again.revision != p.data.revision || again.digest != p.data.chain {return select_store(.Stale)}
	return {}
}

// The headless selection operation. On success the caller owns the returned
// Selection and must call selection_release. On any refusal the Selection is
// nil, the store is unchanged and no child exists.
rerun_select :: proc(req: Select_Request, a: mem.Allocator) -> (sel: ^Selection, status: Select_Status) {
	if req.parent == 0 || len(req.step_id) == 0 || len(req.step_id) > fr.MAX_PATH_BYTES || req.owner == nil {
		return nil, refuse(.Invalid)
	}
	w, werr := new(Select_Work, a)
	if werr != nil {return nil, refuse(.Memory)}
	defer {
		mem.zero_explicit(w, size_of(Select_Work))
		free(w, a)
	}
	out, oerr := new(Selection, a)
	if oerr != nil {return nil, refuse(.Memory)}
	status = select_run(w, out, req, a)
	if status.reason != .None {
		mem.zero_explicit(out, size_of(Selection))
		free(out, a)
		return nil, status
	}
	return out, {}
}
