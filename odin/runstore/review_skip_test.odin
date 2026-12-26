#+test
package runstore

// The Skip record on the wire and on a real private journal. Tag pinning,
// resealed inconsistent images and both sides of an uncertain selection.

import "base:builtin"
import "core:sys/posix"
import "core:testing"
import fc "../flowcore"
import rp "../reviewpersist"
import rs "../runstate"

@(private = "file")
SKS_PLAN :: `{"format":"noko-local-v1","id":"rv","entryStepId":"start",
 "nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"}],
 "steps":[{"id":"start","nodeId":"seed"},{"id":"v","nodeId":"ag"},{"id":"r","nodeId":"ag"},{"id":"p","nodeId":"ag"},{"id":"a","nodeId":"ag"}],
 "transitions":[
 {"fromStepId":"start","target":{"kind":"local","toStepId":"v"}},
 {"fromStepId":"v","target":{"kind":"local","toStepId":"r"}},
 {"fromStepId":"r","target":{"kind":"local","toStepId":"a","otherwise":true}},
 {"fromStepId":"r","target":{"kind":"local","toStepId":"p","equals":"x"}},
 {"fromStepId":"p","target":{"kind":"local","toStepId":"a"}}]}`

@(private = "file")
Sks :: struct {
	plan: ^fc.Plan,
	header: rs.Review_Header,
	path: [18]u8,
	root: posix.FD,
	owner: Owner,
	token: u64,
	head, spare: ^rs.Review_Workspace,
	stamp: Stamp,
	clock: u64,
	payload: [REVIEW_PAYLOAD_BYTES]u8,
	records: [dynamic]rs.Review_Record,
}

@(private = "file")
sks_read :: proc(ctx: rawptr, key: rs.Key, ref: rs.Ref, dst: []u8) -> (int, Reason) {
	d := cast(^Sks)ctx
	if ref != review_payload_ref(d.payload[:]) || len(dst) < len(d.payload) {return 0, .Missing_Result}
	return copy(dst, d.payload[:]), .None
}

@(private = "file")
sks_acquire :: proc(t: ^testing.T, d: ^Sks) -> bool {
	meta, ok := fd_metadata(i32(d.root))
	if !testing.expect(t, ok) {return false}
	d.owner = {}
	status: Status
	d.token, status = acquire(&d.owner, i32(d.root), meta.device, meta.inode)
	return testing.expect_value(t, status.reason, Reason.None)
}

@(private = "file")
sks_new :: proc(t: ^testing.T) -> (d: ^Sks, ok: bool) {
	d = new(Sks)
	d.path = [18]u8{'.', 'r', 'a', 'v', 'e', 'n', '/', 's', 'k', 's', '-', 'X', 'X', 'X', 'X', 'X', 'X', 0}
	if !testing.expect(t, posix.mkdtemp(&d.path[0]) != nil) {
		free(d)
		return nil, false
	}
	d.root = posix.open(cstring(&d.path[0]), {.DIRECTORY})
	code: fc.Code
	d.plan, code = fc.plan_compile(transmute([]u8)string(SKS_PLAN), context.allocator)
	d.head, d.spare = new(rs.Review_Workspace), new(rs.Review_Workspace)
	d.header = {
		base = {identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 16, deadline_ms = 1000},
		steps = {1, 2, 3, 4}, contract = {0 = 3},
		max_visits = rp.MAX_VISITS, max_equal = rp.MAX_EQUAL, device = 5, inode = 6,
	}
	if !testing.expect(t, d.root >= 0 && code == .None) || !sks_acquire(t, d) {
		sks_free(d)
		return nil, false
	}
	return d, true
}

@(private = "file")
sks_free :: proc(d: ^Sks) {
	if d.owner.live {close(&d.owner, d.token)}
	posix.unlinkat(d.root, "0000000000000007/journal", {})
	posix.unlinkat(d.root, "0000000000000007/pending", {})
	posix.unlinkat(d.root, "0000000000000007", {.REMOVEDIR})
	posix.unlinkat(d.root, "owner.lock", {})
	posix.close(d.root)
	posix.rmdir(cstring(&d.path[0]))
	free(d.head)
	free(d.spare)
	delete(d.records)
	if d.plan != nil {fc.plan_release(&d.plan)}
	free(d)
}

@(private = "file")
sks_step :: proc(t: ^testing.T, d: ^Sks, command: rs.Review_Command) -> bool {
	d.clock += 1
	proposed := rs.review_prepare(d.head, d.plan, d.header.base.identity, d.head.revision, {now_ms = d.clock}, command, d.spare)
	result, successor := review_append(&d.owner, d.token, d.stamp, d.head, d.plan, {now_ms = d.clock}, command, sks_read, d, d.spare)
	if !testing.expect_value(t, result.status.reason, Reason.None) {return false}
	builtin.append(&d.records, proposed.record)
	d.head, d.spare = d.spare, d.head
	d.stamp = successor
	return true
}

// Create and verify on disk. The head is a clean verified Review boundary.
@(private = "file")
sks_verified :: proc(t: ^testing.T, d: ^Sks) -> bool {
	result, stamp := review_create(&d.owner, d.token, d.header, d.plan, d.head)
	if !testing.expect_value(t, result.status.reason, Reason.None) {return false}
	d.stamp = stamp
	if !sks_step(t, d, {event = {op = .Reserve}}) {return false}
	key := d.head.active[0].key
	if !sks_step(t, d, {event = {op = .Dispatch, key = key, claim = 1}}) {return false}
	e := rs.Review_Evidence{input = {0 = 1}, tree = {0 = 20}, proof = {0 = 21}}
	d.payload = encode_review_payload(.Verify, .Passed, key, 1, 0, e)
	return sks_step(t, d, {
		event = {op = .Complete, key = key, claim = 1, content = 0, outcome = .Success, verdict = .Passed},
		evidence = e, output = review_payload_ref(d.payload[:]),
	})
}

@(private = "file")
sks_skip :: proc(d: ^Sks) -> rs.Review_Command {
	return {
		event = {op = .Skip, claim = d.head.conv.claim, content = d.head.gate.revision},
		evidence = {tree = d.head.verify.tree, proof = d.head.verify.proof},
	}
}

@(private = "file")
sks_reopen :: proc(t: ^testing.T, d: ^Sks) -> bool {
	if d.owner.live {close(&d.owner, d.token)}
	if !sks_acquire(t, d) {return false}
	head, stamp, status := review_open(&d.owner, d.token, d.header, d.plan, sks_read, d, d.head, d.spare)
	if !testing.expect_value(t, status.reason, Reason.None) {return false}
	if head != d.head {d.head, d.spare = d.spare, d.head}
	d.stamp = stamp
	return true
}

@(test)
review_skip_store_pins_tag_nine_and_refuses_resealed_changes :: proc(t: ^testing.T) {
	d, ok := sks_new(t)
	if !ok {return}
	defer sks_free(d)
	if !sks_verified(t, d) || !sks_step(t, d, sks_skip(d)) {return}
	record := d.records[len(d.records)-1]
	frame, digest, framed := encode_review_frame(record, {})
	if !testing.expect(t, framed) {return}
	body := write_review_body(record)
	// Tag position is identity, expected, revision and time.
	testing.expect_value(t, body[72+24], u8(9))
	back, _, decoded := decode_review_frame(frame[:], {})
	testing.expect(t, decoded && back == record && digest != ([32]u8{}))
	body[72+24] = 10
	_, unknown := read_review_body(body[:])
	testing.expect(t, !unknown)
	_, _, short := decode_review_frame(frame[:REVIEW_FRAME_BYTES-1], {})
	testing.expect(t, !short)

	a, b := new(rs.Review_Workspace), new(rs.Review_Workspace)
	defer free(a)
	defer free(b)
	image, built := encode_review_image(d.header, d.records[:])
	if !testing.expect(t, built) {return}
	defer delete(image)
	head, summary, reason := review_replay_image(image, d.header, d.plan, sks_read, d, a, b)
	testing.expect(t, reason == .None && summary.revision == d.stamp.revision && summary.digest == d.stamp.digest)
	testing.expect(t, head != nil && head.conv.visits == 1)

	// Well formed, chained and sealed frames that disagree with the decision.
	duplicate := record
	duplicate.expected += 1
	duplicate.revision += 1
	for change in 0..<4 {
		records := make([dynamic]rs.Review_Record)
		defer delete(records)
		builtin.append(&records, ..d.records[:])
		switch change {
		case 0: records[len(records)-1].visits = 0
		case 1: records[len(records)-1].evidence.proof = {0 = 99}
		case 2: records[len(records)-1].event.content = 1
		case 3: builtin.append(&records, duplicate)
		}
		bad, sealed := encode_review_image(d.header, records[:])
		if !testing.expect(t, sealed) {continue}
		defer delete(bad)
		_, _, refused := review_replay_image(bad, d.header, d.plan, sks_read, d, a, b)
		testing.expectf(t, refused != .None, "change %d was accepted", change)
	}
}

@(private = "file")
sks_select_lost :: proc "contextless" (dir, pinned: i32) -> Reason {
	return .IO
}

@(private = "file")
sks_select_unacknowledged :: proc "contextless" (dir, pinned: i32) -> Reason {
	_ = posix.renameat(posix.FD(dir), "pending", posix.FD(dir), "journal")
	return .IO
}

@(private = "file")
sks_sync_fails :: proc "contextless" (fd: i32) -> Reason {
	return .IO
}

@(test)
review_skip_store_resolves_failed_commits_without_a_second_debit :: proc(t: ^testing.T) {
	Cut :: enum {Sync, Before_Select, After_Select}
	for cut in Cut {
		d, ok := sks_new(t)
		if !ok {return}
		defer sks_free(d)
		if !sks_verified(t, d) {return}
		previous := d.stamp
		select_fn: Select_Fn
		sync_fn: Sync_Fn
		switch cut {
		case .Sync: sync_fn = sks_sync_fails
		case .Before_Select: select_fn = sks_select_lost
		case .After_Select: select_fn = sks_select_unacknowledged
		}
		d.clock += 1
		result, successor := review_append_internal(&d.owner, d.token, d.stamp, d.head, d.plan, {now_ms = d.clock}, sks_skip(d), sks_read, d, d.spare, false, nil, nil, select_fn, sync_fn)
		testing.expect(t, result.status.reason != .None && successor == (Stamp{}))
		if cut != .Sync {testing.expect_value(t, result.status.reason, Reason.Unknown_Commit)}
		if !sks_reopen(t, d) {return}
		want: u32 = 1 if cut == .After_Select else 0
		testing.expect_value(t, d.head.conv.visits, want)
		testing.expect_value(t, d.stamp.revision, previous.revision + u64(want))
		if cut != .Sync {
			outcome, status := review_resolve(&d.owner, d.token, d.header.base.identity, previous.revision, previous.digest, result.revision, result.digest)
			testing.expect_value(t, status.reason, Reason.None)
			testing.expect_value(t, outcome, Resolution.Selected if cut == .After_Select else Resolution.Not_Selected)
		}
	}
}
