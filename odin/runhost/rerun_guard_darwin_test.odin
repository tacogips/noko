#+build darwin
#+test
package runhost

// Typed boundary of the guarded rerun entry. Refusals happen before the first
// write and open no store. The confirmation cases run over real private stores
// with the history fixtures of the derive tests.

import "core:sys/posix"
import "core:testing"
import st "../runstore"

@(private = "file")
admit_always :: proc(ctx: rawptr, o: Rerun_Observed) -> bool {
	return true
}

@(private = "file")
settled_parent :: proc(t: ^testing.T, h: ^Hist, buf: ^[posix.PATH_MAX + 1]u8) -> bool {
	if !derive_hist_open(t, h, buf) || !hist_run(t, h, -1) { return false }
	return testing.expect_value(t, st.close(&h.owner, h.token).reason, st.Reason.None)
}

// A real driven child reads back once. Any changed seal, stamp, terminal or
// unreadable child is not confirmed, although it was published.
@(private = "file")
confirm_real_child :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	h: Hist
	defer hist_close(&h)
	if !settled_parent(t, &h, &tmpl) { return }
	c: Derive_Ctx
	guard := Rerun_Guard{admit = admit_always}
	out: Report
	res: Derive_Outcome
	done: Derive_Final
	code := rerun_derive_with(derive_request(&h, 98, "end"), &guard, derive_platform(&c), context.allocator, &out, &res, &done)
	if !testing.expect_value(t, code, 0) || !testing.expect(t, res.published) { return }
	p := new(Lineage_Projection)
	defer free(p)
	testing.expect(t, rerun_agrees(h.root, &res, &done, p))
	seal := done
	seal.manifest[0] ~= 1
	testing.expect(t, !rerun_agrees(h.root, &res, &seal, p), "changed seal")
	revision := done
	revision.head.revision += 1
	testing.expect(t, !rerun_agrees(h.root, &res, &revision, p), "wrong child revision")
	digest := done
	digest.head.digest[0] ~= 1
	testing.expect(t, !rerun_agrees(h.root, &res, &digest, p), "wrong child chain")
	cause := done
	cause.cause = .Failed
	testing.expect(t, !rerun_agrees(h.root, &res, &cause, p), "wrong terminal")
	none: Derive_Final
	testing.expect(t, !rerun_agrees(h.root, &res, &none, p), "no terminal report")
	absent := res
	absent.child = 12345
	testing.expect(t, !rerun_agrees(h.root, &absent, &done, p), "failed readback")
}

// A real succeeded and a real cancelled child under both policies.
@(private = "file")
confirm_real_terminals :: proc(t: ^testing.T) {
	cases := [?]struct{ cancel_after: int, accept: bool, outcome: Rerun_Outcome } {
		{0, false, .Confirmed}, {0, true, .Confirmed}, {1, false, .Failed}, {1, true, .Confirmed},
	}
	for k in cases {
		tmpl: [posix.PATH_MAX + 1]u8
		h: Hist
		defer hist_close(&h)
		if !settled_parent(t, &h, &tmpl) { return }
		c := Derive_Ctx{cancel_after = k.cancel_after}
		guard := Rerun_Guard{admit = admit_always, accept_unsuccessful = k.accept}
		res := rerun_execute(derive_request(&h, 97, "end"), &guard, derive_platform(&c), context.allocator)
		testing.expect_value(t, res.outcome, k.outcome)
		testing.expect(t, res.published, "publication survives a refused confirmation")
		if k.outcome != .Confirmed {
			testing.expect(t, res.terminal == .Missing)
		} else if k.cancel_after == 0 {
			testing.expect(t, res.terminal == .Succeeded)
		} else {
			testing.expect(t, res.terminal == .Cancelled)
		}
	}
}

@(private = "file")
RERUN_TEST_GRANT :: [?]string{"--authorize-launch", "--claude", "/opt/claude", "--workdir", "/tmp/work", "--home", "/tmp/home"}

@(private = "file")
admit_never :: proc(ctx: rawptr, o: Rerun_Observed) -> bool {
	(^int)(ctx)^ += 1
	return false
}

@(test)
test_rerun_request_uses_the_cli_grammar :: proc(t: ^testing.T) {
	grant := RERUN_TEST_GRANT
	req, ok := rerun_request("7", "8", "/tmp/store-x", "review", grant[:])
	testing.expect(t, ok)
	testing.expect_value(t, req.parent, u64(7))
	testing.expect_value(t, req.child, u64(8))
	testing.expect_value(t, req.step_id, "review")
	testing.expect(t, req.has_grant)
	testing.expect(t, derive_request_ok(req))
}

@(test)
test_rerun_request_rejects_invalid_operands :: proc(t: ^testing.T) {
	grant := RERUN_TEST_GRANT
	_, ok := rerun_request("7", "8", "/tmp/store-x", "review", nil)
	testing.expect(t, !ok, "the grant is required")
	_, ok = rerun_request("7", "8", "/tmp/store-x", "review", grant[:3])
	testing.expect(t, !ok, "an incomplete grant")
	_, ok = rerun_request("7", "7", "/tmp/store-x", "review", grant[:])
	testing.expect(t, !ok, "equal ids")
	_, ok = rerun_request("0", "8", "/tmp/store-x", "review", grant[:])
	testing.expect(t, !ok, "zero parent")
	_, ok = rerun_request("07", "8", "/tmp/store-x", "review", grant[:])
	testing.expect(t, !ok, "noncanonical parent")
	_, ok = rerun_request("7", "8", "relative", "review", grant[:])
	testing.expect(t, !ok, "relative root")
	_, ok = rerun_request("7", "8", "/tmp/store-x", "", grant[:])
	testing.expect(t, !ok, "empty step")
	long: [MAX_RERUN_GRANT_TOKENS + 1]string
	for i in 0 ..< len(long) { long[i] = "--authorize-launch" }
	_, ok = rerun_request("7", "8", "/tmp/store-x", "review", long[:])
	testing.expect(t, !ok, "too many grant tokens")
}

@(test)
test_rerun_execute_refuses_a_bad_guard_before_any_store_access :: proc(t: ^testing.T) {
	grant := RERUN_TEST_GRANT
	req, ok := rerun_request("7", "8", "/CANARY-NO-SUCH-STORE/x", "review", grant[:])
	testing.expect(t, ok)
	res := rerun_execute(req, nil, Platform{}, context.allocator)
	testing.expect_value(t, res.outcome, Rerun_Outcome.Failed)
	empty := Rerun_Guard{}
	res = rerun_execute(req, &empty, Platform{}, context.allocator)
	testing.expect_value(t, res.outcome, Rerun_Outcome.Failed)
	asked := 0
	guard := Rerun_Guard{admit = admit_never, admit_ctx = rawptr(&asked)}
	noncomplete := req
	noncomplete.has_grant = false
	res = rerun_execute(noncomplete, &guard, Platform{}, context.allocator)
	testing.expect_value(t, res.outcome, Rerun_Outcome.Failed)
	testing.expect_value(t, asked, 0)
	testing.expect(t, !res.published)
	confirm_real_terminals(t)
}

@(test)
test_rerun_lineage_json_is_unavailable_for_a_missing_store :: proc(t: ^testing.T) {
	body, ok := rerun_lineage_json("/CANARY-NO-SUCH-STORE/x", 8, context.allocator)
	testing.expect(t, !ok && body == nil)
	body, ok = rerun_lineage_json("relative", 8, context.allocator)
	testing.expect(t, !ok && body == nil)
	body, ok = rerun_lineage_json("/CANARY-NO-SUCH-STORE/x", 0, context.allocator)
	testing.expect(t, !ok && body == nil)
	confirm_real_child(t)
}

@(test)
test_rerun_guard_without_a_callback_never_admits :: proc(t: ^testing.T) {
	s := Session{}
	testing.expect(t, rerun_guard_admit(&s), "no guard means the CLI path")
	g := Rerun_Guard{}
	s.rguard = &g
	testing.expect(t, !rerun_guard_admit(&s))
	asked := 0
	g = Rerun_Guard{admit = admit_never, admit_ctx = rawptr(&asked)}
	testing.expect(t, !rerun_guard_admit(&s))
	testing.expect(t, !rerun_guard_admit(&s), "asked at most once")
	testing.expect_value(t, asked, 1)
	testing.expect_value(t, g.admissions, 0)
	// Success alone by default, and only with the exit code of its cause.
	testing.expect(t, rerun_terminal(.Succeeded, 0, false) == .Succeeded)
	testing.expect(t, rerun_terminal(.Failed, 1, false) == .Missing)
	testing.expect(t, rerun_terminal(.Cancelled, 130, false) == .Missing)
	testing.expect(t, rerun_terminal(.Failed, 1, true) == .Failed)
	testing.expect(t, rerun_terminal(.Cancelled, 130, true) == .Cancelled)
	testing.expect(t, rerun_terminal(.Succeeded, 1, true) == .Missing)
	testing.expect(t, rerun_terminal(.Failed, 0, true) == .Missing)
	testing.expect(t, rerun_terminal(.Cancelled, 1, true) == .Missing)
	testing.expect(t, rerun_terminal(.None, 0, true) == .Missing)
}
