#+build darwin
package runhost

import "base:runtime"
import "core:crypto/sha2"
import "core:mem"
import "core:sys/posix"
import fr "../flowrun"
import tr "../typedrun"
import re "../rerunevidence"
import rs "../runstate"
import st "../runstore"

// This observer only accepts consecutive issue, dispatch and successful
// closure triples. The independently replayed fold checks readiness, outputs
// and routes. An observer row is evidence only after those checks agree.
@(private)
Prefix_Stream :: struct {
	rows: [rs.DERIVED_PREFIX_MAX + 1]rs.Imported_Closure,
	count: int,
	failed: bool,
}

@(private)
prefix_observe :: proc(ctx: rawptr, revision: u64, digest: st.Digest, record: ^rs.Record) {
	p := (^Prefix_Stream)(ctx)
	if p == nil || p.failed || record == nil {return}
	if p.count >= len(p.rows) || record.revision != revision {
		p.failed = true
		return
	}
	row := &p.rows[p.count]
	#partial switch record.event.op {
	case .Reserve:
		if row.issue_revision != 0 || record.issued_count != 1 || record.closed_count != 0 {
			p.failed = true
			return
		}
		row.key, row.issue_revision = record.issued[0], revision
	case .Dispatch:
		if row.issue_revision == 0 || row.dispatch_revision != 0 || row.key != record.event.key ||
		   record.issued_count != 0 || record.closed_count != 0 || revision != row.issue_revision + 1 {
			p.failed = true
			return
		}
		row.dispatch_revision = revision
	case .Complete:
		close := record.closed[0]
		if row.dispatch_revision == 0 || row.key != record.event.key || revision != row.dispatch_revision + 1 ||
		   record.event.outcome != .Success || record.issued_count != 0 || record.closed_count != 1 ||
		   close.ticket != row.key.ticket || close.attempt != row.key.attempt || close.revision != revision ||
		   close.disposition != .Success || !record.has_route {
			p.failed = true
			return
		}
		row.close_revision, row.output = revision, close.output
		row.receiving_step = record.route.next
		p.count += 1
	case:
		p.failed = true
	}
}

@(private)
prefix_receipt_digest :: proc(raw: ^[RECEIPT_BYTES]u8) -> (digest: [32]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)string("noko.runhost.prefix-receipt.v2"))
	sha2.update(&ctx, raw[:])
	sha2.final(&ctx, digest[:])
	return
}

// Check the bounded pure rows against independent production replay. The
// caller supplies the currently pinned parent and already replayed fold.
// The final sink is checked too. Its closure binds selection but is excluded
// from the imported prefix. A derived source can only supply its local sink
// here. Its original rows need separate ancestry verification.
@(private)
prefix_stream_checked :: proc(w: ^Select_Work, p: ^Select_Parent, prior: ^Lineage, step: u32) -> (out: Prefix_Stream, status: Select_Status) {
	f := &w.fold
	path, count, text, pure := rs.derived_pure_path(f.plan, step)
	if !pure {return {}, refuse(.Unsupported_Carry)}
	if p.data.terminal.cause != .Succeeded || p.data.terminal.uncertain_count != 0 ||
	   p.header.monitored || p.header.commands || p.header.stall_ms != 0 ||
	   p.info.kind != .Ordinary || !rerun_grant_matches(f.plan, false, {}, p.info.fingerprint) {
		return {}, refuse(.Evidence)
	}
	want := ref_of(transmute([]u8)text)
	if p.data.terminal.sink != want {return {}, refuse(.Evidence)}
	first := 0
	if f.seeded {
		if prior == nil || prior.prefix.mode == .Invalid || f.seed_step != step || prior.input != want {
			return {}, refuse(.Evidence)
		}
		first = count
	}
	local_count := count + 1 - first
	if f.n_attempts != local_count || p.data.revision != 1 + 3*u64(local_count) ||
	   !re.prefix_budget(f.base_used, u32(local_count), p.data.terminal.used, p.header.limit,
	     fr.MAX_BUDGET, p.data.terminal.highest_attempt) {
		return {}, refuse(.Evidence)
	}
	rows: Prefix_Stream
	h, summary, observed := st.committed(p.root_fd, p.header.identity.run_id, prefix_read_final_check, &p.check, prefix_observe, &rows)
	if observed.reason != .None {return {}, select_store(observed.reason)}
	if !session_stream_matches(h, summary, p.header, p.data) || rows.failed || rows.count != local_count {
		return {}, refuse(.Evidence)
	}
	slots: [rs.DERIVED_PREFIX_MAX + 1]re.Instance
	verified: [rs.DERIVED_PREFIX_MAX + 1]re.Origin
	for i in 0 ..< local_count {
		index := first + i
		slot := step if index == count else path[index]
		serial, selected := find_ticket(f, slot)
		if selected.reason != .None {return {}, selected}
		fact := &f.tickets[serial]
		row := &rows.rows[i]
		source := Source{kind = .Seed if f.seeded else .Initial}
		if i > 0 {source = {kind = .Local, serial = serial - 1}}
		if serial != u32(i + 1) || fact.out != want || !fact.has_route || fact.src != source {
			return {}, refuse(.Evidence)
		}
		if index == count {
			if fact.route.kind != .Sink {return {}, refuse(.Evidence)}
		} else {
			next := step if index + 1 == count else path[index + 1]
			if fact.route.kind != .Local || fact.route.next != next || row.receiving_step != next {
				return {}, refuse(.Evidence)
			}
		}
		slots[i] = instance_of(fact)
		origin, found := select_origin(f, slots[i])
		if !found || origin.key != row.key || origin.ref != want || row.output != want {
			return {}, refuse(.Evidence)
		}
		row.head_revision, row.head_chain = p.data.revision, p.data.chain
		row.publisher = prefix_receipt_digest(&p.check.receipt_bytes)
	}
	n, decision := re.decide(f.attempts[:f.n_attempts], slots[:local_count], verified[:local_count])
	if !decision.ok || n != local_count {return {}, refuse(.Evidence)}
	return rows, {}
}

// Authority is established from the exact identity and admitted V1 source.
// Root slots may be absent for a new identity write, but must exist for reuse.
@(private)
prefix_identity_open :: proc(h: ^Prefix_Hop, identity: ^Identity_Record) -> st.Reason {
	p := &h.parent
	id := identity^
	name_len, id_len := int(id[8]), int(id[9 + tr.NAME_MAX])
	if name_len > tr.NAME_MAX || id_len > tr.NAME_MAX {return .Bad_Result}
	canonical: Identity_Record
	if !tr.record_encode(string(id[9:9 + name_len]), string(id[10 + tr.NAME_MAX:10 + tr.NAME_MAX + id_len]),
		p.header.identity.definition, &canonical) || canonical != id {
		return .Bad_Result
	}
	fd, reason := session_open_file(p.host, IDENTITY_NAME, p.device, canonical[:])
	if reason != .None {return reason}
	h.identity = fd
	if canonical != id {return .Bad_Result}
	by_name, by_id := identity_names(identity)
	names := [2][20]u8{by_name, by_id}
	for &name, i in names {
		slot, opened := session_open_file(p.root_fd, string(name[:]), p.device, canonical[:])
		if opened != .None {return opened}
		h.slots[i] = slot
		if canonical != id {return .Bad_Result}
	}
	return .None
}

@(private)
Prefix_Hop :: struct {
	parent: Select_Parent,
	source, identity, journal: i32,
	journal_size: u64,
	slots: [2]i32,
	lineage: Lineage,
}

@(private)
Prefix_Checked :: struct {
	hops: [re.MAX_DEPTH]Prefix_Hop,
	count: int,
	id: Identity_Record,
	witness: Prefix_Lineage,
	delivery: Origin_Ref,
	order: tr.Prefix_Order,
	step: u32,
	evidence: tr.Prefix_Evidence,
	verified: [re.MAX_SLOTS]re.Origin,
	n_verified: u32,
	invalidated: [fr.MAX_STEPS]bool,
	source: [fr.MAX_INPUT_BYTES]u8,
	source_len: int,
	literal: [fr.MAX_TEXT_BYTES]u8,
	literal_len: int,
}

// Owns all descriptors. Addresses within it remain stable from selection to
// the final fence. Callers release even when verification refuses.
@(private)
prefix_release :: proc(p: ^^Prefix_Checked, a: mem.Allocator) {
	if p == nil || p^ == nil {return}
	checked := p^
	for i in 0 ..< checked.count {
		hop := &checked.hops[i]
		for fd in ([5]i32{hop.source, hop.identity, hop.slots[0], hop.slots[1], hop.journal}) {
			if fd >= 0 {close_fd(fd)}
		}
		select_parent_close(&hop.parent)
	}
	mem.zero_explicit(checked, size_of(Prefix_Checked))
	free(checked, a)
	p^ = nil
}

@(private)
prefix_open_hop :: proc(checked: ^Prefix_Checked, req: Select_Request, read_only: bool, pinned_root: i32) -> st.Reason {
	if checked.count >= len(checked.hops) {return .Limit}
	hop := &checked.hops[checked.count]
	hop.source, hop.identity, hop.journal, hop.slots = -1, -1, -1, {-1, -1}
	checked.count += 1
	p := &hop.parent
	if reason := select_parent_open(p, req, read_only, pinned_root, 32); reason != .None {return reason}
	if p.data.terminal.cause != .Succeeded || p.check.contract != .V1 {return .Bad_Result}
	hop.journal = i32(sys_openat(posix.FD(p.run), "journal", {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if hop.journal < 0 {return .Missing}
	_, _, _, journal_size, _, _, journal_valid := fd_meta(hop.journal)
	revision := p.data.revision
	if p.check.manifest.present {
		if revision != 4 {return .Bad_Result}
	} else if revision < 7 || revision > 13 || (revision - 1) % 3 != 0 {
		return .Bad_Result
	}
	local := u32((revision - 1) / 3)
	if !re.prefix_budget(0, local, p.data.terminal.used, p.header.limit,
	   fr.MAX_BUDGET, p.data.terminal.highest_attempt) {return .Bad_Result}
	expected_bytes, sized := st.image_size(revision)
	if !sized || journal_size != expected_bytes || !journal_valid || !file_binding_size_ok(p.run, "journal", hop.journal, p.device, journal_size) {return .Bad_Result}
	hop.journal_size = journal_size
	if r := prefix_identity_open(hop, &checked.id); r != .None {return r}
	if p.check.manifest.present {
		lineage, valid := lineage_decode(p.check.manifest.bytes[:])
		if !valid || lineage.prefix.mode == .Invalid {return .Bad_Result}
		hop.lineage = lineage
	}
	fd := i32(sys_openat(posix.FD(p.host), "source", {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return .Missing}
	hop.source = fd
	_, _, _, source_size, _, _, sized_source := fd_meta(fd)
	if !sized_source || source_size == 0 || source_size > fr.MAX_INPUT_BYTES ||
	   !file_binding_size_ok(p.host, "source", fd, p.device, source_size) {
		return .Bad_Result
	}
	if checked.count == 1 {
		checked.source_len = int(source_size)
		n, read_ok := read_exact_fd(fd, checked.source[:checked.source_len])
		if !read_ok || n != checked.source_len || sha256(checked.source[:n]) != p.header.identity.definition {
			return .Bad_Result
		}
	} else if source_size != u64(checked.source_len) {
		return .Bad_Result
	}

	return .None
}

@(private)
prefix_chain_add :: proc(previous: [32]u8, p: ^Select_Parent, target: rs.Imported_Closure) -> (digest: [32]u8) {
	// Fixed-width parts delimit the full selected binding (including policy,
	// limits, grant and boot) and full receipt. The target is always local.
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	prefix_hash_field(&ctx, transmute([]u8)string("noko.runhost.prefix-ancestor.v2"))
	prior := previous
	prefix_hash_field(&ctx, prior[:])
	prefix_hash_field(&ctx, p.check.binding_bytes[:])
	prefix_hash_field(&ctx, p.check.receipt_bytes[:])
	buf: [LINEAGE_KEY_BYTES + 16]u8
	c := Lin_Cursor{buf = buf[:], ok = true}
	lin_put_key(&c, target.key)
	lin_put(&c, target.dispatch_revision, 8)
	lin_put(&c, target.close_revision, 8)
	prefix_hash_field(&ctx, buf[:])
	sha2.final(&ctx, digest[:])
	return
}

// Check the complete chain from the plain root to the requested source.
// The root's rows are measured once. Each descendant must commit precisely
// those rows, in order, for a preserving import at the same cut.
@(private)
prefix_verify_hops :: proc(c: ^Prefix_Checked, w: ^Select_Work, req: Select_Request, a: mem.Allocator) -> Select_Status {
	// The root may carry an instance pin even though its execution grammar
	// and journal are V1. Recompile with the ordinary admission path.
	root_info := c.hops[c.count - 1].parent.info
	ad, question, code := admit_or_question(c.source[:c.source_len], false, a, root_info.version)
	if question != nil {
		question_release(&question)
		return refuse(.Unsupported_Carry)
	}
	if code != "" {return refuse(.Memory if code == "out_of_memory" else .Unsupported_Carry)}
	defer admitted_release(&ad)
	plan := admitted_plan(&ad)
	if fr.plan_versioned(plan) {return refuse(.Unsupported_Carry)}
	step, known := select_step(plan, req.step_id)
	if !known {return refuse(.Unknown_Step)}
	path, count, text, pure := rs.derived_pure_path(plan, step)
	if !pure {return refuse(.Unsupported_Carry)}
	overlay, fresh_overlay: [32]u8
	identity := sha256(c.id[:])
	root := c.hops[c.count - 1].parent.header.identity.run_id
	family_root := root
	ancestor: [32]u8
	history: [rs.DERIVED_PREFIX_MAX]rs.Imported_Closure
	for i := c.count - 1; i >= 0; i -= 1 {
		hop := &c.hops[i]
		p := &hop.parent
		pin: Maybe([32]u8)
		if p.check.has_pin {pin = p.check.pin_bytes}
		if ad.revision != p.header.identity.definition || check_admitted_pin(p.info, pin, &ad) != .None {
			return refuse(.Evidence)
		}
		apply_access_rule(plan, p.value.rule if p.check.manifest.present else p.info.rule)
		is_root := i == c.count - 1
		seed: ^rs.Seed
		if !is_root {
			l := &hop.lineage
			parent := &c.hops[i + 1].parent
			prior := &l.prefix
			want := Prefix_Lineage{
				mode = .Preserve, count = u8(count), rows = history, family_parent = l.parent,
				family_root = family_root, recovery_root = root, source_policy = parent.header.identity.policy,
				identity = identity, ancestors = ancestor, overlay = overlay,
			}
			if prior.mode == .Preserve && c.hops[i + 1].lineage.prefix.mode == .Fresh {return refuse(.Evidence)}
			if prior.mode == .Fresh {
				want.mode, want.count, want.rows = .Fresh, 0, {}
				want.overlay = fresh_overlay
				want.family_parent = c.hops[i + 1].lineage.prefix.family_parent
				want.family_root = l.child if want.family_parent == 0 else c.hops[i + 1].lineage.prefix.family_root
			}
			if prior^ != want || l.origins[0].key != history[count - 1].key ||
			   l.input != history[count - 1].output ||
			   l.parent != parent.header.identity.run_id || l.revision != parent.data.revision ||
			   l.chain != parent.data.chain || l.step != step || l.boot != parent.info.boot ||
			   l.limit > parent.header.limit || l.deadline_ms != parent.header.deadline_ms ||
			   l.stall_ms != parent.header.stall_ms || l.start_ms < parent.header.start_ms ||
			   p.value.rule != (parent.value.rule if parent.check.manifest.present else parent.info.rule) ||
			   !derived_seed_pure(&w.derived, l, p.header, p.value.rule, p.value.manifest, plan) {
				return refuse(.Evidence)
			}
			family_root = prior.family_root
			seed = &w.derived.seed
		}
		if !select_fold_init(&w.fold, plan, p.header, !is_root, .Ready, step) {return refuse(.Evidence)}
		w.trace = {}
		hop_req := req
		hop_req.parent = p.header.identity.run_id
		if status := select_replay(w, plan, seed, hop_req, p); status.reason != .None {return status}
		rows, status := prefix_stream_checked(w, p, &hop.lineage, step)
		if status.reason != .None {return status}
		if is_root {
			producer_slots: [rs.DERIVED_PREFIX_MAX]re.Instance
			for j in 0 ..< count {producer_slots[j] = {path[j], 0, 0}}
			n, decision := re.decide(w.fold.attempts[:w.fold.n_attempts], producer_slots[:count], c.verified[:])
			if !decision.ok || n != count {return refuse(.Evidence)}
			c.n_verified = u32(n)
			mark_invalidated(&w.fold, step, &c.invalidated)
			copy(history[:count], rows.rows[:count])
			overlay = prefix_projection(&c.id, history[:count])
			fresh_overlay = prefix_suffix_projection(&c.id, history[:count])
		}
		ancestor = prefix_chain_add(ancestor, p, rows.rows[rows.count - 1])
	}
	c.witness = {
		mode = .Preserve, count = u8(count), rows = history,
		family_parent = req.parent, family_root = family_root, recovery_root = root,
		source_policy = c.hops[0].parent.header.identity.policy, identity = identity,
		ancestors = ancestor, overlay = overlay,
	}
	c.order = {count = u8(count), steps = path}
	c.step = step
	c.literal_len = copy(c.literal[:], text)
	c.delivery = {key = history[count - 1].key, ref = history[count - 1].output}
	return {}
}

// The root was already pinned by the caller. Every child lookup is relative
// to that descriptor. A writer also checks the original owner binding.
@(private)
prefix_read_final_check :: proc "contextless" (ctx: rawptr) -> bool {
	context = runtime.default_context()
	c := (^Session_Read_Check)(ctx)
	if c == nil {return false}
	binding: [BINDING_BYTES]u8
	receipt: [RECEIPT_BYTES]u8
	return host_dir_ok(c.root, c.host, c.host_name, c.device) &&
		prefix_file_unchanged(c.host, "binding", c.binding, c.device, c.binding_bytes[:], binding[:]) &&
		prefix_file_unchanged(c.host, "receipt", c.receipt, c.device, c.receipt_bytes[:], receipt[:]) &&
		(!c.has_pin || instance_pin_final_ok(c.host, c.pin_fd, c.device, c.pin_bytes)) &&
		derived_manifest_unchanged(c.host, c.device, &c.manifest)
}

@(private)
prefix_file_unchanged :: proc(dir: i32, name: string, pinned: i32, device: u64, expected, scratch: []u8) -> bool {
	fd, reason := session_open_file(dir, name, device, scratch)
	if reason != .None {return false}
	defer close_fd(fd)
	return string(scratch) == string(expected) && file_binding_size_ok(dir, name, pinned, device, u64(len(expected)))
}

// The only successful fence is an exact recheck of every pin and selected
// journal. Scratch is provisioned before publication, with no late allocation.
@(private)
prefix_unchanged :: proc(c: ^Prefix_Checked, req: Select_Request, scratch: []u8, read_only := false) -> bool {
	if c == nil || c.count < 1 || c.count > len(c.hops) ||
	   c.source_len < 1 || c.source_len > len(c.source) || len(scratch) < c.source_len ||
	   (!read_only && st.owner_bound(req.owner, req.token) != .None) {
		return false
	}
	by_name, by_id := identity_names(&c.id)
	for i in 0 ..< c.count {
		hop := &c.hops[i]
		p := &hop.parent
		if (!read_only && !select_owner_ok(req, p.device, p.inode)) || !prefix_read_final_check(&p.check) ||
		   select_staging_clean(p.host, p.run, 32) != .None {
			return false
		}
		name, named := st.run_directory_name(p.header.identity.run_id)
		if !named || !host_dir_ok(p.root_fd, p.run, string(name[:]), p.device) ||
		   !file_binding_size_ok(p.run, "journal", hop.journal, p.device, hop.journal_size) ||
		   !prefix_file_unchanged(p.host, "source", hop.source, p.device, c.source[:c.source_len], scratch[:c.source_len]) {
			return false
		}
		id: Identity_Record
		if !prefix_file_unchanged(p.host, IDENTITY_NAME, hop.identity, p.device, c.id[:], id[:]) {return false}
		names := [2][20]u8{by_name, by_id}
		for &slot, j in names {
			if !prefix_file_unchanged(p.root_fd, string(slot[:]), hop.slots[j], p.device, c.id[:], id[:]) {return false}
		}
		header, summary, status := st.committed(p.root_fd, p.header.identity.run_id, prefix_read_final_check, &p.check)
		if status.reason != .None || !session_stream_matches(header, summary, p.header, p.data) ||
		   !file_binding_size_ok(p.run, "journal", hop.journal, p.device, hop.journal_size) {return false}
	}
	return read_only || st.owner_bound(req.owner, req.token) == .None
}

@(private)
prefix_verify :: proc(req: Select_Request, id: ^Identity_Record, revision, root: u64, a: mem.Allocator,
                     read_only := false, pinned_root: i32 = -1) -> (^Prefix_Checked, Select_Status) {
	if id == nil || revision == 0 || root == 0 {return nil, refuse(.Invalid)}
	c, err := new(Prefix_Checked, a)
	if err != .None {return nil, refuse(.Memory)}
	keep := false
	defer if !keep {prefix_release(&c, a)}
	c.id = id^
	next := req
	for {
		for i in 0 ..< c.count {
			if c.hops[i].parent.header.identity.run_id == next.parent {return nil, refuse(.Cycle)}
		}
		if c.count == len(c.hops) {return nil, refuse(.Depth)}
		if reason := prefix_open_hop(c, next, read_only, pinned_root); reason != .None {return nil, select_store(reason)}
		hop := &c.hops[c.count - 1]
		if !hop.parent.check.manifest.present {break}
		next.parent = hop.lineage.parent
	}
	if c.hops[0].parent.data.revision != revision || next.parent != root {return nil, select_store(.Stale)}
	if _, budget_ok := tr.rerun_limit(req.max_steps, c.hops[0].parent.header.limit, 0); !budget_ok {
		return nil, select_store(.Limit)
	}
	w, work_error := new(Select_Work, a)
	if work_error != .None {return nil, refuse(.Memory)}
	defer {
		mem.zero_explicit(w, size_of(Select_Work))
		free(w, a)
	}
	if !prefix_unchanged(c, req, w.recheck[:], read_only) {return nil, select_store(.Stale)}
	if status := prefix_verify_hops(c, w, req, a); status.reason != .None {return nil, status}
	if !prefix_unchanged(c, req, w.recheck[:], read_only) {return nil, select_store(.Stale)}
	c.evidence = {
		state = .Measured, identity = c.hops[0].identity >= 0, linear = c.order.count > 0,
		attempts = c.n_verified == u32(c.order.count), receipts = c.hops[0].parent.receipt >= 0,
		results = c.literal_len > 0, provenance = !zero_digest(c.witness.overlay),
		revision = c.hops[0].parent.data.revision == revision,
		owner = !read_only && st.owner_bound(req.owner, req.token) == .None,
		atomic_import = !read_only && req.owner != nil && req.owner.root_fd >= 0,
	}
	keep = true
	return c, {}
}

@(private)
derive_prefix_select :: proc(s: ^Session, w: ^Derive_Work, req: Select_Request, child: u64) -> (^Selection, Select_Status) {
	g := s.rguard
	if g == nil {return nil, refuse(.Invalid)}
	intent, ok := g.prefix.?
	if !ok || intent.live == nil || !intent.live(g.admit_ctx) || !req.has_grant ||
	   intent.facts.has_local_max != (req.max_steps != 0) ||
	   grant_fingerprint(req.has_grant, req.grant) != intent.request_grant {
		return nil, refuse(.Evidence)
	}
	checked, status := prefix_verify(req, g.identity, intent.revision, intent.recovery_root, s.a, pinned_root = s.root_fd)
	if status.reason != .None {return nil, status}
	w.prefix, w.prefix_req = checked, req
	if !tr.prefix_verified(checked.evidence) ||
	   (intent.facts.preserve && checked.hops[0].lineage.prefix.mode == .Fresh) {return nil, refuse(.Evidence)}
	decision := tr.decide_rerun_with_prefix(intent.facts, checked.evidence)
	if decision.refusal != .None || decision.needs_owner || decision.mode == .Invalid {return nil, refuse(.Evidence)}
	w.prefix_decision = decision
	p := &checked.hops[0].parent
	if decision.mode == .Fresh {
		l := &checked.hops[0].lineage
		checked.witness.overlay = prefix_suffix_projection(&checked.id, checked.witness.rows[:checked.witness.count])
		checked.witness.mode, checked.witness.count, checked.witness.rows = .Fresh, 0, {}
		checked.witness.family_parent = l.prefix.family_parent
		checked.witness.family_root = child if l.prefix.family_parent == 0 else l.prefix.family_root
	}
	sel, err := new(Selection, s.a)
	if err != .None {return nil, refuse(.Memory)}
	sel.parent, sel.revision, sel.chain = req.parent, p.data.revision, p.data.chain
	sel.parent_definition, sel.parent_policy = p.header.identity.definition, p.header.identity.policy
	sel.parent_derived = p.check.manifest.present
	sel.depth = u32(checked.count - 1)
	sel.target = {checked.step, 0, 0}
	sel.step, sel.kind, sel.form, sel.count = checked.step, .Ready, .Single, 1
	o := checked.delivery
	sel.origins[0] = o
	sel.carry[0] = checked.verified[checked.n_verified - 1]
	sel.carry[0].slot = 0
	sel.verified, sel.n_verified, sel.invalidated = checked.verified, checked.n_verified, checked.invalidated
	sel.imported = decision.mode == .Preserve
	// Preserve the checked output bytes across the second admission of the
	// definition in derive_run. Future publications recheck the source pin.
	sel.input_len = copy(sel.input[:], checked.literal[:checked.literal_len])
	return sel, {}
}

// Read-only nomination. This never takes the owner or returns Measured
// evidence. The same identity, plan, source and journal must be checked again
// by the owner, irrespective of the result of this screen.
rerun_prefix_candidate :: proc(req: Derive_Request, id: ^Identity_Record, a: mem.Allocator) -> bool {
	if id == nil || !derive_request_ok(req) || !identity_matches(req.root, req.parent, id) {return false}
	p: Select_Parent
	defer select_parent_close(&p)
	select_req := Select_Request{root = req.root, parent = req.parent, step_id = req.step_id}
	if select_parent_open(&p, select_req, read_only = true, max_entries = 32) != .None {return false}
	header := p.header
	if p.data.terminal.cause != .Succeeded || p.check.contract != .V1 || p.info.kind != .Ordinary ||
	   header.monitored || header.commands || header.stall_ms != 0 ||
	   p.info.fingerprint != grant_fingerprint(false, {}) {
		return false
	}
	name, named := st.run_directory_name(req.parent)
	journal_size, sized := st.image_size(p.data.revision)
	if !named || !sized || p.data.revision > 13 || !host_dir_ok(p.root_fd, p.run, string(name[:]), p.device) {
		return false
	}
	journal := i32(sys_openat(posix.FD(p.run), "journal", {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if journal < 0 {return false}
	defer close_fd(journal)
	if !file_binding_size_ok(p.run, "journal", journal, p.device, journal_size) {return false}
	bytes, err := make([]u8, fr.MAX_INPUT_BYTES, a)
	if err != .None {return false}
	defer delete(bytes, a)
	n, read := read_private_file(p.host, "source", bytes, 0, p.device)
	if read != .None || sha256(bytes[:n]) != header.identity.definition {return false}
	if p.check.manifest.present {
		l, valid := lineage_decode(p.check.manifest.bytes[:])
		if !valid || l.prefix.mode == .Invalid {return false}
	}
	plan, code := fr.plan_compile(bytes[:n], a)
	if code != .None || plan == nil {return false}
	defer fr.plan_release(&plan)
	step, known := select_step(plan, req.step_id)
	if !known {return false}
	_, _, _, pure := rs.derived_pure_path(plan, step)
	return pure
}
