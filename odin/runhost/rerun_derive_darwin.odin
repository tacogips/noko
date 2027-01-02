#+build darwin
package runhost

// Headless derive of a fresh checked rerun. One runstore owner is held from
// parent admission through publication and then drives the child, so the
// parent cannot change underneath and a racing creator of the same child ID
// fails at the owner or at the exclusive names. The child then runs through
// the normal coordinator. A new dispatch is the only source of a start right.
//
// Callable API
//   rerun_derive(req, platform, a, out, result) -> exit code
//     req     Derive_Request, borrowed for the call
//     out     the ordinary run Report of the child, or an error code
//     result  Derive_Outcome, filled with the checked lineage values
//   Exit codes follow exit_for_report. Usage is 2. A refusal is 1.
//
// An admission failure leaves both child names absent. After the names exist
// they are never removed. Use resume for a committed interrupted child.

import fr "../flowrun"
import re "../rerunevidence"
import rs "../runstate"
import st "../runstore"
import tr "../typedrun"
import "core:mem"

Derive_Request :: struct {
	root:      string,
	parent:    u64,
	child:     u64,
	step_id:   string,
	has_grant: bool,
	grant:     fr.Grant,
	// Destination budget of a typed rerun. Zero inherits the parent limit.
	max_steps: u32,
}

// Plain values only, no ownership. published is true once the initial image of
// the child is selected. An unknown commit leaves it false and sets the
// unknown fields of the Report. Deliveries are ordered by input slot.
Derive_Outcome :: struct {
	published:         bool,
	parent, child:     u64,
	revision:          u64,
	chain, definition: [32]u8,
	target:            re.Instance,
	kind:              rs.Seed_Kind,
	form:              Input_Form,
	step, count:       u32,
	n_deliveries:      int,
	deliveries:        [fr.MAX_ITEMS]re.Delivery,
	select:            Select_Status,
	limit:             u32, // sealed budget of the child
	// Set only by the checked selection branch. Zero shows nothing.
	disclosure:        re.Blocker,
}

@(private)
derive_request_ok :: proc(req: Derive_Request) -> bool {
	if !root_spelling_ok(req.root) || req.parent == 0 || req.child == 0 || req.parent == req.child ||
	   len(req.step_id) == 0 || len(req.step_id) > fr.MAX_PATH_BYTES || !no_nul(req.step_id) ||
	   req.max_steps > fr.MAX_BUDGET {
		return false
	}
	if req.has_grant {
		g := req.grant
		return fr.grant_valid(&g)
	}
	return true
}

@(private)
select_code :: proc "contextless" (r: Select_Reason) -> string {
	switch r {
	case .None: return "none"
	case .Invalid: return "rerun_invalid"
	case .Store: return "rerun_store"
	case .Memory: return "out_of_memory"
	case .Unsettled: return "rerun_unsettled"
	case .Uncertain_Work: return "rerun_uncertain_work"
	case .Unknown_Step: return "rerun_unknown_step"
	case .Unreached: return "rerun_unreached"
	case .Ambiguous: return "rerun_ambiguous"
	case .Blocked: return "rerun_blocked"
	case .Unsupported_Carry: return "rerun_unsupported_carry"
	case .Corrupt: return "rerun_corrupt"
	case .Depth: return "rerun_depth"
	case .Cycle: return "rerun_cycle"
	case .Evidence: return "rerun_evidence"
	}
	return "rerun_invalid"
}

@(private)
report_select :: proc(out: ^Report, status: Select_Status) {
	if status.reason == .Store {
		set_store_error(out, status.store, .Validate)
		return
	}
	report_error(out, select_code(status.reason))
}

// Allocate the execution pair after selection has released its replay pair.
@(private)
derive_provision :: proc(s: ^Session) -> bool {
	err: mem.Allocator_Error
	if s.ws_a, err = new(rs.Workspace, s.a); err != nil {return false}
	if s.ws_b, err = new(rs.Workspace, s.a); err != nil {return false}
	if s.input_copy, err = make([]u8, fr.MAX_JOINED_BYTES, s.a); err != nil {return false}
	return true
}

// The parent binding and source are immutable files of the admitted parent.
// They must be the very ones the selection admitted, and only plain or derived
// bindings carry a grant fingerprint that a child can inherit the shape of.
@(private)
derive_parent_read :: proc(s: ^Session, w: ^Derive_Work, sel: ^Selection) -> (header: rs.Header, fingerprint: [32]u8, info: Binding_Info, pin: Maybe([32]u8), reason: st.Reason) {
	hex := id_hex(sel.parent)
	name: [18]u8
	copy(name[:2], "h-")
	copy(name[2:], hex[:])
	fd: i32
	fd, reason = open_named_dir(s.root_fd, string(name[:]))
	if reason != .None {return}
	defer close_fd(fd)
	n: int
	if n, reason = read_private_file(fd, "binding", w.parent_binding[:], BINDING_BYTES, s.device); reason != .None {return}
	if n != BINDING_BYTES {return {}, {}, {}, nil, .Corrupt}
	// Plan_1 parents need their committed pin and derived parents their pinned
	// manifest, both through the shared verifier. Model and profile parents
	// carry a different commitment and are refused, never rebound.
	info, pin, reason = verify_binding_any(fd, s.device, &w.parent_binding)
	if reason != .None {return {}, {}, {}, nil, reason}
	if info.kind != .Ordinary {return {}, {}, {}, nil, .Unsupported}
	header, fingerprint = info.header, info.fingerprint
	if header.identity.run_id != sel.parent || header.identity.definition != sel.parent_definition ||
	   header.identity.policy != sel.parent_policy {
		return {}, {}, {}, nil, .Identity_Mismatch
	}
	if w.source_len, reason = read_private_file(fd, "source", w.source[:], 0, s.device); reason != .None {return}
	if sha256(w.source[:w.source_len]) != sel.parent_definition {return {}, {}, {}, nil, .Corrupt}
	return
}

// Seal the lineage of the child from the checked selection and the pinned
// parent budgets. The binding and manifest come out of the shared hook and the
// seed out of the one reconstruction helper, so nothing is trusted that the
// readers would not also accept.
@(private)
derive_seal :: proc(s: ^Session, w: ^Derive_Work, sel: ^Selection, parent: rs.Header, grant: [32]u8, now: u64, boot: [16]u8, req: Derive_Request) -> (header: rs.Header, ok: bool) {
	w.lineage = Lineage{
		child = req.child, definition = sel.parent_definition, boot = boot, grant = grant,
		limit = parent.limit, start_ms = now, deadline_ms = parent.deadline_ms, stall_ms = parent.stall_ms,
	}
	// The sealed lineage rechecks the chosen budget against the seeded base.
	if req.max_steps != 0 {w.lineage.limit = req.max_steps}
	if w.prefix != nil {w.lineage.prefix = w.prefix.witness}
	if !selection_lineage(sel, &w.lineage) {return {}, false}
	limit, admitted := tr.rerun_limit(req.max_steps, parent.limit, w.lineage.base_used)
	if !admitted || limit != w.lineage.limit {return {}, false}
	binding, manifest, built := derived_binding_build(w.lineage, s.rule)
	if !built {return {}, false}
	s.binding_bytes, w.manifest = binding, manifest
	sealed_header, valid := lineage_header(&w.lineage, w.manifest[:], s.rule)
	if !valid {return {}, false}
	if w.prefix != nil {
		if boot != w.prefix.hops[0].parent.info.boot {return {}, false}
		if !derived_seed_pure(&w.derived, &w.lineage, sealed_header, s.rule, lineage_digest(w.manifest[:]), s.plan) {
			return {}, false
		}
	} else if r := derived_seed_reconstruct(&w.derived, s.root_fd, s.device, s.binding_bytes[:], w.manifest[:], s.plan); r != .None {
		return {}, false
	}
	return sealed_header, true
}

@(private)
derive_fill :: proc(result: ^Derive_Outcome, sel: ^Selection, req: Derive_Request, definition: [32]u8) {
	result.parent, result.child, result.revision, result.chain = sel.parent, req.child, sel.revision, sel.chain
	result.definition, result.target, result.kind, result.form = definition, sel.target, sel.kind, sel.form
	result.step, result.count = sel.step, sel.count
	result.n_deliveries, _ = selection_deliveries(sel, req.child, result.deliveries[:])
}

// The headless derive operation. The exit code is the one the CLI returns.
rerun_derive :: proc(req: Derive_Request, platform: Platform, a: mem.Allocator, out: ^Report, result: ^Derive_Outcome) -> int {
	return rerun_derive_with(req, nil, platform, a, out, result)
}

// What a guarded call keeps to confirm its child after the owner is released.
// It stays zero, and so confirms nothing, without a terminal report.
@(private)
Derive_Final :: struct {
	manifest: [LINEAGE_BYTES]u8, // sealed lineage as written
	head:     st.Stamp, // head of the child after drive
	cause:    rs.Cause, // terminal the drive reported
}

// The same derive with a caller-pinned parent revision. The revision is
// compared with the selected head under the same owner, before child staging.
rerun_derive_fenced :: proc(req: Derive_Request, expected: Maybe(u64), platform: Platform, a: mem.Allocator, out: ^Report, result: ^Derive_Outcome) -> int {
	return rerun_derive_with(req, nil, platform, a, out, result, expected = expected)
}

// The one body of every derive entry. guard is the optional typed guard, see
// rerun_guard_darwin.odin, and expected the optional parent revision, where zero
// is a value. With both absent this is the CLI path. done is filled under the
// owner and only read after this returns.
@(private)
rerun_derive_with :: proc(req: Derive_Request, guard: ^Rerun_Guard, platform: Platform, a: mem.Allocator, out: ^Report, result: ^Derive_Outcome, done: ^Derive_Final = nil, expected: Maybe(u64) = nil) -> int {
	out^ = {}
	out.kind, out.verb, out.op = .None, "run", .Run
	if result == nil || !derive_request_ok(req) {
		report_error(out, "usage")
		return 2
	}
	result^ = {}
	s, serr := new(Session, a)
	if serr != nil || s == nil {
		report_error(out, "out_of_memory")
		return 1
	}
	s.a, s.platform, s.out = a, platform, out
	s.rguard = guard
	s.req = Request{op = .Run, verb = "run", root = req.root, run_id = req.child}
	s.root_fd, s.host_fd, s.lock_fd = -1, -1, -1
	s.clock_ctx = {platform = platform}
	s.result_ctx.host_fd = -1
	s.identity = {run_id = req.child}
	s.expected = expected
	if guard != nil {
		if prefix, supplied := guard.prefix.?; supplied {s.expected = prefix.revision}
	}
	released := false
	defer if !released {cleanup_session(s)}
	w, work_error := new(Derive_Work, a)
	defer if w != nil {
		prefix_release(&w.prefix, a)
		mem.zero_explicit(w, size_of(Derive_Work))
		free(w, a)
	}
	if work_error != .None || ((guard == nil || guard.prefix == nil) && !derive_provision(s)) {
		report_error(out, "out_of_memory")
		return 1
	}
	derive_run(s, w, req, result)
	if done != nil && result.published && out.kind == .View_Report && out.view.has_terminal {
		done.manifest, done.head, done.cause = w.manifest, s.stamp, out.view.terminal.cause
	}
	released = true
	if !cleanup_session(s) {out.cleanup_failed = true}
	return exit_for_report(out)
}

@(private)
derive_run :: proc(s: ^Session, w: ^Derive_Work, req: Derive_Request, result: ^Derive_Outcome) {
	out := s.out
	root_fd, device, inode, wreason := walk_root(req.root)
	if wreason != .None {
		set_store_error(out, wreason, .Acquire)
		return
	}
	s.root_fd, s.device, s.inode = root_fd, device, inode
	// A guarded call never creates owner.lock.
	if s.rguard != nil && !control_lock_exists(s) {
		set_store_error(out, .Missing, .Acquire)
		return
	}
	if s.platform.arm != nil {
		if !s.platform.arm(s.platform.ctx) {
			report_error(out, "io")
			return
		}
		s.armed = true
	}
	now, now_ok := now_of(s.platform)
	boot, boot_ok := boot_of(s.platform)
	if !now_ok || !boot_ok {
		report_error(out, "clock")
		return
	}
	s.boot = boot
	if ist := acquire_owner(s); ist.reason != .None {
		set_store_error(out, ist.reason, ist.phase)
		return
	}
	select_req := Select_Request{
		root = req.root, owner = &s.owner, token = s.token, parent = req.parent, step_id = req.step_id, max_steps = req.max_steps,
		// Only the CLI may show a blocker. A guarded caller gets no detail.
		disclose = s.rguard == nil, has_grant = req.has_grant, grant = req.grant,
	}
	sel: ^Selection
	status: Select_Status
	if s.rguard != nil && s.rguard.prefix != nil {
		sel, status = derive_prefix_select(s, w, select_req, req.child)
	} else {
		sel, status = rerun_select(select_req, s.a)
	}
	result.select = status
	result.disclosure = status.disclosure
	if status.reason != .None {
		report_select(out, status)
		return
	}
	defer selection_release(&sel, s.a)
	if library_route(.Rerun, {well_formed = true, expected = s.expected, observed = u64(sel.revision)}) == .Refuse {
		report_error(out, "stale_revision")
		return
	}
	rerun_race_binding(req.root, req.parent)
	parent, fingerprint, pinfo, ppin, preason := derive_parent_read(s, w, sel)
	if preason != .None {
		set_store_error(out, preason, .Validate)
		return
	}
	// The admitted handle is owned by the session, so projection, launch
	// preflight and cleanup_session all act on it with nothing leaked. A
	// question source is outside rerun and is denied.
	ad, qplan, acode := admit_or_question(w.source[:w.source_len], true, s.a, pinfo.version)
	if qplan != nil {
		question_release(&qplan)
		report_error(out, "denied")
		return
	}
	if acode != "" {
		report_error(out, acode)
		return
	}
	s.admitted = ad
	if plan_has_question(admitted_plan(&s.admitted)) {
		report_error(out, "denied")
		return
	}
	if s.admitted.revision != sel.parent_definition {
		report_error(out, "denied")
		return
	}
	if pr := check_admitted_pin(pinfo, ppin, &s.admitted); pr != .None {
		set_store_error(out, pr, .Validate)
		return
	}
	plan := admitted_plan(&s.admitted)
	s.plan = plan
	// A child takes its parent's rule, so a child of a legacy run stays locked.
	s.rule = pinfo.rule
	apply_access_rule(plan, s.rule)
	// The child never inherits a live capability. The supplied grant must
	// reproduce exactly the fingerprint the parent sealed.
	request_grant := grant_fingerprint(req.has_grant, req.grant)
	has_effective, effective := req.has_grant, req.grant
	if w.prefix != nil {
		if _, _, _, pure := rs.derived_pure_path(plan, sel.step); !pure {
			report_error(out, "denied")
			return
		}
		has_effective, effective = false, {}
	}
	grant := grant_fingerprint(has_effective, effective)
	if !rerun_grant_matches(plan, has_effective, effective, fingerprint) {
		report_error(out, "denied")
		return
	}
	s.has_grant, s.grant, s.binding_fp = has_effective, effective, grant
	if refuse_access(s, out, plan) {return}
	header, sealed := derive_seal(s, w, sel, parent, grant, now, boot, req)
	if !sealed {
		report_error(out, "internal_validate")
		return
	}
	s.header, s.identity = header, header.identity
	if w.prefix != nil && !derive_provision(s) {
		report_error(out, "out_of_memory")
		return
	}
	if !make_pool(s, now, header.deadline_ms) {
		report_error(out, "out_of_memory")
		return
	}
	if s.platform.signalled != nil && s.platform.signalled(s.platform.ctx) {
		report_error(out, "cancelled")
		return
	}
	if s.rguard != nil {
		s.rguard.observed = Rerun_Observed{
			parent = sel.parent, child = header.identity.run_id, revision = sel.revision,
			step = req.step_id, grant = request_grant, source_verified = true,
		}
	}
	if !publish_child(s, w, header, out) {return}
	derive_fill(result, sel, req, header.identity.definition)
	result.limit = header.limit
	result.published = true
	hit_barrier(s, .Before_Initial_Receipt)
	if reason := publish_receipt(s); reason != .None {
		set_store_error(out, reason, .Acknowledge)
		return
	}
	hit_barrier(s, .After_Create)
	drive(s, out)
}

// ---------------------------------------------------------------------------
// Reopen of a committed child
// ---------------------------------------------------------------------------

// The shared binding decision for a derived child at reopen or cancellation.
// The manifest is pinned and the hook checks it against the binding and the
// grant commitment the binding stores. Failure is the ordinary policy refusal.
@(private)
derived_reopen_check :: proc(host: i32, device: u64, binding: ^[BINDING_BYTES]u8) -> (Access_Rule, bool) {
	header, _, fingerprint, decoded := decode_binding(binding[:])
	if !decoded {return {}, false}
	pinned: Pinned_Manifest
	if derived_manifest_open(host, device, binding, &pinned) != .None {return {}, false}
	defer derived_manifest_close(&pinned)
	value, checked := derived_binding_check(binding[:], derived_manifest_slice(&pinned), header.identity.definition, fingerprint)
	return value.rule, checked && value.kind == .Derived
}

// The single reader entry for a stored binding. A derived binding (NOKODRV1)
// is accepted only through derived_reopen_check and is reported as a legacy
// ordinary binding without a plan pin, since a child carries its own identity
// policy. Everything else, including every plan binding, takes verify_binding
// with its pin. A forged magic never moves a binding between the two paths:
// verify_binding refuses NOKODRV1 and the hook refuses NOKOHST and NOKOPLN.
@(private)
verify_binding_any :: proc(host: i32, device: u64, binding: ^[BINDING_BYTES]u8) -> (info: Binding_Info, pin: Maybe([32]u8), r: st.Reason) {
	if !binding_is_derived(binding[:]) {
		return verify_binding(host, device, binding[:])
	}
	header, boot, fingerprint, decoded := decode_binding(binding[:])
	if !decoded {return {}, nil, .Corrupt}
	rule, checked := derived_reopen_check(host, device, binding)
	if !checked {return {}, nil, .Policy}
	return Binding_Info{header = header, boot = boot, fingerprint = fingerprint, kind = .Ordinary, version = .Legacy, rule = rule}, nil, .None
}

// Rebuild the head of a derived child through the same checked seed as
// creation. Changed or missing evidence fails closed with no ordinary entry
// fallback. The seed lives on the heap and is zeroed before release.
@(private)
derived_rebuild :: proc(s: ^Session, header: rs.Header, summary: st.Summary) -> (head: ^rs.Workspace, stamp: st.Stamp, status: st.Status) {
	seed, err := new(Derived_Seed, s.a)
	if err != nil {
		status.reason = .Limit
		return
	}
	defer {
		derived_seed_release(seed)
		free(seed, s.a)
	}
	pinned: Pinned_Manifest
	if status.reason = derived_manifest_open(s.host_fd, s.device, &s.binding_bytes, &pinned); status.reason != .None {return}
	defer derived_manifest_close(&pinned)
	lineage, valid := lineage_decode(pinned.bytes[:])
	if !valid {status.reason = .Bad_Result; return}
	if lineage.prefix.mode != .Invalid {
		value, bound := derived_binding_check(s.binding_bytes[:], pinned.bytes[:], header.identity.definition, lineage.grant)
		if !bound {status.reason = .Bad_Result; return}
		status.reason = derived_prefix_reconstruct(seed, s.root_fd, s.device, s.binding_bytes[:], pinned.bytes[:], s.plan,
			header, value, &lineage, &s.owner, s.token, s.a)
		if status.reason == .None && !derived_manifest_unchanged(s.host_fd, s.device, &pinned) {
			status.reason = .Stale
		}
	} else {
		status.reason = derived_seed_reconstruct(seed, s.root_fd, s.device, s.binding_bytes[:], derived_manifest_slice(&pinned), s.plan)
	}
	if status.reason != .None {return}
	return st.rebuild_derived(&s.owner, s.token, header, s.binding, seed.seed, summary.revision, summary.digest, result_reader, &s.result_ctx, s.ws_a, s.ws_b)
}
