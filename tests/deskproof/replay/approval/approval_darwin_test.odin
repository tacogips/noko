#+build darwin
package approval

import "core:fmt"
import "core:os"
import "core:strings"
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
