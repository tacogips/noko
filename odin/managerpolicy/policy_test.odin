#+test
package managerpolicy

import "core:testing"

@(private = "file")
DIGEST :: "0000000000000000000000000000000000000000000000000000000000000000"

@(private = "file")
send :: proc() -> Request {
	return {op = .Send, run_id = 7, workflow = DIGEST, manager = "m", revision = 3, key = "k", body = "hello"}
}

@(private = "file")
open_facts :: proc() -> Facts {
	return {claim = .Same, head_revision = 3, workflow_ok = true, node_ok = true, attachment_ok = true}
}

@(test)
test_shape_refuses_unsupported_input :: proc(t: ^testing.T) {
	testing.expect_value(t, shape(send()), Code.None)
	r := send()
	r.body = "   "
	testing.expect_value(t, shape(r), Code.Invalid_Input)
	r = send()
	r.body = "a\nb"
	testing.expect_value(t, shape(r), Code.Invalid_Input)
	r = send()
	r.manager = "a/b"
	testing.expect_value(t, shape(r), Code.Invalid_Input)
	r = send()
	r.node = "ab"
	testing.expect_value(t, shape(r), Code.Invalid_Input)
	r = send()
	r.reason = "why"
	testing.expect_value(t, shape(r), Code.Invalid_Input)
	r = send()
	r.op = .Retry
	testing.expect_value(t, shape(r), Code.Invalid_Input)
}

@(test)
test_canonical_separates_presence_and_content :: proc(t: ^testing.T) {
	a, b: [CANONICAL_MAX]u8
	base := send()
	an, aok := canonical(base, a[:])
	bn, bok := canonical(base, b[:])
	testing.expect(t, aok && bok && string(a[:an]) == string(b[:bn]))
	changed := base
	changed.body = "other"
	bn, bok = canonical(changed, b[:])
	testing.expect(t, bok && string(a[:an]) != string(b[:bn]))
	present := base
	present.attachment = 3
	bn, bok = canonical(present, b[:])
	testing.expect(t, bok && string(a[:an]) != string(b[:bn]))
	short: [8]u8
	_, ok := canonical(base, short[:])
	testing.expect(t, !ok)
}

@(test)
test_decide_order_of_checks :: proc(t: ^testing.T) {
	d := decide(send(), open_facts())
	testing.expect(t, d.fresh && d.order == 1 && d.code == .None)

	f := open_facts()
	f.claim = .Other
	testing.expect_value(t, decide(send(), f).code, Code.Manager_Session_Mismatch)

	f = open_facts()
	f.hit = .Same
	f.head_revision = 9
	testing.expect(t, decide(send(), f).replayed)
	f.terminal = true
	testing.expect(t, decide(send(), f).replayed)
	f.hit = .Changed
	testing.expect_value(t, decide(send(), f).code, Code.Idempotency_Conflict)

	requeue := send()
	requeue.op, requeue.body, requeue.source = .Replay, "", "comm-7-1"
	f = open_facts()
	f.terminal, f.hit = true, .Same
	testing.expect_value(t, decide(requeue, f).code, Code.Session_Terminal)

	f = open_facts()
	f.head_revision = 4
	testing.expect_value(t, decide(send(), f).code, Code.Idempotency_Conflict)
	f = open_facts()
	f.outstanding = true
	testing.expect_value(t, decide(send(), f).code, Code.Unavailable)
	f = open_facts()
	f.node_ok = false
	testing.expect_value(t, decide(send(), f).code, Code.Invalid_Input)
	f = open_facts()
	f.last_order = max(i64)
	testing.expect_value(t, decide(send(), f).code, Code.Unavailable)
}

@(test)
test_requeue_source_rules :: proc(t: ^testing.T) {
	r := send()
	r.body, r.source = "", "comm-7-1"
	f := open_facts()
	for source in Source {
		f.source = source
		r.op = .Replay
		want := Code.Idempotency_Conflict
		if source == .Absent { want = .Session_Not_Found }
		if source == .Delivered { want = .None }
		testing.expect_value(t, decide(r, f).code, want)
		r.op = .Retry
		testing.expect_value(t, decide(r, f).code, Code.None if source == .Failed_Open else Code.Session_Not_Found)
	}
}

@(test)
test_delivery_settles_once_at_the_admitted_head :: proc(t: ^testing.T) {
	testing.expect(t, due(.Pending, 3, 3, false, false))
	testing.expect(t, !due(.Pending, 3, 4, false, false))
	testing.expect(t, !due(.Pending, 3, 3, true, false))
	testing.expect(t, !due(.Failed, 3, 3, false, false))
	testing.expect_value(t, settle(.Pending, true), Status.Failed)
	testing.expect_value(t, settle(.Failed, false), Status.Failed)
	testing.expect_value(t, settle(.Delivered, true), Status.Delivered)
	testing.expect_value(t, outcome(.Failed), Code.Continuation_Failed)
}
