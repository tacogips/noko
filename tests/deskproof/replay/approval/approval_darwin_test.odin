#+build darwin
package approval

import "core:fmt"
import "core:os"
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
