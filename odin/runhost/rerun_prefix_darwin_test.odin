#+test
#+build darwin
package runhost

import "core:mem"
import "core:sys/posix"
import "core:testing"
import fr "../flowrun"
import rs "../runstate"
import st "../runstore"
import tr "../typedrun"

@(private)
PREFIX_TEST_SOURCE :: `{"format":"noko-local-v1","id":"prefix","entryStepId":"start",
"nodes":[{"id":"literal","kind":"literal","text":"go"},{"id":"copy","kind":"pass"}],
"steps":[{"id":"start","nodeId":"literal"},{"id":"middle","nodeId":"copy"},{"id":"end","nodeId":"copy"}],
"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"middle"}},
{"fromStepId":"middle","target":{"kind":"local","toStepId":"end"}}]}`

@(private)
prefix_test_open :: proc(t: ^testing.T, h: ^Hist, tmp: ^[posix.PATH_MAX + 1]u8, id: ^Identity_Record) -> bool {
	h.root_fd, h.host = -1, -1
	h.root = fixture_store(t, tmp, "/rh-prefix-XXXXXX")
	reason: st.Reason
	h.root_fd, h.device, h.inode, reason = walk_root(h.root)
	if !testing.expect_value(t, reason, st.Reason.None) {return false}
	status: st.Status
	h.token, status = st.acquire(&h.owner, h.root_fd, h.device, h.inode)
	if !testing.expect_value(t, status.reason, st.Reason.None) {return false}
	name: [18]u8
	copy(name[:2], "h-")
	hex := id_hex(SELECT_PARENT)
	copy(name[2:], hex[:])
	h.host, reason = make_host_dir(h.root_fd, string(name[:]))
	if !testing.expect_value(t, reason, st.Reason.None) {return false}
	source := transmute([]u8)string(PREFIX_TEST_SOURCE)
	fp, boot := grant_fingerprint(false, {}), arr16(1)
	h.header = {
		identity = {run_id = SELECT_PARENT, definition = sha256(source), policy = policy_digest(fp, boot, 5, 1000, 100000, 0)},
		limit = 5, start_ms = 1000, deadline_ms = 100000,
	}
	built: bool
	h.binding_bytes, built = build_binding(h.header, boot, fp)
	if !testing.expect(t, built && tr.record_encode("prefix", "prefix-1", h.header.identity.definition, id)) {return false}
	if !testing.expect_value(t, write_immutable(h.host, "source", source, h.device), st.Reason.None) {return false}
	if !testing.expect_value(t, write_immutable(h.host, "binding", h.binding_bytes[:], h.device), st.Reason.None) {return false}
	if !testing.expect(t, identity_write(h.root_fd, h.host, h.device, id)) {return false}
	code: fr.Code
	h.plan, code = fr.plan_compile(source, context.allocator)
	if !testing.expect_value(t, code, fr.Code.None) {return false}
	err: mem.Allocator_Error
	h.head, err = new(rs.Workspace)
	if !testing.expect_value(t, err, mem.Allocator_Error.None) {return false}
	h.scratch, err = new(rs.Workspace)
	if !testing.expect_value(t, err, mem.Allocator_Error.None) {return false}
	h.binding = {plan = h.plan, identity = h.header.identity}
	created: st.Commit_Result
	created, h.stamp = st.create(&h.owner, h.token, h.header, h.binding, h.head)
	h.ctx = {host_fd = h.host, device = h.device, identity = h.header.identity}
	h.clock = 1001
	return testing.expect_value(t, created.status.reason, st.Reason.None)
}

@(test)
prefix_owner_measures_real_committed_closures_and_canonical_manifest :: proc(t: ^testing.T) {
	tmp: [posix.PATH_MAX + 1]u8
	h: Hist
	id: Identity_Record
	defer hist_close(&h)
	if !prefix_test_open(t, &h, &tmp, &id) || !hist_run(t, &h, -1) {return}
	req := Select_Request{root = h.root, owner = &h.owner, token = h.token, parent = SELECT_PARENT, step_id = "end"}
	candidate := Derive_Request{root = h.root, parent = SELECT_PARENT, child = SELECT_PARENT + 1, step_id = "end"}
	testing.expect(t, rerun_prefix_candidate(candidate, &id, context.allocator))
	testing.expect(t, !rerun_prefix_candidate(candidate, nil, context.allocator))
	testing.expect(t, rerun_prefix_candidate(candidate, &id, context.allocator) &&
		tr.decide_rerun({workflow_equal = true, session_equal = true, step_equal = true, preserve = true}) == .Unsupported)
	checked, status := prefix_verify(req, &id, h.stamp.revision, SELECT_PARENT, context.allocator)
	defer prefix_release(&checked, context.allocator)
	if !testing.expect_value(t, status.reason, Select_Reason.None) || checked == nil {return}
	want := ref_of(transmute([]u8)string("go"))
	start, middle, end := hist_step(&h, "start"), hist_step(&h, "middle"), hist_step(&h, "end")
	rows := checked.witness.rows
	testing.expect(t, checked.witness.count == 2 && rows[0].output == want && rows[1].output == want)
	testing.expect(t, rows[0].key.ticket.step == start && rows[0].receiving_step == middle &&
		rows[1].key.ticket.step == middle && rows[1].receiving_step == end)
	testing.expect(t, rows[0].issue_revision == 2 && rows[0].dispatch_revision == 3 && rows[0].close_revision == 4 &&
		rows[1].issue_revision == 5 && rows[1].dispatch_revision == 6 && rows[1].close_revision == 7)
	testing.expect(t, rows[0].head_revision == 10 && rows[1].head_chain == h.stamp.digest)
	scratch, err := make([]u8, checked.source_len)
	if !testing.expect_value(t, err, mem.Allocator_Error.None) {return}
	defer delete(scratch)
	testing.expect(t, prefix_unchanged(checked, req, scratch))
	bad_token := req
	bad_token.token = 0
	testing.expect(t, !prefix_unchanged(checked, bad_token, scratch))

	l := Lineage{
		child = SELECT_PARENT + 1, parent = SELECT_PARENT, revision = h.stamp.revision, chain = h.stamp.digest,
		parent_definition = h.header.identity.definition, definition = h.header.identity.definition,
		boot = arr16(1), grant = grant_fingerprint(false, {}), limit = 5, start_ms = 1001, deadline_ms = 100000,
		kind = .Ready, form = .Single, step = end, count = 1, prefix = checked.witness,
	}
	l.origins[0] = checked.delivery
	if !testing.expect(t, lineage_seal(&l, transmute([]u8)string("go"))) {return}
	_, encoded, built := derived_binding_build(l)
	if !testing.expect(t, built && string(encoded[:8]) == LINEAGE_MAGIC_V2) {return}
	read, valid := lineage_decode(encoded[:])
	testing.expect(t, valid && read == l)
	tail := LINEAGE_BYTES - 33
	encoded[tail] = 1
	digest := sha256(encoded[:LINEAGE_BYTES - 32])
	copy(encoded[LINEAGE_BYTES - 32:], digest[:])
	_, valid = lineage_decode(encoded[:])
	testing.expect(t, !valid)

	stale, refused := prefix_verify(req, &id, h.stamp.revision - 1, SELECT_PARENT, context.allocator)
	defer prefix_release(&stale, context.allocator)
	testing.expect(t, stale == nil && refused.store == .Stale)
}

@(private)
prefix_test_admit :: proc(ctx: rawptr, observed: Rerun_Observed) -> bool {
	return observed.source_verified && observed.child_free
}

@(private)
Prefix_Test_Authority :: struct {
	probes, expire_after: int,
}

@(private)
prefix_test_live :: proc(ctx: rawptr) -> bool {
	a := (^Prefix_Test_Authority)(ctx)
	a.probes += 1
	return a.expire_after == 0 || a.probes <= a.expire_after
}

@(test)
prefix_guard_publishes_one_local_suffix_and_fences_expired_authority :: proc(t: ^testing.T) {
	tmp: [posix.PATH_MAX + 1]u8
	h: Hist
	id: Identity_Record
	defer hist_close(&h)
	if !prefix_test_open(t, &h, &tmp, &id) || !hist_run(t, &h, -1) {return}
	parent_stamp := h.stamp
	if !testing.expect_value(t, st.close(&h.owner, h.token).reason, st.Reason.None) {return}
	req := Derive_Request{
		root = h.root, parent = SELECT_PARENT, child = SELECT_PARENT + 1, step_id = "end",
		has_grant = true, grant = {executable = "/bin/false", working_dir = h.root, home = h.root},
	}
	authority: Prefix_Test_Authority
	intent := Rerun_Prefix_Request{
		facts = {workflow_equal = true, session_equal = true, step_equal = true, preserve = true},
		revision = parent_stamp.revision, recovery_root = SELECT_PARENT,
		request_grant = grant_fingerprint(req.has_grant, req.grant), live = prefix_test_live,
	}
	guard := Rerun_Guard{admit = prefix_test_admit, admit_ctx = &authority, identity = &id, prefix = intent}
	c: Derive_Ctx
	out: Report
	result: Derive_Outcome
	done: Derive_Final
	changed_grant := req
	changed_grant.grant.home = "/tmp"
	code := rerun_derive_with(changed_grant, &guard, derive_platform(&c), context.allocator, &out, &result, &done)
	testing.expect(t, code != 0 && !result.published && guard.admissions == 0 &&
		derive_names_absent(t, h.root, req.child), "changing the authorized fixture grant creates no child")
	beyond_budget := req
	beyond_budget.max_steps = 6
	oversize_intent := intent
	oversize_intent.facts.has_local_max, oversize_intent.facts.has_max_steps, oversize_intent.facts.max_equal = true, true, true
	guard.prefix = oversize_intent
	code = rerun_derive_with(beyond_budget, &guard, derive_platform(&c), context.allocator, &out, &result, &done)
	testing.expect(t, code != 0 && !result.published && guard.admissions == 0 &&
		derive_names_absent(t, h.root, req.child), "parent budget cannot be expanded")
	guard.prefix = intent
	code = rerun_derive_with(req, &guard, derive_platform(&c), context.allocator, &out, &result, &done)
	if !testing.expectf(t, code == 0 && result.published, "prefix derive failed: %v", report_code(&out)) {return}
	finished, reason := session_read(h.root, req.child)
	if !testing.expect_value(t, reason, st.Reason.None) {return}
	l, valid := lineage_decode(done.manifest[:])
	testing.expect(t, valid && l.prefix.mode == .Preserve && l.prefix.count == 2 &&
		l.prefix.family_parent == SELECT_PARENT && l.prefix.family_root == SELECT_PARENT &&
		l.prefix.recovery_root == SELECT_PARENT)
	testing.expect(t, finished.terminal.used == 1 && finished.revision == 4 &&
		finished.terminal.sink == ref_of(transmute([]u8)string("go")))
	testing.expect(t, guard.admissions == 1)
	sealed_output, exported := root_result_stage(h.root, req.child, context.allocator)
	defer wipe_staged(&sealed_output, context.allocator)
	testing.expect(t, exported == .None && sealed_output.evidence.final_ok &&
		string(sealed_output.data) == "go")

	// Rebuild from the child manifest in a new owner session with an absent
	// execution grant. No prefix receipt is minted and the head stays put.
	resume := Request{op = .Resume, verb = "resume", root = h.root, run_id = req.child}
	reopened: Report
	testing.expect_value(t, execute(resume, derive_platform(&c), context.allocator, &reopened), 0)
	again, r := session_read(h.root, req.child)
	testing.expect(t, r == .None && again == finished)

	// A second preserving generation cites the same original closures.
	req.parent, req.child = req.child, req.child + 1
	intent.revision = finished.revision
	authority = {}
	guard = {admit = prefix_test_admit, admit_ctx = &authority, identity = &id, prefix = intent}
	code = rerun_derive_with(req, &guard, derive_platform(&c), context.allocator, &out, &result, &done)
	if !testing.expectf(t, code == 0 && result.published, "second prefix derive failed: %v", report_code(&out)) {return}
	next, decoded := lineage_decode(done.manifest[:])
	testing.expect(t, decoded && next.prefix.rows == l.prefix.rows && next.prefix.family_parent == l.child &&
		next.prefix.family_root == SELECT_PARENT && next.prefix.recovery_root == SELECT_PARENT)

	// Expiry after admission and staging fences the initial journal selection.
	req.child += 1
	authority = {expire_after = 4}
	guard = {admit = prefix_test_admit, admit_ctx = &authority, identity = &id, prefix = intent}
	code = rerun_derive_with(req, &guard, derive_platform(&c), context.allocator, &out, &result)
	testing.expect(t, code != 0 && !result.published && guard.admissions == 1)
	_, _, missing := st.committed(h.root_fd, req.child)
	testing.expect(t, missing.reason == .Missing || missing.reason == .Incomplete)
	testing.expect(t, !derive_names_absent(t, h.root, req.child), "lease expires after the child names are reserved")
	// A fresh child of the preserving source keeps its ancestry for recovery,
	// starts only the suffix, and does not import any closures.
	req.child += 1
	intent.facts.preserve = false
	authority = {}
	guard = {admit = prefix_test_admit, admit_ctx = &authority, identity = &id, prefix = intent}
	code = rerun_derive_with(req, &guard, derive_platform(&c), context.allocator, &out, &result, &done)
	if !testing.expectf(t, code == 0 && result.published, "fresh prefix derive failed: %v", report_code(&out)) {return}
	fresh, fresh_valid := lineage_decode(done.manifest[:])
	testing.expect(t, fresh_valid && fresh.prefix.mode == .Fresh && fresh.prefix.count == 0 &&
		fresh.count == 1 && fresh.prefix.family_parent == SELECT_PARENT &&
		fresh.prefix.family_root == SELECT_PARENT && fresh.prefix.recovery_root == SELECT_PARENT)
	req.parent, req.child = req.child, req.child + 1
	intent.facts.preserve, intent.revision = true, done.head.revision
	authority = {}
	guard = {admit = prefix_test_admit, admit_ctx = &authority, identity = &id, prefix = intent}
	code = rerun_derive_with(req, &guard, derive_platform(&c), context.allocator, &out, &result)
	testing.expect(t, code != 0 && !result.published && guard.admissions == 0)
	testing.expect(t, derive_names_absent(t, h.root, req.child))

	original, original_reason := session_read(h.root, SELECT_PARENT)
	testing.expect(t, original_reason == .None && original.revision == parent_stamp.revision && original.chain == parent_stamp.digest)
}

@(private)
Prefix_Swap :: struct {
	dir: i32,
	name: cstring,
	swapped: bool,
}

@(private)
prefix_swap_file :: proc(ctx: rawptr) {
	swap := (^Prefix_Swap)(ctx)
	swap.swapped = posix.renameat(posix.FD(swap.dir), swap.name, posix.FD(swap.dir), "prefix-test-pinned") == .OK
}

@(private)
prefix_swap_admit :: proc(ctx: rawptr, observed: Rerun_Observed) -> bool {
	prefix_swap_file(ctx)
	return (^Prefix_Swap)(ctx).swapped
}

@(private)
prefix_swap_live :: proc(ctx: rawptr) -> bool {return ctx != nil}

@(private)
prefix_swap_restore :: proc(t: ^testing.T, swap: ^Prefix_Swap) -> bool {
	return testing.expect(t, swap.swapped &&
		posix.renameat(posix.FD(swap.dir), "prefix-test-pinned", posix.FD(swap.dir), swap.name) == .OK)
}

@(test)
forged_ancestor_zero_dispatch :: proc(t: ^testing.T) {
	tmp: [posix.PATH_MAX + 1]u8
	h: Hist
	id: Identity_Record
	defer hist_close(&h)
	if !prefix_test_open(t, &h, &tmp, &id) || !hist_run(t, &h, -1) {return}
	if !testing.expect_value(t, st.close(&h.owner, h.token).reason, st.Reason.None) {return}
	req := Derive_Request{
		root = h.root, parent = SELECT_PARENT, child = SELECT_PARENT + 1, step_id = "end",
		has_grant = true, grant = {executable = "/bin/false", working_dir = h.root, home = h.root},
	}
	authority: Prefix_Test_Authority
	intent := Rerun_Prefix_Request{
		facts = {workflow_equal = true, session_equal = true, step_equal = true, preserve = true},
		revision = h.stamp.revision, recovery_root = SELECT_PARENT,
		request_grant = grant_fingerprint(req.has_grant, req.grant), live = prefix_test_live,
	}
	guard := Rerun_Guard{admit = prefix_test_admit, admit_ctx = &authority, identity = &id, prefix = intent}
	c: Derive_Ctx
	out: Report
	result: Derive_Outcome
	code := rerun_derive_with(req, &guard, derive_platform(&c), context.allocator, &out, &result)
	if !testing.expect(t, code == 0 && result.published) {return}
	parent, read := session_read(h.root, req.child)
	if !testing.expect_value(t, read, st.Reason.None) {return}
	req.parent, req.child = req.child, req.child + 1
	intent.revision = parent.revision
	root_name := id_hex(SELECT_PARENT)
	root_dir, opened := open_named_dir(h.root_fd, string(root_name[:]))
	if !testing.expect_value(t, opened, st.Reason.None) {return}
	defer close_fd(root_dir)
	for change in ([?]Prefix_Swap{
		{dir = h.host, name = "receipt"}, {dir = h.host, name = "source"},
		{dir = h.host, name = IDENTITY_NAME}, {dir = root_dir, name = "journal"},
	}) {
		swap := change
		intent.live = prefix_swap_live
		guard = {admit = prefix_swap_admit, admit_ctx = &swap, identity = &id, prefix = intent}
		code = rerun_derive_with(req, &guard, derive_platform(&c), context.allocator, &out, &result)
		if !prefix_swap_restore(t, &swap) {return}
		testing.expect(t, code != 0 && !result.published && guard.admissions == 1,
			"ancestor substitution before reservation refused")
		testing.expect(t, derive_names_absent(t, h.root, req.child))
		again, still_read := session_read(h.root, req.parent)
		testing.expect(t, still_read == .None && again == parent)
	}

	// Stage a second child, then remove its grandparent's receipt at the
	// store's last cancellation sample. The pending name is inert.
	final_req := req
	final_req.child += 10
	final_swap := Prefix_Swap{dir = h.host, name = "receipt"}
	prefix_before_select_test, prefix_before_select_test_ctx = prefix_swap_file, &final_swap
	defer {
		prefix_before_select_test = nil
		prefix_before_select_test_ctx = nil
	}
	intent.live = prefix_test_live
	authority = {}
	guard = {admit = prefix_test_admit, admit_ctx = &authority, identity = &id, prefix = intent}
	code = rerun_derive_with(final_req, &guard, derive_platform(&c), context.allocator, &out, &result)
	prefix_before_select_test, prefix_before_select_test_ctx = nil, nil
	if !prefix_swap_restore(t, &final_swap) {return}
	_, _, unavailable := st.committed(h.root_fd, final_req.child)
	testing.expect(t, code != 0 && !result.published && unavailable.reason != .None,
		"ancestor substitution immediately before selection refused")
	// Repairing the exact ancestor receipt permits the same child ID, since
	// the fence refused before either reservation.
	authority = {}
	intent.live = prefix_test_live
	guard = {admit = prefix_test_admit, admit_ctx = &authority, identity = &id, prefix = intent}
	code = rerun_derive_with(req, &guard, derive_platform(&c), context.allocator, &out, &result)
	testing.expect(t, code == 0 && result.published)
	authority = {}
	guard = {admit = prefix_test_admit, admit_ctx = &authority, identity = &id, prefix = intent}
	code = rerun_derive_with(req, &guard, derive_platform(&c), context.allocator, &out, &result)
	testing.expect(t, code != 0 && !result.published && guard.admissions == 0)
}

@(test)
prefix_verify_allocation_failures_release_the_chain :: proc(t: ^testing.T) {
	tmp: [posix.PATH_MAX + 1]u8
	h: Hist
	id: Identity_Record
	defer hist_close(&h)
	if !prefix_test_open(t, &h, &tmp, &id) || !hist_run(t, &h, -1) {return}
	req := Select_Request{root = h.root, owner = &h.owner, token = h.token, parent = SELECT_PARENT, step_id = "end"}
	complete := false
	for at in 1 ..= 32 {
		fault := Fail_Alloc_RH{fail_at = at}
		a := mem.Allocator{procedure = fail_alloc_rh, data = &fault}
		checked, status := prefix_verify(req, &id, h.stamp.revision, SELECT_PARENT, a)
		complete = status.reason == .None
		testing.expect(t, complete == (checked != nil))
		prefix_release(&checked, a)
		testing.expect_value(t, fault.live, 0)
		if complete {break}
	}
	testing.expect(t, complete)
}
