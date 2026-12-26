#+test
#+build darwin
package runhost

// Derived child evidence over a real parent history and a real rerun child.
// The allocation sweep covers the owned rebuild, the source review and the
// private child replay. No Git repository or provider is involved.

import "core:mem"
import "core:sys/posix"
import "core:testing"
import gf "../gitfinalize"
import rs "../runstate"
import st "../runstore"

GF_TEST_CHILD :: u64(99)

// Open, review and replay the child, then repeat every derived check. Returns
// the first refusal. Every allocation belongs to `a`.
gf_derived_try :: proc(t: ^testing.T, root: string, receipt: Receipt_Data, a: mem.Allocator) -> gf.Reason {
	s := gf_new_session(a)
	if s == nil {return .Unknown}
	defer cleanup_session(s)
	if gf_open_host(s, root, GF_TEST_CHILD) != .None {return .Missing_Evidence}
	err: mem.Allocator_Error
	if s.ws_a, err = new(rs.Workspace, a); err != nil {return .Unknown}
	if s.ws_b, err = new(rs.Workspace, a); err != nil {return .Unknown}
	d, derr := new(Gf_Derived, a)
	if derr != nil {return .Unknown}
	defer free(d, a)
	d.root = root
	if r := gf_rebuild(s, GF_TEST_CHILD, receipt.revision, receipt.chain, d); r != .None {return r}
	testing.expect(t, d.active)
	term, _, ok := rs.terminal_result(s.head)
	if !ok {return .Missing_Evidence}
	d.expected.generation = gf_generation(receipt.terminal, receipt.chain)
	d.expected.generation.policy = rs.derived_policy(d.expected.lineage, d.lineage.grant, d.lineage.commitment)
	d.observed.generation = gf_generation(term, s.summary.digest)
	if r := gf.derived_eligible(d.expected, d.observed, d.approval); r != .None {return r}
	head, stamp := s.head, s.stamp
	gf_derived_observe(s, d, receipt.revision, receipt.chain)
	// The repeated review and replay leave the live child cursor in place.
	testing.expect(t, st.cursor_current(&s.owner, s.token, i32(posix.getpid()), stamp, head))
	return gf.derived_eligible(d.expected, d.observed, d.approval)
}

@(test)
gf_derived_child_rebuilds_and_allocation_failures_refuse_without_leaks :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	h: Hist
	defer hist_close(&h)
	if !derive_hist_open(t, &h, &tmpl) || !hist_run(t, &h, -1) {return}
	testing.expect_value(t, st.close(&h.owner, h.token).reason, st.Reason.None)
	c: Derive_Ctx
	out: Report
	res: Derive_Outcome
	code := rerun_derive(derive_request(&h, GF_TEST_CHILD, "end"), derive_platform(&c), context.allocator, &out, &res)
	if !testing.expect(t, code == 0 && res.published) {return}
	receipt, reason := session_read(h.root, GF_TEST_CHILD)
	if !testing.expect_value(t, reason, st_none()) {return}

	testing.expect_value(t, gf_derived_try(t, h.root, receipt, context.allocator), gf.Reason.None)

	succeeded := false
	for at in 1 ..= 400 {
		fa := Fail_Alloc_RH{fail_at = at}
		r := gf_derived_try(t, h.root, receipt, mem.Allocator{procedure = fail_alloc_rh, data = &fa})
		testing.expectf(t, fa.live == 0, "allocation %d left %d live", at, fa.live)
		if fa.count < at {
			testing.expect_value(t, r, gf.Reason.None)
			succeeded = true
			break
		}
		testing.expectf(t, r != .None, "a refused allocation %d was accepted", at)
	}
	testing.expect(t, succeeded)
}

// The status form reports only a record of the generation its own store
// confirms, and takes the owner lock only where one exists.
@(test)
gf_status_reports_only_its_own_generation_and_creates_no_lock :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	h: Hist
	defer hist_close(&h)
	if !derive_hist_open(t, &h, &tmpl) || !hist_run(t, &h, -1) {return}
	testing.expect_value(t, st.close(&h.owner, h.token).reason, st.Reason.None)
	c: Derive_Ctx
	out: Report
	res: Derive_Outcome
	code := rerun_derive(derive_request(&h, GF_TEST_CHILD, "end"), derive_platform(&c), context.allocator, &out, &res)
	if !testing.expect(t, code == 0 && res.published) {return}
	receipt, reason := session_read(h.root, GF_TEST_CHILD)
	if !testing.expect_value(t, reason, st_none()) {return}
	{
		s := gf_new_session(context.allocator)
		if !testing.expect(t, s != nil) {return}
		defer cleanup_session(s)
		if !testing.expect_value(t, gf_open_host(s, h.root, GF_TEST_CHILD, true), st_none()) {return}
		state := Gf_State{valid = true}
		testing.expect_value(t, gf_status_bound(s, receipt, &state), gf.Reason.None)
		state.present = true
		state.intent.claim.generation = gf_generation(receipt.terminal, receipt.chain)
		testing.expect_value(t, gf_status_bound(s, receipt, &state), gf.Reason.None)
		own := state.intent.claim.generation
		others := [4]gf.Generation{own, own, own, own}
		others[0].ticket[0] += 1
		others[1].attempt += 1
		others[2].digest[0] ~= 1
		others[3].policy[0] ~= 1
		for generation in others {
			state.intent.claim.generation = generation
			testing.expect_value(t, gf_status_bound(s, receipt, &state), gf.Reason.Identity)
		}
		stale := receipt
		stale.revision += 1
		state.present = false
		testing.expect_value(t, gf_status_bound(s, stale, &state), gf.Reason.Missing_Evidence)
	}

	root_fd, _, _, wreason := walk_root(h.root)
	if !testing.expect_value(t, wreason, st_none()) {return}
	defer close_fd(root_fd)
	if !testing.expect(t, posix.renameat(posix.FD(root_fd), "owner.lock", posix.FD(root_fd), "owner.aside") == .OK) {return}
	defer _ = posix.renameat(posix.FD(root_fd), "owner.aside", posix.FD(root_fd), "owner.lock")
	s := gf_new_session(context.allocator)
	if !testing.expect(t, s != nil) {return}
	defer cleanup_session(s)
	testing.expect(t, gf_open_host(s, h.root, GF_TEST_CHILD, true) != st_none())
	exists, uncertain := entry_exists(root_fd, "owner.lock")
	testing.expect(t, !exists && !uncertain, "status created an owner lock")
}
