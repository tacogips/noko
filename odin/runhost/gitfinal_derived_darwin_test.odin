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
