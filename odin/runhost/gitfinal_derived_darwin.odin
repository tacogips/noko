#+build darwin
package runhost

// Derived child evidence for `noko workflow git-finalize`. Nothing here writes,
// dispatches or grants. The lineage is rebuilt from the parent through the
// read-only rerun selection and the child journal is replayed into private
// scratch, so the live child cursor and stamp stay untouched. A check that
// cannot complete leaves the observed value zero, which the pure decision
// refuses.

import fr "../flowrun"
import gf "../gitfinalize"
import rs "../runstate"
import st "../runstore"
import "core:mem"

// State of one finalization of a derived child. Inactive for ordinary runs.
@(private)
Gf_Derived :: struct {
	active:   bool,
	root:     string, // borrowed from the parsed arguments
	manifest: [LINEAGE_BYTES]u8, // the admitted child manifest
	lineage:  Lineage,
	expected: gf.Child_Evidence,
	observed: gf.Child_Evidence,
	approval: gf.Child_Approval,
}

@(private)
Gf_Rebuilt :: struct {
	pinned:  Pinned_Manifest,
	lineage: Lineage,
}

@(private)
Gf_Replay :: struct {
	seed:       Derived_Seed,
	ws_a, ws_b: rs.Workspace,
}

@(private)
gf_generation :: proc(t: rs.Terminal, digest: [32]u8) -> gf.Generation {
	k := t.decisive
	return gf.Generation{
		run_id = t.identity.run_id, revision = t.revision, definition = t.identity.definition, policy = t.identity.policy,
		digest = digest, ticket = {k.ticket.serial, k.ticket.step, k.ticket.wave, k.ticket.item}, attempt = k.attempt,
	}
}

@(private)
gf_rebuilt_new :: proc(s: ^Session) -> ^Gf_Rebuilt {
	w, err := new(Gf_Rebuilt, s.a)
	if err != nil {return nil}
	w.pinned.fd = -1
	return w
}

@(private)
gf_rebuilt_free :: proc(s: ^Session, w: ^Gf_Rebuilt) {
	derived_manifest_close(&w.pinned)
	mem.zero_explicit(w, size_of(Gf_Rebuilt))
	free(w, s.a)
}

// Read the pinned manifest file of the child into the work value.
@(private)
gf_manifest_read :: proc(s: ^Session, w: ^Gf_Rebuilt) -> bool {
	if derived_manifest_open(s.host_fd, s.device, &s.binding_bytes, &w.pinned) != .None {return false}
	return w.pinned.present
}

// Review the source of the child. The rerun selection confirms the parent head,
// its policy and pin, every derived ancestor and every carried origin. The
// manifest is then rebuilt from that selection and the child's sealed fields.
@(private)
gf_derived_source :: proc(s: ^Session, d: ^Gf_Derived) {
	d.observed.lineage, d.observed.parent, d.observed.parent_revision, d.observed.parent_chain = {}, 0, 0, {}
	d.approval.grant, d.approval.parent_grant = false, false
	w := gf_rebuilt_new(s)
	if w == nil {return}
	defer gf_rebuilt_free(s, w)
	if !gf_manifest_read(s, w) || w.pinned.bytes != d.manifest {return}
	l := &d.lineage
	// The manifest names the seed step. A wave child was selected by its worker.
	if int(l.step) >= s.plan.n_steps {return}
	step := l.step
	if l.kind == .Wave {
		route := fr.plan_route(s.plan, l.step, nil)
		if route.kind != .Fanout || int(route.worker) >= s.plan.n_steps {return}
		step = route.worker
	}
	sel, status := rerun_select(Select_Request{root = d.root, owner = &s.owner, token = s.token, parent = l.parent, step_id = fr.plan_step_id(s.plan, step)}, s.a)
	if status.reason != .None {return}
	defer selection_release(&sel, s.a)
	w.lineage = Lineage{
		child = l.child, definition = l.definition, boot = l.boot, grant = l.grant,
		limit = l.limit, start_ms = l.start_ms, deadline_ms = l.deadline_ms, stall_ms = l.stall_ms,
	}
	if !selection_lineage(sel, &w.lineage) {return}
	encoded, ok := lineage_encode(w.lineage)
	if !ok {return}
	parent, reason := session_read(d.root, l.parent)
	if reason != .None || parent.revision != sel.revision || parent.chain != sel.chain {return}
	header, _, fingerprint, decoded := decode_binding(parent.binding[:])
	if !decoded || header.limit != l.limit || header.deadline_ms != l.deadline_ms || header.stall_ms != l.stall_ms {return}
	d.observed.lineage = lineage_digest(encoded[:])
	d.observed.parent, d.observed.parent_revision, d.observed.parent_chain = w.lineage.parent, w.lineage.revision, w.lineage.chain
	// A plan without agents seals the no-grant fingerprint. An agent plan needs
	// the persisted rerun commitment equal to the verified source commitment.
	none := grant_fingerprint(false, {})
	d.approval.grant = fingerprint == l.grant && (s.plan.agents > 0) == (l.grant != none)
	d.approval.parent_grant = fingerprint != none
}

// Replay the child itself into private scratch at the selected generation, with
// every result artifact read again.
@(private)
gf_derived_child :: proc(s: ^Session, d: ^Gf_Derived, revision: u64, digest: [32]u8) {
	d.observed.generation = {}
	w, err := new(Gf_Replay, s.a)
	if err != nil {return}
	defer {
		mem.zero_explicit(w, size_of(Gf_Replay))
		free(w, s.a)
	}
	if derived_seed_reconstruct(&w.seed, s.root_fd, s.device, s.binding_bytes[:], d.manifest[:], s.plan) != .None {return}
	head, summary, status := st.committed_replay(s.root_fd, s.header, s.plan, revision, st.Digest(digest), result_reader, &s.result_ctx, &w.ws_a, &w.ws_b, nil, nil, &w.seed.seed)
	if status.reason != .None || head == nil {return}
	term, text, ok := rs.terminal_result(head)
	if !ok || term.cause != .Succeeded || term.uncertain_count != 0 || term.sink != ref_of(transmute([]u8)text) {return}
	d.observed.generation = gf_generation(term, summary.digest)
}

// First review of a derived child, under the owner and before child replay.
@(private)
gf_derived_admit :: proc(s: ^Session, d: ^Gf_Derived) -> gf.Reason {
	w := gf_rebuilt_new(s)
	if w == nil {return .Unknown}
	defer gf_rebuilt_free(s, w)
	if !gf_manifest_read(s, w) {return .Missing_Evidence}
	l, valid := lineage_decode(w.pinned.bytes[:])
	if !valid {return .Missing_Evidence}
	d.active = true
	d.manifest, d.lineage = w.pinned.bytes, l
	d.expected.lineage = lineage_digest(d.manifest[:])
	d.expected.parent, d.expected.parent_revision, d.expected.parent_chain = l.parent, l.revision, l.chain
	// The explicit --authorize-local-repo operand was parsed before this point.
	d.approval.repo = true
	d.approval.policy = s.qplan == nil && !s.has_pin
	if !d.approval.policy {return .Unsupported_Policy}
	gf_derived_source(s, d)
	return gf.derived_eligible(d.expected, d.observed, d.approval)
}

// Repeat every derived evidence check against the admitted generation.
@(private)
gf_derived_observe :: proc(s: ^Session, d: ^Gf_Derived, revision: u64, digest: [32]u8) {
	gf_derived_source(s, d)
	gf_derived_child(s, d, revision, digest)
}

// A changed source can also fail the child replay that reads its origins. Name
// the cause instead of that consequence. The request stays refused.
@(private)
gf_derived_cause :: proc(d: ^Gf_Derived, r: gf.Reason) -> gf.Reason {
	if r == .Identity && d.observed.lineage != d.expected.lineage {return .Lineage}
	return r
}
