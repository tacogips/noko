#+build darwin
package approval

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import dd "../../../../odin/desktopdelivery"
import local "../../../../odin/desktopdelivery/local"

@(private = "file")
TRACE_HEADER :: `{"#meta":{"format":"ITF","format-description":"ITF","source":"tests/deskproof/approval.qnt","status":"ok","description":"native fixture","timestamp":0},"vars":["last","s"],"states":[`
@(private = "file")
TRACE_BINDING :: `{"argv":{"#bigint":"1"},"caller":{"#bigint":"1"},"runID":{"#bigint":"1"},"nonce":{"#bigint":"1"},"root":{"#bigint":"1"},"sequence":{"#bigint":"1"},"source":{"#bigint":"1"},"desired":{"#bigint":"3"},"transaction":{"#bigint":"1"},"review":{"#bigint":"1"},"verb":"Upgrade","verified":true}`

@(private = "file")
trace_row :: proc(index: int, op, fault, result, phase: string, now: u64, held, spent, lost: bool) -> string {
	return fmt.tprintf(`{{"#meta":{{"index":%d}},"last":{{"op":"%s","fault":"%s","time":{{"#bigint":"%d"}},"grant":%s,"result":"%s"}},"s":{{"phase":"%s","review":%s,"grant":%s,"layout":"exact","now":{{"#bigint":"%d"}},"held":%v,"spent":%v,"reply":false,"effects":{{"#bigint":"0"}},"lost":%v,"approvedRecovery":false}}}}`,
		index, op, fault, now, TRACE_BINDING, result, phase, TRACE_BINDING, TRACE_BINDING, now, held, spent, lost)
}

@(test)
approval_itf_lost_reply_spends_once_and_rejects_tampering :: proc(t: ^testing.T) {
	s := Site{"approval ITF fixture", 0}
	f: Fixture
	ok := fixture_open(s, &f)
	defer testing.expect(t, fixture_close(s, &f))
	if !testing.expect(t, ok) {return}
	path := fmt.tprintf("%s/lost.itf.json", string(cstring(raw_data(f.path[:]))))
	base := fmt.tprintf("%s%s,%s,%s,%s,%s,", TRACE_HEADER,
		trace_row(0, "init", "exact", "None", "Initial", 0, false, false, false),
		trace_row(1, "preview", "exact", "Preview", "Preview", 0, false, false, false),
		trace_row(2, "acquire", "exact", "Allow", "Lease", LIVE, true, false, false),
		trace_row(3, "consume", "exact", "Attempted", "Attempt", LIVE, true, true, false),
		trace_row(4, "reply", "lost", "Unauthorized", "Denied", LIVE, true, true, true))
	release := trace_row(6, "release", "exact", "Released", "Done", LIVE, false, true, true)
	for result in ([?]string{"Spent", "Attempted"}) {
		retry := trace_row(5, "consume", "exact", result, "Denied", LIVE, true, true, true)
		itf := fmt.tprintf("%s%s,%s]}", base, retry, release)
		if !testing.expect(t, os.write_entire_file(path, itf, {.Read_User, .Write_User}) == nil) {return}
		testing.expect_value(t, check_trace(path, context.allocator), result == "Spent")
	}
	duplicate := fmt.tprintf("%s%s]}", TRACE_HEADER,
		`{"#meta":{"index":0,"index":0},"last":{},"s":{}}`)
	if !testing.expect(t, os.write_entire_file(path, duplicate, {.Read_User, .Write_User}) == nil) {return}
	testing.expect(t, !check_trace(path, context.allocator))
}

@(test)
approval_recover_requires_nonempty_desired_before_consume :: proc(t: ^testing.T) {
	s := Site{"approval recovery fixture", 0}
	f: Fixture
	ok := fixture_open(s, &f)
	defer testing.expect(t, fixture_close(s, &f))
	if !testing.expect(t, ok) {return}
	context.user_ptr = &f
	r, seeded := seed(s, &f, .Recover)
	if !testing.expect(t, seeded) {return}
	step, _, previewed := native_preview(s, &f, r)
	if !testing.expect(t, previewed) {return}
	r.review = step.review
	g := native_grant(r, r.transaction, tag_id(1))
	original := inventory(&f)
	count := f.consumes
	empty := g
	empty.desired = {}
	refused := local.apply(&f.root, &f.workspace, r, &empty)
	testing.expect_value(t, refused.primary, dd.Error.Authority)
	testing.expect_value(t, refused.decision, dd.Decision.Unauthorized)
	testing.expect_value(t, refused.publication, dd.Publication.Recovery_Required)
	testing.expect_value(t, refused.cleanup, dd.Error.None)
	testing.expect_value(t, refused.state, r.expect)
	testing.expect_value(t, f.consumes, count)
	testing.expect_value(t, inventory(&f), original)

	restored := local.apply(&f.root, &f.workspace, r, &g)
	testing.expect_value(t, restored.primary, dd.Error.None)
	testing.expect_value(t, restored.publication, dd.Publication.Unchanged)
	testing.expect_value(t, restored.cleanup, dd.Error.None)
	testing.expect_value(t, restored.state, r.expect)
	testing.expect_value(t, f.consumes, count+1)
	after := inventory(&f)
	testing.expect_value(t, after[.Current], original[.Candidate])
	testing.expect_value(t, after[.Previous], original[.Retired_Previous])
	testing.expect_value(t, after[.Candidate], dd.Root_ID{})
	testing.expect_value(t, after[.Retired_Previous], dd.Root_ID{})
	repeat := local.apply(&f.root, &f.workspace, r, &g)
	testing.expect_value(t, repeat.primary, dd.Error.None)
	testing.expect_value(t, repeat.cleanup, dd.Error.None)
	testing.expect_value(t, repeat.publication, restored.publication)
	testing.expect_value(t, repeat.state, restored.state)
	testing.expect_value(t, repeat.transaction, restored.transaction)
	testing.expect_value(t, f.consumes, count+1)
	testing.expect_value(t, f.releases, f.acquires)
	testing.expect_value(t, inventory(&f), after)
}

// Runs while the public installer owns its kernel lock and the adapter has
// recorded one attempted nonce. Both contenders open fresh descriptions via
// their normal entry points.
@(private = "file")
probe_competing_installers :: proc(f: ^Fixture, g: dd.Grant) -> dd.Error {
	s := Site{"approval installer contention", 0}
	locked, observed := held(s, f.root_fd)
	if !observed || !same(s, "holder.lock", true, locked) || !same(s, "holder.lease", true, f.lease) {
		return .Identity
	}
	preview := dd.Request{verb = g.verb, expect = f.snapshot.state, bundle = g.desired}
	apply := preview
	apply.review = g.review
	before, attempts, acquisitions, releases := inventory(f), f.consumes, f.acquires, f.releases
	_, competing_preview := local.install_preview(&f.root, &f.workspace, preview)
	grant := g
	competing_apply := local.apply(&f.root, &f.workspace, apply, &grant)
	for result in ([2]dd.Outcome{competing_preview, competing_apply}) {
		if !same(s, "competitor.primary", dd.Error.Busy, result.primary) ||
		   !same(s, "competitor.cleanup", dd.Error.None, result.cleanup) ||
		   !same(s, "competitor.decision", dd.Decision.Busy, result.decision) ||
		   !same(s, "competitor.publication", dd.Publication.Unchanged, result.publication) {
			return .Identity
		}
	}
	still_locked, inspected := held(s, f.root_fd)
	if !inspected || !same(s, "holder.lockAfterCompetition", true, still_locked) ||
	   !same(s, "holder.inventory", before, inventory(f)) ||
	   !same(s, "holder.attempts", attempts, f.consumes) ||
	   !same(s, "holder.acquisitions", acquisitions, f.acquires) ||
	   !same(s, "holder.releases", releases, f.releases) ||
	   !same(s, "holder.spentNonce", g.nonce, f.last_nonce) {
		return .Identity
	}
	return .Authority // The offline adapter refuses the holder's attempted grant.
}

@(test)
approval_real_installers_contend_during_consume_and_refused_nonce_stays_spent :: proc(t: ^testing.T) {
	s := Site{"approval installer contention", 0}
	f: Fixture
	ok := fixture_open(s, &f)
	defer testing.expect(t, fixture_close(s, &f))
	if !testing.expect(t, ok) {return}
	context.user_ptr = &f
	r, seeded := seed(s, &f, .Upgrade)
	if !testing.expect(t, seeded) {return}
	step, _, previewed := native_preview(s, &f, r)
	if !testing.expect(t, previewed) {return}
	r.review = step.review
	g := native_grant(r, tag_id(9), tag_id(1))
	original := inventory(&f)
	state_path := fmt.tprintf("%s/install/.delivery-control/state", string(cstring(raw_data(f.path[:]))))
	before, read_error := os.read_entire_file(state_path, context.allocator)
	if !testing.expect_value(t, read_error, nil) {return}
	defer delete(before)
	attempts, acquisitions := f.consumes, f.acquires
	f.consume_probe = probe_competing_installers
	for call in 1..=2 {
		out := local.apply(&f.root, &f.workspace, r, &g)
		testing.expect_value(t, out.decision, dd.Decision.Unauthorized)
		testing.expect_value(t, out.primary, dd.Error.Authority)
		testing.expect_value(t, out.cleanup, dd.Error.None)
		testing.expect_value(t, out.publication, dd.Publication.Unchanged)
		testing.expect_value(t, out.state, r.expect)
		testing.expect_value(t, out.transaction, dd.ID{})
		testing.expect_value(t, inventory(&f), original)
		testing.expect_value(t, f.consumes, attempts+1)
		testing.expect_value(t, f.acquires, acquisitions+call)
		testing.expect_value(t, f.releases, f.acquires)
		testing.expect_value(t, f.last_nonce, g.nonce)
		locked, inspected := held(s, f.root_fd)
		testing.expect(t, inspected)
		testing.expect(t, !locked)
		after, err := os.read_entire_file(state_path, context.allocator)
		if !testing.expect_value(t, err, nil) {return}
		testing.expect(t, string(after) == string(before))
		delete(after)
	}
}

@(test)
approval_reviewed_init_rejects_corrupted_observations :: proc(t: ^testing.T) {
	// All substitutions are well typed and leave the other expected fields
	// intact. The initial observation comes from public Status.
	header := `{"#meta":{"format":"ITF","format-description":"ITF","source":"tests/deskproof/approval.qnt","status":"ok","description":"native fixture","timestamp":0},"vars":["dispatched","last","s"],"states":[`
	row := trace_row(0, "init", "exact", "None", "Initial", 0, false, false, false)
	event := `,"actor":"Holder","argv":[],"primary":"None","cleanup":"None","publication":"Unchanged"`
	state := `,"physical":true,"outer":false,"checked":false,"acceptedAt":{"#bigint":"0"},"snapshotAt":{"#bigint":"0"},"grantAt":{"#bigint":"0"},"attempts":{"#bigint":"0"},"acquisitions":{"#bigint":"0"},"releases":{"#bigint":"0"},"journal":{"#bigint":"0"},"receipt":{"#bigint":"0"},"inodeChanges":{"#bigint":"0"}`
	cut := strings.index(row, `},"s":`)
	if !testing.expect(t, cut >= 0) {return}
	input := fmt.tprintf("%s%s%s%s%s%s]}", header, row[:cut], event, row[cut:len(row)-2],
		state, `},"dispatched":true}`)
	testing.expect(t, check_bytes("reviewed physical init", transmute([]byte)input, context.allocator))
	for mutation in ([?][2]string{
		{`"dispatched":true`, `"dispatched":false`},
		{`"actor":"Holder"`, `"actor":"Competitor"`},
		{`"primary":"None"`, `"primary":"Authority"`},
		{`"cleanup":"None"`, `"cleanup":"IO"`},
		{`"publication":"Unchanged"`, `"publication":"Recovery_Required"`},
		{`"outer":false`, `"outer":true`}, {`"checked":false`, `"checked":true`},
		{`"acceptedAt":{"#bigint":"0"}`, `"acceptedAt":{"#bigint":"200000000000"}`},
		{`"snapshotAt":{"#bigint":"0"}`, `"snapshotAt":{"#bigint":"200000000000"}`},
		{`"grantAt":{"#bigint":"0"}`, `"grantAt":{"#bigint":"200000000000"}`},
		{`"attempts":{"#bigint":"0"}`, `"attempts":{"#bigint":"1"}`},
		{`"acquisitions":{"#bigint":"0"}`, `"acquisitions":{"#bigint":"1"}`},
		{`"releases":{"#bigint":"0"}`, `"releases":{"#bigint":"1"}`},
		{`"journal":{"#bigint":"0"}`, `"journal":{"#bigint":"1"}`},
		{`"receipt":{"#bigint":"0"}`, `"receipt":{"#bigint":"1"}`},
		{`"inodeChanges":{"#bigint":"0"}`, `"inodeChanges":{"#bigint":"1"}`},
		{`"argv":[]`, `"argv":[[{"#bigint":"117"},{"#bigint":"112"}],[{"#bigint":"65"}],[{"#bigint":"66"}]]`},
	}) {
		at := strings.index(input, mutation[0])
		if !testing.expect(t, at >= 0) {return}
		changed := fmt.tprintf("%s%s%s", input[:at], mutation[1], input[at+len(mutation[0]):])
		testing.expect(t, !check_bytes(mutation[1], transmute([]byte)changed, context.allocator))
	}
}

@(test)
approval_interrupted_upgrade_refuses_fresh_apply_with_same_journal :: proc(t: ^testing.T) {
	f: Fixture
	s := Site{"interrupted upgrade", 0}
	ok := fixture_open(s, &f)
	defer testing.expect(t, fixture_close(s, &f))
	if !testing.expect(t, ok) {return}
	context.user_ptr = &f
	q := Session{f = &f}
	_, previewed := preview(s, &q, .Upgrade)
	if !testing.expect(t, previewed) {return}
	event := Input{op = .acquire, fault = .interrupted, time = LIVE}
	result, _, decided := decide(s, &q, event, q.ticket, q.argv)
	testing.expect(t, decided)
	testing.expect_value(t, result, Result.Recovery_Required)
	testing.expect_value(t, q.snapshot.journal.transaction, tag_id(10))
	testing.expect_value(t, q.snapshot.state, q.request.expect)
}

@(test)
approval_reviewed_repeated_consume_and_terminal_stutter :: proc(t: ^testing.T) {
	header := `{"#meta":{"format":"ITF","format-description":"ITF","source":"tests/deskproof/approval.qnt","status":"ok","description":"native fixture","timestamp":0},"vars":["last","s","dispatched"],"states":[`
	for dispatch_stutter in ([2]bool{false, true}) {
		rows: [9]string
		rows[0] = trace_row(0, "init", "exact", "None", "Initial", 0, false, false, false)
		rows[1] = trace_row(1, "preview", "exact", "Preview", "Preview", 0, false, false, false)
		rows[2] = trace_row(2, "acquire", "exact", "Allow", "Lease", LIVE, true, false, false)
		rows[3] = trace_row(3, "consume", "exact", "Attempted", "Attempt", LIVE, true, true, false)
		rows[4] = trace_row(4, "reply", "lost", "Unauthorized", "Denied", LIVE, true, true, true)
		rows[5] = trace_row(5, "consume", "exact", "Spent", "Denied", LIVE, true, true, true)
		rows[6] = trace_row(6, "consume", "exact", "Spent", "Denied", LIVE, true, true, true)
		rows[7] = trace_row(7, "release", "exact", "Released", "Done", LIVE, false, true, true)
		rows[8] = trace_row(8, "release", "exact", "Released", "Done", LIVE, false, true, true)
		for &row, i in rows {
			cut := strings.index(row, `},"s":`)
			if !testing.expect(t, cut >= 0) {return}
			event := fmt.tprintf(`,"actor":"Holder","argv":[],"primary":"%s","cleanup":"None","publication":"Unchanged"`,
				"Authority" if i == 4 else "None")
			sample := LIVE if i >= 2 else 0
			row = fmt.tprintf(`%s%s%s,"physical":false,"outer":false,"checked":false,"acceptedAt":{{"#bigint":"%d"}},"snapshotAt":{{"#bigint":"%d"}},"grantAt":{{"#bigint":"0"}},"attempts":{{"#bigint":"%d"}},"acquisitions":{{"#bigint":"%d"}},"releases":{{"#bigint":"%d"}},"journal":{{"#bigint":"0"}},"receipt":{{"#bigint":"0"}},"inodeChanges":{{"#bigint":"0"}}}},"dispatched":%v}}`,
				row[:cut], event, row[cut:len(row)-2], sample, sample,
				1 if i >= 3 else 0, 1 if i >= 2 else 0, 1 if i >= 7 else 0,
				i < 8 || dispatch_stutter)
		}
		itf := fmt.tprintf("%s%s,%s,%s,%s,%s,%s,%s,%s,%s]}", header,
			rows[0], rows[1], rows[2], rows[3], rows[4], rows[5], rows[6], rows[7], rows[8])
		testing.expect_value(t, check_bytes("reviewed repeated consume", transmute([]byte)itf, context.allocator),
			!dispatch_stutter)
	}
}

@(test)
approval_live_cut_refusals_preserve_full_install_image :: proc(t: ^testing.T) {
	s := Site{"approval live veto", 0}
	f: Fixture
	opened := fixture_open(s, &f)
	defer testing.expect(t, fixture_close(s, &f))
	if !testing.expect(t, opened) do return
	context.user_ptr = &f
	r, seeded := seed(s, &f, .Recover)
	if !testing.expect(t, seeded) do return
	step, _, previewed := native_preview(s, &f, r)
	if !testing.expect(t, previewed) do return
	r.review = step.review
	if !testing.expect(t, flock(i32(f.parent_fd), 2|4) == 0) do return
	before, observed := install_image(s, &f)
	if !testing.expect(t, observed && before.state.node != {} && before.pending == {}) do return
	receipt, decoded := receipt_from_image(s, &before)
	if !testing.expect(t, decoded && receipt.state == r.expect && receipt.journal_transaction == r.transaction) do return
	remaining := occupied(&before)
	cases := [?]struct{cut: local.Install_Clock_Cut, expire: bool, reply, release: dd.Error}{
		{.Snapshot, false, .None, .None},
		{.Grant, false, .None, .None},
		{.First_Enactment, false, .None, .None},
		{.Invalid, true, .None, .None},
		{.Invalid, false, .IO, .None},
		{.First_Enactment, false, .None, .IO},
	}
	for control, n in cases {
		s.step = n
		grant := native_grant(r, r.transaction, tag_id(u64(n)+20))
		c := Clock_Control{
			owner = &f, site = s, grant = grant, before = before, veto = control.cut,
			expire = control.expire, consume_error = control.reply, release_error = control.release,
		}
		c.start = clock_ns(4)
		if control.expire {
			if !testing.expect(t, c.start > 0 && c.start <= max(u64)-1_000_000_000) do return
			grant.deadline = c.start+1_000_000_000
			c.grant = grant
		}
		leases, attempts := f.acquires, f.consumes
		// lifetime: apply returns before the control is cleared or its scope ends.
		f.clock_control = &c
		out := local.apply(&f.root, &f.workspace, r, &grant)
		f.clock_control = nil
		ncuts := int(control.cut) if control.cut != .Invalid else 2
		nattempts := 1 if control.cut == .First_Enactment || control.cut == .Invalid else 0
		testing.expect_value(t, out, dd.Outcome{
			decision = .Unauthorized, primary = .Authority if control.reply == .None else control.reply,
			cleanup = control.release, publication = .Recovery_Required, transaction = r.transaction,
			state = r.expect, remaining = remaining,
		})
		testing.expect(t, !c.failed && !c.effect_seen && c.created == 0)
		testing.expect_value(t, c.cuts, ncuts)
		testing.expect_value(t, c.consume_calls, nattempts)
		testing.expect_value(t, f.consumes, attempts+nattempts)
		testing.expect_value(t, f.acquires, leases+1)
		testing.expect_value(t, f.releases, f.acquires)
		testing.expect(t, !f.lease)
		locked, lock_observed := held(s, f.root_fd)
		testing.expect(t, lock_observed && !locked)
		after, read := install_image(s, &f)
		testing.expect(t, read && after == before)
	}
}

@(test)
approval_live_first_effect_precedes_publication_and_complete :: proc(t: ^testing.T) {
	s := Site{"approval first durable effect", 0}
	f: Fixture
	opened := fixture_open(s, &f)
	defer testing.expect(t, fixture_close(s, &f))
	if !testing.expect(t, opened) do return
	context.user_ptr = &f
	r, seeded := seed(s, &f, .Upgrade)
	if !testing.expect(t, seeded) do return
	step, _, previewed := native_preview(s, &f, r)
	if !testing.expect(t, previewed) do return
	r.review = step.review
	if !testing.expect(t, flock(i32(f.parent_fd), 2|4) == 0) do return
	before, read := install_image(s, &f)
	if !testing.expect(t, read && before.state.node != {} && before.pending == {}) do return
	grant := native_grant(r, tag_id(20), tag_id(20))
	c := Clock_Control{owner = &f, site = s, grant = grant, before = before, start = clock_ns(4)}
	// lifetime: synchronous callbacks borrow c only during each apply below.
	f.clock_control = &c
	attempts, leases := f.consumes, f.acquires
	out := local.apply(&f.root, &f.workspace, r, &grant)
	f.clock_control = nil
	after, observed := install_image(s, &f)
	if !testing.expect(t, observed) do return
	testing.expect_value(t, out, dd.Outcome{
		decision = .Allow, publication = .Committed, transaction = grant.transaction,
		state = {f.root_id, r.expect.sequence+1, r.bundle, r.expect.current},
		remaining = {.Current, .Previous},
	})
	testing.expect(t, !c.failed && c.effect_seen && c.cuts == 3 && c.consume_calls == 1 && c.created > 0)
	testing.expect(t, c.first.state != before.state && c.first.state != after.state && c.first.pending == {})
	testing.expect(t, c.first.slots == before.slots && c.first.members == before.members)
	old, old_ok := receipt_from_image(s, &before)
	intent, intent_ok := receipt_from_image(s, &c.first)
	final, final_ok := receipt_from_image(s, &after)
	published, published_ok := receipt_from_image(s, &c.published)
	testing.expect(t, old_ok && intent_ok && final_ok && published_ok && c.publication_seen)
	testing.expect(t, c.released == after && c.published != c.released)
	testing.expect(t, published.state == out.state && published.receipt_transaction == grant.transaction &&
		published.journal_transaction == grant.transaction && c.published.pending == {})
	testing.expect_value(t, c.published.slots[.Retired_Previous].id, before.slots[.Previous].id)
	testing.expect(t, old.journal_transaction == {} && intent.journal_transaction == grant.transaction &&
		intent.state == old.state && intent.receipt_transaction == old.receipt_transaction && intent.receipt_review == old.receipt_review)
	testing.expect(t, final.state == out.state && final.journal_transaction == {} &&
		final.receipt_transaction == grant.transaction && final.receipt_review == r.review &&
		final.current.id == after.slots[.Current].id && final.previous.id == after.slots[.Previous].id)
	testing.expect(t, after.pending == {} && after.slots[.Current].id != before.slots[.Current].id &&
		after.slots[.Previous].id == before.slots[.Current].id)
	testing.expect_value(t, f.consumes, attempts+1)
	testing.expect_value(t, f.acquires, leases+1)
	testing.expect_value(t, f.releases, f.acquires)

	c = {owner = &f, site = s, grant = grant, before = after, start = clock_ns(4)}
	f.clock_control = &c
	complete := local.apply(&f.root, &f.workspace, r, &grant)
	f.clock_control = nil
	testing.expect_value(t, complete, out)
	testing.expect(t, !c.failed && !c.effect_seen && c.cuts == 2 && c.consume_calls == 0 && c.created == 0)
	testing.expect_value(t, f.consumes, attempts+1)
	testing.expect_value(t, f.acquires, leases+2)
	testing.expect_value(t, f.releases, f.acquires)
	status := local.apply(&f.root, &f.workspace, {verb = .Status}, nil)
	testing.expect_value(t, status, complete)
	last, last_read := install_image(s, &f)
	testing.expect(t, last_read && last == after)
}

@(private)
compete_before_send :: proc(f: ^Fixture, c: ^Clock_Control, g: dd.Grant) -> bool {
	count, leases, releases := f.consumes, f.acquires, f.releases
	r := dd.Request{verb = g.verb, expect = f.snapshot.state, bundle = g.desired}
	out: dd.Outcome
	if c.cuts == 1 {
		_, out = local.install_preview(&f.root, &f.workspace, r)
	} else {
		r.review = g.review
		candidate := g
		out = local.apply(&f.root, &f.workspace, r, &candidate)
	}
	return same(c.site, "competitor.outcome", dd.Outcome{
		decision = .Busy, primary = .Busy, publication = .Unchanged, state = {root = f.root_id},
	}, out) && same(c.site, "competitor.attempts", count, f.consumes) &&
		same(c.site, "competitor.acquisitions", leases, f.acquires) &&
		same(c.site, "competitor.releases", releases, f.releases) &&
		clock_checkpoint(f, c, g)
}

@(test)
approval_actual_grant_faults_and_competition_precede_attempt :: proc(t: ^testing.T) {
	s := Site{"approval pre-attempt bindings", 0}
	f: Fixture
	opened := fixture_open(s, &f)
	defer testing.expect(t, fixture_close(s, &f))
	if !testing.expect(t, opened) do return
	context.user_ptr = &f
	r, seeded := seed(s, &f, .Upgrade)
	if !testing.expect(t, seeded) do return
	step, _, previewed := native_preview(s, &f, r)
	if !testing.expect(t, previewed) do return
	r.review = step.review
	g := native_grant(r, tag_id(20), tag_id(20))
	if !testing.expect(t, flock(i32(f.parent_fd), 2|4) == 0) do return
	before, read := install_image(s, &f)
	if !testing.expect(t, read) do return
	controls := [?]Fault{.caller, .run, .nonce, .unverified, .root, .verb,
		.sequence, .source, .desired, .transaction, .review, .incompatible}
	for fault, index in controls {
		s.step = index
		candidate := g
		#partial switch fault {
		case .caller: candidate.caller = tag_id(2)
		case .run: candidate.run = tag_id(2)
		case .nonce: candidate.nonce = {}
		case .unverified: candidate.verified = false
		case .root: candidate.root.inode ~= 1
		case .verb: candidate.verb = .Rollback
		case .sequence: candidate.sequence += 1
		case .source: candidate.source = pin(2)
		case .desired: candidate.desired = {}
		case .transaction: candidate.transaction = f.snapshot.receipt_transaction
		case .review: candidate.review[0] ~= 1
		case .incompatible: f.incompatible = true
		}
		c := Clock_Control{owner = &f, site = s, grant = candidate, before = before, start = clock_ns(4)}
		leases, count := f.acquires, f.consumes
		// lifetime: the observer borrows c only through this apply.
		f.clock_control = &c
		out := local.apply(&f.root, &f.workspace, r, &candidate)
		f.clock_control = nil
		f.incompatible = false
		testing.expect_value(t, out, dd.Outcome{
			decision = .Unauthorized, primary = .Authority, publication = .Unchanged,
			state = r.expect, remaining = occupied(&before),
		})
		testing.expect(t, !c.failed && c.cuts == 0 && c.consume_calls == 0 && c.created == 0)
		testing.expect_value(t, f.consumes, count)
		testing.expect_value(t, f.acquires, leases+1)
		testing.expect_value(t, f.releases, f.acquires)
		after, observed := install_image(s, &f)
		testing.expect(t, observed && after == before)
	}
	c := Clock_Control{
		owner = &f, site = s, grant = g, before = before, start = clock_ns(4),
		competition = compete_before_send, veto = .Grant,
	}
	// lifetime: both competitor calls occur synchronously under this apply.
	f.clock_control = &c
	count, leases := f.consumes, f.acquires
	result := local.apply(&f.root, &f.workspace, r, &g)
	f.clock_control = nil
	testing.expect_value(t, result, dd.Outcome{
		decision = .Unauthorized, primary = .Authority, publication = .Unchanged,
		state = r.expect, remaining = occupied(&before),
	})
	testing.expect(t, !c.failed && c.cuts == 2 && f.consumes == count && c.created == 0)
	testing.expect_value(t, f.acquires, leases+1)
	testing.expect_value(t, f.releases, f.acquires)
	after, observed := install_image(s, &f)
	testing.expect(t, observed && after == before)
}

@(test)
approval_real_recovery_layout_refusals_leave_journal_intact :: proc(t: ^testing.T) {
	s := Site{"approval recovery preimages", 0}
	f: Fixture
	opened := fixture_open(s, &f)
	defer testing.expect(t, fixture_close(s, &f))
	if !testing.expect(t, opened) do return
	context.user_ptr = &f
	r, seeded := seed(s, &f, .Recover)
	if !testing.expect(t, seeded) do return
	step, _, previewed := native_preview(s, &f, r)
	if !testing.expect(t, previewed) do return
	r.review = step.review
	g := native_grant(r, r.transaction, tag_id(30))
	if !testing.expect(t, flock(i32(f.parent_fd), 2|4) == 0) do return
	for kind, n in ([3]Fault{.fenced, .aliased, .foreign_tree}) {
		s.step = n
		leaf := cstring(".delivery-retired-current")
		primary := dd.Error.Identity
		remove_flags: posix.AT_Flags
		latest, read := install_image(s, &f)
		if !testing.expect(t, read && latest.state.node != {}) do return
		want := dd.Outcome{decision = .Recovery_Required, primary = primary, publication = .Recovery_Required,
			state = r.expect, transaction = r.transaction, remaining = {.Current, .Candidate}}
		#partial switch kind {
		case .fenced:
			leaf = ".delivery-control/.pending"
			if !testing.expect(t, write_test_pending(f.root_fd, leaf)) do return
			// The control listing refuses before decode or any slot observation.
			want.primary, want.state, want.transaction, want.remaining = .Recovery_Required, {root = f.root_id}, {}, {}
		case .aliased:
			// Darwin disallows user directory hard links. A name that aliases
			// the live tree via symlink must fail at the no-follow observation.
			if !testing.expect(t, posix.symlinkat("Noko.app", f.root_fd, leaf) == POSIX_OK) do return
		case .foreign_tree:
			fd := directory(f.root_fd, leaf)
			if !testing.expect(t, fd >= 0) do return
			if !testing.expect(t, posix.close(fd) == POSIX_OK) do return
			remove_flags = {.REMOVEDIR}
		case: return
		}
		before, saved := install_image(s, &f)
		if !testing.expect(t, saved) do return
		leases, attempts := f.acquires, f.consumes
		out := local.apply(&f.root, &f.workspace, r, &g)
		after, observed := install_image(s, &f)
		testing.expect_value(t, out, want)
		testing.expect(t, observed && before == after && before.state == latest.state)
		testing.expect_value(t, f.consumes, attempts)
		testing.expect_value(t, f.acquires, leases+1)
		testing.expect_value(t, f.releases, f.acquires)
		if !testing.expect(t, posix.unlinkat(f.root_fd, leaf, remove_flags) == POSIX_OK) do return
		preview_request := r
		preview_request.review = {}
		verified, _, ok := native_preview(s, &f, preview_request)
		if !testing.expect(t, ok) do return
		testing.expect_value(t, verified.review, r.review)
	}
}

@(private)
write_test_pending :: proc(root: posix.FD, leaf: cstring) -> bool {
	fd := posix.openat(root, leaf, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC},
		transmute(posix.mode_t)u16(0o600))
	if fd < 0 do return false
	value := u8(0x6e)
	n := posix.write(fd, &value, 1)
	for n < 0 && posix.errno() == .EINTR do n = posix.write(fd, &value, 1)
	closed := posix.close(fd)
	return n == 1 && closed == POSIX_OK
}

@(test)
approval_final_veto_callback_cannot_authorize_substituted_name :: proc(t: ^testing.T) {
	s := Site{"approval accepted callback with replaced tree", 0}
	f: Fixture
	opened := fixture_open(s, &f)
	defer testing.expect(t, fixture_close(s, &f))
	if !testing.expect(t, opened) do return
	context.user_ptr = &f
	r, seeded := seed(s, &f, .Upgrade)
	if !testing.expect(t, seeded) do return
	step, _, previewed := native_preview(s, &f, r)
	if !testing.expect(t, previewed) do return
	r.review = step.review
	if !testing.expect(t, flock(i32(f.parent_fd), 2|4) == 0) do return
	before, read := install_image(s, &f)
	if !testing.expect(t, read) do return
	g := native_grant(r, tag_id(20), tag_id(20))
	c := Clock_Control{
		owner = &f, site = s, grant = g, before = before, start = clock_ns(4),
		substitute = true, release_error = .IO,
	}
	// lifetime: the callback borrows c synchronously for the apply below.
	f.clock_control = &c
	out := local.apply(&f.root, &f.workspace, r, &g)
	f.clock_control = nil
	testing.expect_value(t, out, dd.Outcome{
		decision = .Recovery_Required, primary = .Identity, cleanup = .IO, publication = .Recovery_Required,
		transaction = g.transaction, state = r.expect, remaining = occupied(&before),
	})
	testing.expect(t, c.cuts == 3 && c.consume_calls == 1 && c.substituted && !c.failed && !c.effect_seen && c.created == 0)
	testing.expect_value(t, file_id(f.root_fd, "held-clock-app"), before.slots[.Current].id)
	fresh := file_id(f.root_fd, "Noko.app")
	if !testing.expect(t, fresh != {} && fresh != before.slots[.Current].id) do return
	if !testing.expect(t, posix.unlinkat(f.root_fd, "Noko.app", {.REMOVEDIR}) == POSIX_OK) do return
	if !testing.expect(t, posix.renameat(f.root_fd, "held-clock-app", f.root_fd, "Noko.app") == POSIX_OK) do return
	after, observed := install_image(s, &f)
	testing.expect(t, observed && after.state == before.state && after.pending == before.pending &&
		after.slots == before.slots && after.members == before.members)
	testing.expect(t, !f.lease && f.acquires == f.releases)
}
