#+test
package runstore

import "core:sys/posix"
import "core:testing"
import "core:mem"
import fc "../flowcore"
import rp "../reviewpersist"
import rs "../runstate"

@(private = "file")
RVS_PLAN :: `{"format":"noko-local-v1","id":"rv","entryStepId":"start",
 "nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"}],
 "steps":[{"id":"start","nodeId":"seed"},{"id":"v","nodeId":"ag"},{"id":"r","nodeId":"ag"},{"id":"p","nodeId":"ag"},{"id":"a","nodeId":"ag"}],
 "transitions":[
 {"fromStepId":"start","target":{"kind":"local","toStepId":"v"}},
 {"fromStepId":"v","target":{"kind":"local","toStepId":"r"}},
 {"fromStepId":"r","target":{"kind":"local","toStepId":"a","otherwise":true}},
 {"fromStepId":"r","target":{"kind":"local","toStepId":"p","equals":"x"}},
 {"fromStepId":"p","target":{"kind":"local","toStepId":"a"}}]}`

@(private = "file")
RVS_ORDINARY_PLAN :: `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`

@(private = "file")
Rvs_Blob :: struct {
	ref: rs.Ref,
	data: []u8,
}

// A real private store root, one owner, the review plan and the blob store that
// the result reader resolves by reference.
@(private = "file")
Rvs :: struct {
	test: ^testing.T,
	path: [18]u8,
	a: mem.Allocator,
	directory, root_held: bool,
	root: posix.FD,
	owner: Owner,
	token: u64,
	plan: ^fc.Plan,
	header: rs.Review_Header,
	head, spare: ^rs.Review_Workspace,
	stamp: Stamp,
	clock: u64,
	blobs: [8]Rvs_Blob,
	blob_n, set_len, damage_len: int,
	damage, hide: bool,
}

@(private = "file")
rvs_digest :: proc(n: u8) -> (d: [32]u8) {
	d[0] = n
	return
}

@(private = "file")
rvs_acquire :: proc(t: ^testing.T, d: ^Rvs) -> bool {
	meta, ok := fd_metadata(i32(d.root))
	if !testing.expect(t, ok) {return false}
	d.owner = {}
	status: Status
	d.token, status = acquire(&d.owner, i32(d.root), meta.device, meta.inode)
	return testing.expect(t, d.token != 0 && status.reason == .None)
}

@(private = "file")
rvs_new :: proc(t: ^testing.T) -> (^Rvs, bool) {
	d := rvs_build(t, context.allocator)
	return d, testing.expect(t, d != nil, "review fixture setup")
}

@(private = "file")
rvs_build :: proc(t: ^testing.T, a: mem.Allocator, audit: ^Fixture_Root_Audit = nil) -> ^Rvs {
	d, err := new(Rvs, a)
	if err != nil || d == nil {return nil}
	d.test, d.a = t, a
	published := false
	defer if !published {rvs_free(d, audit)}
	d.path = [18]u8{'.', 'r', 'a', 'v', 'e', 'n', '/', 'r', 'v', 's', '-', 'X', 'X', 'X', 'X', 'X', 'X', 0}
	if !fixture_stage(audit, .Directory) {return nil}
	if posix.mkdtemp(&d.path[0]) == nil {return nil}
	d.directory = true
	if audit != nil {audit.path = d.path}
	if !fixture_stage(audit, .Open) {return nil}
	d.root = posix.open(cstring(&d.path[0]), {.DIRECTORY})
	if d.root < 0 {return nil}
	d.root_held = true
	if audit != nil {audit.fd, audit.path = d.root, d.path}
	if !fixture_stage(audit, .Metadata) {return nil}
	meta, found := fd_metadata(i32(d.root))
	if !found {return nil}
	plan, code := fc.plan_compile(transmute([]u8)string(RVS_PLAN), a)
	if code != .None || plan == nil {return nil}
	d.plan = plan
	d.header = {
		base = {identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 16, deadline_ms = 1000},
		steps = {1, 2, 3, 4}, contract = {0 = 3},
		max_visits = rp.MAX_VISITS, max_equal = rp.MAX_EQUAL, device = 5, inode = 6,
	}
	if !fixture_stage(audit, .Header) {return nil}
	if !rs.review_header_valid(d.header) {return nil}
	work, ready := fixture_workspaces(rs.Review_Workspace, 2, a)
	if !ready {return nil}
	d.head, d.spare = work[0], work[1]
	// A mismatched inode makes the real acquire reject after its duplicate open.
	inode := meta.inode
	if !fixture_stage(audit, .Acquire) {inode ~= 1}
	token, status := acquire(&d.owner, i32(d.root), meta.device, inode)
	d.token = token
	if token == 0 || status.reason != .None {return nil}
	if audit != nil {
		audit.owner_fds = {posix.FD(d.owner.root_fd), posix.FD(d.owner.lock_fd)}
		audit.owner_held = true
	}
	published = true
	return d
}

@(private = "file")
rvs_free :: proc(d: ^Rvs, audit: ^Fixture_Root_Audit = nil) {
	if d.owner.live {
		status := close(&d.owner, d.token)
		testing.expect_value(d.test, status.reason, Reason.None)
		if audit != nil {audit.owner_closed = status.reason == .None && !d.owner.live}
	}
	if d.root_held {
		for name in ([?]cstring{
				"0000000000000007/journal", "0000000000000007/pending",
				"0000000000000008/journal", "0000000000000008/pending",
				"0000000000000009/journal", "0000000000000009/pending",
			}) {
			fixture_unlink(d.test, d.root, name, {})
		}
		for name in ([?]cstring{"0000000000000007", "0000000000000008", "0000000000000009"}) {
			fixture_unlink(d.test, d.root, name, {.REMOVEDIR})
		}
		fixture_unlink(d.test, d.root, "owner.lock", {})
		closed := posix.close(d.root)
		testing.expect_value(d.test, closed, posix.result.OK)
		if audit != nil {
			audit.closes += 1
			audit.closed = closed == .OK
		}
	}
	if d.directory {
		removed := posix.rmdir(cstring(&d.path[0]))
		testing.expect_value(d.test, removed, posix.result.OK)
		if audit != nil {audit.removed = removed == .OK}
	}
	for i in 0..<d.blob_n {delete(d.blobs[i].data)}
	work := [2]^rs.Review_Workspace{d.head, d.spare}
	fixture_free_workspaces(work[:], d.a)
	fc.plan_release(&d.plan)
	free(d, d.a)
}

@(private = "file")
rvs_put :: proc(d: ^Rvs, data: []u8) -> rs.Ref {
	stored := make([]u8, len(data))
	copy(stored, data)
	ref := review_payload_ref(data)
	d.blobs[d.blob_n] = {ref = ref, data = stored}
	d.blob_n += 1
	return ref
}

@(private = "file")
rvs_read :: proc(ctx: rawptr, key: rs.Key, ref: rs.Ref, dst: []u8) -> (n: int, status: Reason) {
	d := cast(^Rvs)ctx
	if d.hide {return 0, .Missing_Result}
	for i in 0..<d.blob_n {
		blob := d.blobs[i]
		if blob.ref != ref {continue}
		if len(dst) < len(blob.data) {return 0, .Bad_Result}
		copy(dst, blob.data)
		if d.damage && (d.damage_len == 0 || d.damage_len == len(blob.data)) {dst[0] ~= 1}
		return len(blob.data), .None
	}
	return 0, .Missing_Result
}

@(private = "file")
rvs_create :: proc(d: ^Rvs) -> Commit_Result {
	result, stamp := review_create(&d.owner, d.token, d.header, d.plan, d.head)
	if result.status.reason == .None {d.stamp = stamp}
	return result
}

@(private = "file")
rvs_step :: proc(d: ^Rvs, command: rs.Review_Command) -> Commit_Result {
	d.clock += 1
	result, successor := review_append(&d.owner, d.token, d.stamp, d.head, d.plan, {now_ms = d.clock}, command, rvs_read, d, d.spare)
	if result.status.reason == .None {
		d.head, d.spare = d.spare, d.head
		d.stamp = successor
	}
	return result
}

@(private = "file")
rvs_op :: proc(d: ^Rvs, op: rs.Review_Op) -> Commit_Result {
	return rvs_step(d, {event = {op = op}})
}

@(private = "file")
rvs_dispatch :: proc(d: ^Rvs, key: rs.Key, claim: u64) -> Commit_Result {
	return rvs_step(d, {event = {op = .Dispatch, key = key, claim = claim}})
}

@(private = "file")
rvs_complete :: proc(d: ^Rvs, key: rs.Key, verdict: fc.Review_Verdict, e: rs.Review_Evidence, set: []u8) -> Commit_Result {
	role, claim, content := d.head.gate.pending, d.head.conv.claim, d.head.gate.revision
	payload := encode_review_payload(role, verdict, key, claim, content, e)
	out := rvs_put(d, payload[:])
	if len(set) > 0 {
		rvs_put(d, set)
		d.set_len = len(set)
	}
	return rvs_step(d, {
		event = {op = .Complete, key = key, claim = claim, content = content, outcome = .Success, verdict = verdict},
		evidence = e, output = out,
	})
}

@(private = "file")
rvs_ok :: proc(t: ^testing.T, result: Commit_Result) -> bool {
	return testing.expect_value(t, result.status.reason, Reason.None)
}

// Reserve and dispatch the pending role, returning its key.
@(private = "file")
rvs_start :: proc(t: ^testing.T, d: ^Rvs) -> (key: rs.Key, ok: bool) {
	if !rvs_ok(t, rvs_op(d, .Reserve)) || !testing.expect_value(t, d.head.active_n, 1) {return {}, false}
	key = d.head.active[0].key
	return key, rvs_ok(t, rvs_dispatch(d, key, d.head.conv.claim))
}

@(private = "file")
rvs_verified :: proc(t: ^testing.T, d: ^Rvs) -> (rs.Review_Evidence, bool) {
	verify := rs.Review_Evidence{input = rvs_digest(1), tree = rvs_digest(20), proof = rvs_digest(21)}
	if !rvs_ok(t, rvs_create(d)) {return {}, false}
	key, started := rvs_start(t, d)
	if !started {return {}, false}
	return verify, rvs_ok(t, rvs_complete(d, key, .Passed, verify, nil))
}

// Create, verify, then a blocking rejection. Seven committed revisions.
@(private = "file")
rvs_to_rejection :: proc(t: ^testing.T, d: ^Rvs) -> bool {
	verify, verified := rvs_verified(t, d)
	if !verified {return false}
	key, started := rvs_start(t, d)
	if !started {return false}
	findings := []rp.Finding{
		{rule = "r2", location = "b/two.odin", severity = .Low, defect = "d2"},
		{rule = "r1", location = "a/one.odin", severity = .High, defect = "d1"},
	}
	set, set_digest, err := rp.canonical_set(findings)
	defer delete(set)
	if !testing.expect_value(t, err, rp.Finding_Error.None) {return false}
	reject := verify
	reject.findings = set_digest
	reject.findings_ref = review_payload_ref(set)
	return rvs_ok(t, rvs_complete(d, key, .Rejected, reject, set)) && testing.expect_value(t, d.stamp.revision, 7)
}

@(private = "file")
rvs_reacquire :: proc(t: ^testing.T, d: ^Rvs) -> bool {
	if d.owner.live {close(&d.owner, d.token)}
	return rvs_acquire(t, d)
}

@(private = "file")
rvs_open_header :: proc(d: ^Rvs, header: rs.Review_Header) -> Status {
	head, stamp, status := review_open(&d.owner, d.token, header, d.plan, rvs_read, d, d.head, d.spare)
	if status.reason != .None {return status}
	if head != d.head {d.head, d.spare = d.spare, d.head}
	d.stamp = stamp
	return status
}

@(private = "file")
rvs_open :: proc(t: ^testing.T, d: ^Rvs) -> bool {
	status := rvs_open_header(d, d.header)
	return testing.expect_value(t, status.reason, Reason.None)
}

@(private = "file")
rvs_reopen :: proc(t: ^testing.T, d: ^Rvs) -> bool {
	return rvs_reacquire(t, d) && rvs_open(t, d)
}

@(private = "file")
rvs_claim :: proc(d: ^Rvs) -> Commit_Result {
	d.clock += 1
	result, successor := review_claim(&d.owner, d.token, d.stamp, d.head, d.plan, {now_ms = d.clock}, d.spare)
	if result.status.reason == .None {
		d.head, d.spare = d.spare, d.head
		d.stamp = successor
	}
	return result
}

@(private = "file")
rvs_recover :: proc(d: ^Rvs) -> Recovery_Result {
	d.clock += 1
	result, successor := review_recover(&d.owner, d.token, d.stamp, d.head, d.plan, {now_ms = d.clock}, d.spare)
	if result.status.reason == .None && result.outcome == .Committed {
		d.head, d.spare = d.spare, d.head
		d.stamp = successor
	}
	return result
}

@(private = "file")
rvs_revision :: proc(d: ^Rvs) -> u64 {
	summary, status := review_inspect(&d.owner, d.token, 7)
	if status.reason != .None {return 0}
	return summary.revision
}

@(test)
review_store_creates_appends_and_reopens :: proc(t: ^testing.T) {
	for stage in ([5]Fixture_Stage{.Directory, .Open, .Metadata, .Header, .Acquire}) {
		audit := Fixture_Root_Audit{fd = -1, refuse = stage}
		candidate := rvs_build(t, context.allocator, &audit)
		testing.expect(t, candidate == nil)
		if candidate != nil {rvs_free(candidate, &audit)}
		testing.expect_value(t, audit.last, stage)
		fixture_check_root(t, audit, stage != .Directory && stage != .Open)
	}
	for at in 1..=6 {
		f := Fixture_Alloc{backing = context.allocator, fail_at = at}
		audit := Fixture_Root_Audit{fd = -1}
		candidate := rvs_build(t, {fixture_allocate, &f}, &audit)
		testing.expect_value(t, candidate != nil, at == 6)
		if candidate != nil {
			result, _ := review_create(&candidate.owner, candidate.token, candidate.header, candidate.plan, candidate.head)
			testing.expect_value(t, result.status.reason, Reason.None)
			rvs_free(candidate, &audit)
		}
		testing.expect_value(t, f.calls, min(at, 5))
		testing.expect(t, f.live == 0 && f.bad == 0)
		fixture_check_root(t, audit, at > 1)
	}

	d, ok := rvs_new(t)
	if !ok {return}
	defer rvs_free(d)
	created := rvs_create(d)
	if !rvs_ok(t, created) {return}
	testing.expect(t, created.revision == 1 && d.stamp.revision == 1 && d.owner.review == d.head && d.owner.workspace == nil && !d.owner.recovery_required)
	kind, kind_status := classify_run(&d.owner, d.token, 7)
	testing.expect(t, kind == .Review && kind_status.reason == .None)

	// Ordinary reads and cursors never accept a review journal.
	_, ordinary := inspect(&d.owner, d.token, d.header.base.identity, 0, {})
	testing.expect(t, ordinary.reason != .None && !d.owner.poisoned)
	_, _, plain := committed(i32(d.root), 7)
	testing.expect(t, plain.reason != .None)

	// Continue the same journal through a verified role.
	key, started := rvs_start(t, d)
	if !started {return}
	verify := rs.Review_Evidence{input = rvs_digest(1), tree = rvs_digest(20), proof = rvs_digest(21)}
	if !rvs_ok(t, rvs_complete(d, key, .Passed, verify, nil)) {return}
	testing.expect(t, d.stamp.revision == 4 && d.head.gate.verified && d.head.gate.pending == .Review)
	live, _ := rs.review_view(d.head)
	digest := d.stamp.digest

	// A reopen in a new acquisition replays the same decision from disk.
	if !rvs_reopen(t, d) {return}
	view, _ := rs.review_view(d.head)
	testing.expect(t, view == live && d.stamp.revision == 4 && d.stamp.digest == digest)
	summary, status := review_inspect(&d.owner, d.token, 7)
	testing.expect(t, status.reason == .None && summary.revision == 4 && summary.digest == digest && summary.claim == 1)
}

@(test)
review_store_reopen_matches_the_live_decision :: proc(t: ^testing.T) {
	d, ok := rvs_new(t)
	if !ok {return}
	defer rvs_free(d)
	if !rvs_to_rejection(t, d) {return}
	live, _ := rs.review_view(d.head)
	revision, digest := d.stamp.revision, d.stamp.digest
	old_stamp := d.stamp
	if !rvs_reacquire(t, d) {return}

	// A cursor from the previous acquisition changes nothing.
	d.clock += 1
	stale, _ := review_append(&d.owner, d.token, old_stamp, d.head, d.plan, {now_ms = d.clock}, {event = {op = .Reserve}}, rvs_read, d, d.spare)
	testing.expect(t, stale.status.reason != .None)
	testing.expect_value(t, rvs_revision(d), 7)

	if !rvs_open(t, d) {return}
	view, _ := rs.review_view(d.head)
	testing.expect(t, view == live && d.stamp.revision == revision && d.stamp.digest == digest)
	testing.expect(t, d.owner.recovery_required && !d.owner.review_claimed && d.owner.review == d.head && d.owner.workspace == nil)
	testing.expect(t, d.head.gate.pending == .Repair && view.visits == 1 && view.streak == 1 && !view.verified && !view.approved)
}

@(test)
review_store_claim_precedes_recovery_and_old_claims_are_stale :: proc(t: ^testing.T) {
	d, ok := rvs_new(t)
	if !ok {return}
	defer rvs_free(d)
	if !rvs_to_rejection(t, d) || !rvs_reopen(t, d) {return}

	// Nothing may commit before the claim, and recovery needs the claim.
	testing.expect_value(t, rvs_op(d, .Reserve).status.reason, Reason.Invalid)
	testing.expect_value(t, rvs_recover(d).status.reason, Reason.Invalid)
	testing.expect_value(t, rvs_revision(d), 7)
	if !rvs_ok(t, rvs_claim(d)) {return}
	testing.expect(t, d.head.conv.claim == 2 && d.owner.review_claimed && d.stamp.revision == 8)
	testing.expect_value(t, rvs_claim(d).status.reason, Reason.Invalid)
	testing.expect_value(t, rvs_op(d, .Reserve).status.reason, Reason.Invalid)

	// No reservation is active, so recovery is idle and writes nothing.
	idle := rvs_recover(d)
	testing.expect(t, idle.status.reason == .None && idle.outcome == .Idle && !d.owner.recovery_required)
	testing.expect_value(t, rvs_revision(d), 8)

	// A reservation issued under claim two is replaced after the next claim.
	if !rvs_ok(t, rvs_op(d, .Reserve)) {return}
	old := d.head.active[0].key
	if !rvs_reopen(t, d) || !rvs_ok(t, rvs_claim(d)) {return}
	recovered := rvs_recover(d)
	testing.expect(t, recovered.status.reason == .None && recovered.outcome == .Committed && !d.owner.recovery_required)
	testing.expect(t, d.head.conv.claim == 3 && d.head.active_n == 1 && d.head.active[0].key != old)
	fresh := d.head.active[0].key

	// A late reply from claim two or the retired key changes nothing.
	before := d.stamp
	testing.expect_value(t, rvs_dispatch(d, old, 2).status.reason, Reason.Stale)
	testing.expect_value(t, rvs_dispatch(d, old, 3).status.reason, Reason.Stale)
	testing.expect_value(t, rvs_dispatch(d, fresh, 2).status.reason, Reason.Stale)
	testing.expect(t, d.stamp == before && rvs_revision(d) == before.revision)
	if !rvs_ok(t, rvs_dispatch(d, fresh, 3)) {return}

	// A dispatched effect without a receipt is uncertain and never resent.
	if !rvs_reopen(t, d) || !rvs_ok(t, rvs_claim(d)) {return}
	frozen := rvs_recover(d)
	testing.expect(t, frozen.status.reason == .None && frozen.outcome == .Committed)
	testing.expect(t, d.head.conv.claim == 4 && d.head.terminal.cause == .Ambiguous && d.head.terminal.uncertain_count == 1)
	testing.expect_value(t, rvs_op(d, .Reserve).status.reason, Reason.Frozen)
}

@(test)
review_store_terminal_reopen_never_claims :: proc(t: ^testing.T) {
	d, ok := rvs_new(t)
	if !ok {return}
	defer rvs_free(d)
	if !rvs_to_rejection(t, d) {return}
	if !rvs_ok(t, rvs_step(d, {event = {op = .Stop, reason = .Internal}})) {return}
	revision, digest := d.stamp.revision, d.stamp.digest
	if !rvs_reopen(t, d) {return}
	testing.expect(t, d.stamp.revision == revision && d.stamp.digest == digest && d.head.terminal.cause == .Internal)
	testing.expect(t, !d.owner.recovery_required && !d.owner.review_claimed)
	testing.expect_value(t, rvs_claim(d).status.reason, Reason.Invalid)
	testing.expect_value(t, rvs_recover(d).status.reason, Reason.Invalid)
	testing.expect_value(t, rvs_op(d, .Reserve).status.reason, Reason.Frozen)
	testing.expect_value(t, rvs_revision(d), revision)
	summary, status := review_inspect(&d.owner, d.token, 7)
	testing.expect(t, status.reason == .None && summary.terminal.cause == .Internal && summary.claim == 1)
}

@(private = "file")
rvs_poke :: proc(fd: posix.FD, offset: u64, value: u8, flip: bool) -> (old: u8, ok: bool) {
	b: [1]u8
	if _, read := transfer_all(i32(fd), b[:], offset, false, native_transfer); !read {return 0, false}
	old = b[0]
	b[0] = old ~ 1 if flip else value
	_, written := transfer_all(i32(fd), b[:], offset, true, native_transfer)
	return old, written
}

@(test)
review_store_rejects_damaged_bytes_and_refs :: proc(t: ^testing.T) {
	d, ok := rvs_new(t)
	if !ok {return}
	defer rvs_free(d)
	if !rvs_to_rejection(t, d) || !rvs_reacquire(t, d) {return}

	// Damaged or missing payloads and finding sets fail with their own codes.
	d.damage = true
	status := rvs_open_header(d, d.header)
	testing.expect(t, status.reason == .Bad_Result && !d.owner.poisoned && d.owner.review == nil && d.head.revision == 0)
	d.damage_len = d.set_len
	status = rvs_open_header(d, d.header)
	testing.expect(t, status.reason == .Bad_Result && d.owner.review == nil)
	d.damage, d.damage_len = false, 0
	d.hide = true
	status = rvs_open_header(d, d.header)
	testing.expect(t, status.reason == .Missing_Result && d.owner.review == nil)
	d.hide = false

	// Damaged journal bytes fail closed, then restore exactly.
	fd := posix.openat(d.root, "0000000000000007/journal", {.RDWR})
	if !testing.expect(t, fd >= 0) {return}
	defer posix.close(fd)
	meta, found := fd_metadata(i32(fd))
	if !testing.expect(t, found) {return}
	spots := [?]u64{
		8, 100, 190, REVIEW_HEADER_BYTES + 20, REVIEW_HEADER_BYTES + 3*REVIEW_FRAME_BYTES + 100,
		REVIEW_HEADER_BYTES + 5*REVIEW_FRAME_BYTES + 600, meta.size - 40, meta.size - 5,
	}
	for spot in spots {
		if _, flipped := rvs_poke(fd, spot, 0, true); !testing.expect(t, flipped) {return}
		status = rvs_open_header(d, d.header)
		testing.expectf(t, status.reason == .Corrupt && d.owner.review == nil && !d.owner.poisoned, "flip at %d gave %v", spot, status.reason)
		if _, restored := rvs_poke(fd, spot, 0, true); !testing.expect(t, restored) {return}
	}
	// An unknown version is not a review journal.
	original, patched := rvs_poke(fd, 8, 2, false)
	testing.expect(t, patched)
	status = rvs_open_header(d, d.header)
	testing.expect_value(t, status.reason, Reason.Corrupt)
	rvs_poke(fd, 8, original, false)
	// A trailing byte is not on a frame boundary.
	extra: [1]u8
	_, extended := transfer_all(i32(fd), extra[:], meta.size, true, native_transfer)
	testing.expect(t, extended)
	status = rvs_open_header(d, d.header)
	testing.expect_value(t, status.reason, Reason.Corrupt)
	testing.expect(t, posix.ftruncate(fd, posix.off_t(meta.size)) == .OK)
	testing.expect_value(t, rvs_open_header(d, d.header).reason, Reason.None)
	testing.expect_value(t, d.stamp.revision, 7)
}

@(test)
review_store_rejects_other_bindings_roles_and_versions :: proc(t: ^testing.T) {
	d, ok := rvs_new(t)
	if !ok {return}
	defer rvs_free(d)
	if !rvs_to_rejection(t, d) || !rvs_reacquire(t, d) {return}

	other := d.header
	other.steps = {2, 1, 3, 4}
	testing.expect_value(t, rvs_open_header(d, other).reason, Reason.Identity_Mismatch)
	other = d.header
	other.contract[0] ~= 1
	testing.expect_value(t, rvs_open_header(d, other).reason, Reason.Identity_Mismatch)
	other = d.header
	other.inode += 1
	testing.expect_value(t, rvs_open_header(d, other).reason, Reason.Identity_Mismatch)
	other = d.header
	other.base.identity.definition[0] ~= 1
	testing.expect_value(t, rvs_open_header(d, other).reason, Reason.Identity_Mismatch)
	other = d.header
	other.base.identity.run_id = 8
	testing.expect_value(t, rvs_open_header(d, other).reason, Reason.Missing)
	testing.expect(t, !d.owner.poisoned && d.owner.review == nil)
	testing.expect_value(t, rvs_open_header(d, d.header).reason, Reason.None)

	// An ordinary journal is not a review journal and the reverse holds too.
	ordinary_plan, code := fc.plan_compile(transmute([]u8)string(RVS_ORDINARY_PLAN), context.allocator)
	if !testing.expect(t, code == .None && ordinary_plan != nil) {return}
	defer fc.plan_release(&ordinary_plan)
	plain := rs.Header{identity = {run_id = 9, definition = {0 = 1}, policy = {0 = 2}}, limit = 1, deadline_ms = 10}
	work, ready := fixture_workspaces(rs.Workspace, 2)
	if !testing.expect(t, ready) {return}
	defer fixture_free_workspaces(work[:], context.allocator)
	defer if d.owner.live {close(&d.owner, d.token)}
	workspace, scratch := work[0], work[1]
	made, _ := create(&d.owner, d.token, plain, {plan = ordinary_plan, identity = plain.identity}, workspace)
	if !testing.expect_value(t, made.status.reason, Reason.None) {return}
	kind, _ := classify_run(&d.owner, d.token, 9)
	testing.expect(t, kind == .Ordinary)
	other_hdr := d.header
	other_hdr.base.identity.run_id = 9
	testing.expect_value(t, rvs_open_header(d, other_hdr).reason, Reason.Corrupt)
	taken, _ := review_create(&d.owner, d.token, other_hdr, d.plan, d.head)
	testing.expect_value(t, taken.status.reason, Reason.Stale)
	testing.expect(t, d.head.revision == 0)

	// The ordinary rebuild refuses the review journal and leaves it intact.
	expected := rs.Header{identity = d.header.base.identity, limit = 16, deadline_ms = 1000}
	_, _, refused := rebuild(&d.owner, d.token, expected, {plan = d.plan, identity = expected.identity}, 0, {}, nil, nil, workspace, scratch)
	testing.expect(t, refused.reason != .None && !d.owner.poisoned)
	testing.expect_value(t, rvs_open_header(d, d.header).reason, Reason.None)
	testing.expect_value(t, d.stamp.revision, 7)
}

@(private = "file")
rvs_select_lost :: proc "contextless" (dir, pinned: i32) -> Reason {
	return .IO
}

@(private = "file")
rvs_select_acknowledgement_lost :: proc "contextless" (dir, pinned: i32) -> Reason {
	if native_select(dir, pinned) != .None {return .IO}
	return .IO
}

@(private = "file")
rvs_sync_failed :: proc "contextless" (fd: i32) -> Reason {
	return .IO
}

@(private = "file")
rvs_present :: proc(d: ^Rvs, name: cstring) -> bool {
	info: posix.stat_t
	return posix.fstatat(d.root, name, &info, {.SYMLINK_NOFOLLOW}) == .OK
}

@(private = "file")
rvs_interrupted :: proc(d: ^Rvs, command: rs.Review_Command, select_fn: Select_Fn, sync_fn: Sync_Fn) -> (Commit_Result, Stamp) {
	d.clock += 1
	return review_append_internal(&d.owner, d.token, d.stamp, d.head, d.plan, {now_ms = d.clock}, command, rvs_read, d, d.spare, false, nil, nil, select_fn, sync_fn)
}

@(test)
review_store_resolves_an_interrupted_append :: proc(t: ^testing.T) {
	d, ok := rvs_new(t)
	if !ok {return}
	defer rvs_free(d)
	if _, verified := rvs_verified(t, d); !verified {return}
	before := d.stamp
	testing.expect_value(t, before.revision, 4)
	reserve := rs.Review_Command{event = {op = .Reserve}}

	// The rename never happened. The head stays authoritative after reopen.
	lost, successor := rvs_interrupted(d, reserve, rvs_select_lost, nil)
	testing.expect(t, lost.status.reason == .Unknown_Commit && successor == (Stamp{}) && d.owner.poisoned && d.owner.review == nil)
	testing.expect(t, lost.revision == 5 && lost.digest != (Digest{}))
	testing.expect(t, rvs_present(d, "0000000000000007/pending"))
	testing.expect_value(t, rvs_op(d, .Reserve).status.reason, Reason.Ownership_Lost)
	if !rvs_reacquire(t, d) {return}
	outcome, status := review_resolve(&d.owner, d.token, d.header.base.identity, before.revision, before.digest, lost.revision, lost.digest)
	testing.expect(t, outcome == .Not_Selected && status.reason == .None && status.revision == 4)
	conflict, _ := review_resolve(&d.owner, d.token, d.header.base.identity, before.revision, Digest{0 = 1}, lost.revision, lost.digest)
	testing.expect(t, conflict == .Conflict)
	if !rvs_open(t, d) || !rvs_ok(t, rvs_claim(d)) {return}
	testing.expect(t, rvs_recover(d).outcome == .Idle)

	// A synchronization failure leaves the head and the owner usable.
	failed, _ := rvs_interrupted(d, reserve, nil, rvs_sync_failed)
	testing.expect(t, failed.status.reason == .IO && !d.owner.poisoned && d.owner.review == d.head)
	testing.expect(t, rvs_present(d, "0000000000000007/pending") && rvs_revision(d) == 5)

	// The next commit disposes of the abandoned staging entry first.
	if !rvs_ok(t, rvs_step(d, reserve)) {return}
	testing.expect(t, !rvs_present(d, "0000000000000007/pending") && d.stamp.revision == 6 && d.head.active_n == 1)

	// The rename happened but the acknowledgement was lost.
	if !rvs_reopen(t, d) || !rvs_ok(t, rvs_claim(d)) {return}
	testing.expect(t, rvs_recover(d).outcome == .Committed && d.head.conv.claim == 3)
	before = d.stamp
	key := d.head.active[0].key
	dispatch := rs.Review_Command{event = {op = .Dispatch, key = key, claim = 3}}
	acked, _ := rvs_interrupted(d, dispatch, rvs_select_acknowledgement_lost, nil)
	testing.expect_value(t, acked.status.reason, Reason.Unknown_Commit)
	testing.expect(t, d.owner.poisoned)
	if !rvs_reacquire(t, d) {return}
	selected, selected_status := review_resolve(&d.owner, d.token, d.header.base.identity, before.revision, before.digest, acked.revision, acked.digest)
	testing.expect(t, selected == .Selected && selected_status.reason == .None && selected_status.revision == acked.revision)
	if !rvs_open(t, d) {return}
	testing.expect(t, d.stamp.revision == acked.revision && d.stamp.digest == acked.digest)
	testing.expect(t, d.head.active_n == 1 && d.head.active[0].phase == .Dispatched)
}

@(test)
review_store_resolves_an_interrupted_create :: proc(t: ^testing.T) {
	d, ok := rvs_new(t)
	if !ok {return}
	defer rvs_free(d)

	// The rename never happened. The reserved ID stays fenced and incomplete.
	lost, stamp := review_create_internal(&d.owner, d.token, d.header, d.plan, d.head, nil, nil, rvs_select_lost, nil)
	testing.expect(t, lost.status.reason == .Unknown_Commit && stamp == (Stamp{}) && d.owner.poisoned && d.head.revision == 0)
	testing.expect(t, lost.revision == 1 && lost.digest != (Digest{}))
	if !rvs_reacquire(t, d) {return}
	outcome, status := review_resolve_initial(&d.owner, d.token, d.header.base.identity, lost.digest)
	testing.expect(t, outcome == .Unresolved && status.reason == .Incomplete)
	again, _ := review_create(&d.owner, d.token, d.header, d.plan, d.head)
	testing.expect_value(t, again.status.reason, Reason.Stale)

	// The rename happened and was not acknowledged.
	second := d.header
	second.base.identity.run_id = 8
	acked, _ := review_create_internal(&d.owner, d.token, second, d.plan, d.head, nil, nil, rvs_select_acknowledgement_lost, nil)
	testing.expect_value(t, acked.status.reason, Reason.Unknown_Commit)
	if !rvs_reacquire(t, d) {return}
	selected, selected_status := review_resolve_initial(&d.owner, d.token, second.base.identity, acked.digest)
	testing.expect(t, selected == .Selected && selected_status.reason == .None && selected_status.revision == 1)
	conflict, _ := review_resolve_initial(&d.owner, d.token, second.base.identity, Digest{0 = 1})
	testing.expect(t, conflict == .Conflict)
	status = rvs_open_header(d, second)
	testing.expect(t, status.reason == .None && d.stamp.revision == 1 && d.stamp.digest == acked.digest)
	testing.expect(t, d.owner.recovery_required && d.head.conv.claim == 1)
}

@(private = "file")
rvs_refused_allocator :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	return nil, .Out_Of_Memory
}

@(private = "file")
rvs_inert :: proc(t: ^testing.T, pin: ^Review_Pin, what: string) {
	// A pin that is not empty may name closed numbers and freed bytes: stop
	// before anything releases it.
	if !testing.expectf(t, pin.dir == -1 && pin.fd == -1 && pin.data == nil, "%s: dir %d fd %d, %d bytes", what, pin.dir, pin.fd, len(pin.data)) {return}
	release := Release_Fixture{}
	testing.expectf(t, review_pin_release(pin, release_fixture, &release) && release.calls == 0, "%s: an empty pin released something", what)
}

// A refused pin holds no number and no storage, a granted one owns exactly its
// two descriptors and bytes.
@(test)
review_pin_open_publishes_only_a_checked_pin :: proc(t: ^testing.T) {
	d, ok := rvs_new(t)
	if !ok {return}
	defer rvs_free(d)
	if !rvs_ok(t, rvs_create(d)) {return}

	pin, status := review_pin_open(&d.owner, d.token, 7, nil, nil)
	testing.expect(t, status.reason == .None && pin.dir >= 0 && pin.fd >= 0 && len(pin.data) == REVIEW_HEADER_BYTES + SEAL_BYTES)
	release := Release_Fixture{}
	testing.expect(t, review_pin_release(&pin, release_fixture, &release) && release.calls == 2)
	testing.expect(t, pin.dir == -1 && pin.fd == -1 && pin.data == nil)

	saved := context.allocator
	context.allocator = {procedure = rvs_refused_allocator}
	pin, status = review_pin_open(&d.owner, d.token, 7, nil, nil)
	context.allocator = saved
	testing.expect_value(t, status.reason, Reason.IO)
	rvs_inert(t, &pin, "allocation")

	// The bytes are read before the envelope fails.
	fd := posix.openat(d.root, "0000000000000007/journal", {.RDWR})
	if !testing.expect(t, fd >= 0) {return}
	_, poked := rvs_poke(fd, 20, 1, true)
	posix.close(fd)
	if !testing.expect(t, poked) {return}
	pin, status = review_pin_open(&d.owner, d.token, 7, nil, nil)
	testing.expect_value(t, status.reason, Reason.Corrupt)
	rvs_inert(t, &pin, "envelope")

	// Only the run directory has been acquired.
	testing.expect(t, posix.unlinkat(d.root, "0000000000000007/journal", {}) == .OK)
	pin, status = review_pin_open(&d.owner, d.token, 7, nil, nil)
	testing.expect_value(t, status.reason, Reason.Incomplete)
	rvs_inert(t, &pin, "directory")
}

// A read whose pin does not close publishes no head, stamp, summary, kind or
// resolution. An earlier failure keeps its reason.
@(test)
review_reads_settle_their_pin_before_publishing :: proc(t: ^testing.T) {
	d, ok := rvs_new(t)
	if !ok {return}
	defer rvs_free(d)
	if _, verified := rvs_verified(t, d); !verified {return}
	before := d.stamp
	if !rvs_ok(t, rvs_step(d, {event = {op = .Reserve}})) {return}
	after := d.stamp
	identity := d.header.base.identity

	for mask in u8(1) ..= 3 {
		release := Release_Fixture{fail = mask}
		summary, status := review_inspect_through(&d.owner, d.token, 7, 0, {}, nil, nil, release_fixture, &release)
		testing.expectf(t, status.reason == .IO && status.revision == 0 && summary == (Review_Summary{}) && release.calls == 2, "inspect %d: %v", mask, status.reason)

		release = {fail = mask}
		summary, status = review_inspect_through(&d.owner, d.token, 7, after.revision, after.digest, nil, nil, release_fixture, &release)
		testing.expectf(t, status.reason == .IO && status.revision == 0 && summary == (Review_Summary{}) && release.calls == 2, "checkpoint %d: %v", mask, status.reason)

		release = {fail = mask}
		summary, status = review_inspect_through(&d.owner, d.token, 7, after.revision, Digest{0 = 1}, nil, nil, release_fixture, &release)
		testing.expectf(t, status.reason == .Stale && release.calls == 2, "stale %d: %v", mask, status.reason)

		release = {fail = mask}
		kind, classified := classify_run_through(&d.owner, d.token, 7, release_fixture, &release)
		testing.expectf(t, kind == .Unknown && classified.reason == .IO && release.calls == 2, "classify %d: %v", mask, classified.reason)

		release = {fail = mask}
		outcome, resolved := review_resolve_through(&d.owner, d.token, identity, before.revision, before.digest, after.revision, after.digest, nil, nil, release_fixture, &release)
		testing.expectf(t, outcome == .Unresolved && resolved.reason == .IO && resolved.revision == 0 && release.calls == 2, "resolve %d: %v", mask, resolved.reason)

		release = {fail = mask}
		outcome, resolved = review_resolve_initial_through(&d.owner, d.token, identity, before.digest, nil, nil, release_fixture, &release)
		testing.expectf(t, outcome == .Unresolved && resolved.reason == .IO && resolved.revision == 0 && release.calls == 2, "initial %d: %v", mask, resolved.reason)

		release = {fail = mask}
		head, stamp, opened := review_open_through(&d.owner, d.token, d.header, d.plan, rvs_read, d, d.head, d.spare, nil, nil, release_fixture, &release)
		testing.expectf(t, head == nil && stamp == (Stamp{}) && opened.reason == .IO && opened.revision == 0 && release.calls == 2, "open %d: %v", mask, opened.reason)
		testing.expectf(t, d.owner.review == nil && d.owner.active_stamp == (Stamp{}) && d.head.revision == 0 && d.spare.revision == 0 && !d.owner.poisoned, "open %d kept state", mask)
		if !rvs_open(t, d) {return}
	}

	kind, classified := classify_run(&d.owner, d.token, 7)
	testing.expect(t, kind == .Review && classified.reason == .None)
	outcome, resolved := review_resolve(&d.owner, d.token, identity, before.revision, before.digest, after.revision, after.digest)
	testing.expect(t, outcome == .Selected && resolved.reason == .None && resolved.revision == after.revision)
}

@(private = "file")
Rvs_Read :: enum {Inspect, Inspect_At, Resolve_Initial, Resolve}

// One of the four public readers with otherwise valid inputs.
@(private = "file")
rvs_read_with :: proc(d: ^Rvs, which: Rvs_Read, token: u64, before, after: Stamp) -> Status {
	identity := d.header.base.identity
	status: Status
	switch which {
	case .Inspect: _, status = review_inspect(&d.owner, token, 7)
	case .Inspect_At: _, status = review_inspect_at(&d.owner, token, 7, after.revision, after.digest)
	case .Resolve_Initial: _, status = review_resolve_initial(&d.owner, token, identity, before.digest)
	case .Resolve: _, status = review_resolve(&d.owner, token, identity, before.revision, before.digest, after.revision, after.digest)
	}
	return status
}

// A stale generation is refused without touching the owner it does not hold. A
// lock that was really replaced still revokes it.
@(test)
review_reads_with_a_stale_generation_keep_the_owner :: proc(t: ^testing.T) {
	d, ok := rvs_new(t)
	if !ok {return}
	defer rvs_free(d)
	if _, verified := rvs_verified(t, d); !verified {return}
	before := d.stamp
	if !rvs_ok(t, rvs_step(d, {event = {op = .Reserve}})) {return}
	after := d.stamp
	head, active := d.owner.review, d.owner.active_stamp

	for which in Rvs_Read {
		status := rvs_read_with(d, which, d.token + 1, before, after)
		testing.expectf(t, status.reason == .Ownership_Lost, "%v stale: %v", which, status.reason)
		testing.expectf(t, !d.owner.poisoned && d.owner.review == head && d.owner.active_stamp == active, "%v revoked", which)
		status = rvs_read_with(d, which, d.token, before, after)
		testing.expectf(t, status.reason == .None, "%v follow-up: %v", which, status.reason)
	}

	// Bad arguments keep their own reason, with a stale generation too.
	_, numbered := review_inspect(&d.owner, d.token + 1, 0)
	testing.expect_value(t, numbered.reason, Reason.Invalid)
	_, ordered := review_resolve(&d.owner, d.token + 1, d.header.base.identity, 2, before.digest, 2, after.digest)
	testing.expect_value(t, ordered.reason, Reason.Invalid)
	testing.expect(t, !d.owner.poisoned && d.owner.review == head)

	for which in Rvs_Read {
		if !testing.expect(t, posix.renameat(d.root, "owner.lock", d.root, "lock.aside") == .OK) {return}
		fd := posix.openat(d.root, "owner.lock", {.CREAT, .EXCL, .RDWR}, transmute(posix.mode_t)u16(0o600))
		if !testing.expect(t, fd >= 0) {return}
		posix.close(fd)
		status := rvs_read_with(d, which, d.token, before, after)
		testing.expectf(t, status.reason == .Ownership_Lost && d.owner.poisoned && d.owner.review == nil, "%v kept a lost lock: %v", which, status.reason)
		if !testing.expect(t, posix.renameat(d.root, "lock.aside", d.root, "owner.lock") == .OK) {return}
		if !rvs_reopen(t, d) {return}
	}
}

// A review create releases the writer, the pinned candidate and the directory; an
// append the writer, the pin, the previous image and the directory.
@(test)
review_publication_release_failures_keep_the_decision_and_reach_owner_close :: proc(t: ^testing.T) {
	for k in 2 ..= 3 {
		d, ok := rvs_new(t)
		if !ok {return}
		defer rvs_free(d)
		fault: Release_Count
		late_arm(&d.owner, &fault, k)
		if !rvs_ok(t, rvs_create(d)) {return}
		testing.expect(t, fault.calls == 3 && d.owner.cleanup_failed)
		d.owner.release_probe = {}
		testing.expect_value(t, close(&d.owner, d.token).reason, Reason.IO)
		if !rvs_reopen(t, d) {return}
		testing.expect_value(t, d.head.revision, 1)
	}
	for k in 2 ..= 4 {
		d, ok := rvs_new(t)
		if !ok {return}
		defer rvs_free(d)
		if !rvs_ok(t, rvs_create(d)) {return}
		fault: Release_Count
		late_arm(&d.owner, &fault, k)
		if !rvs_ok(t, rvs_op(d, .Reserve)) {return}
		testing.expect(t, fault.calls == 4 && d.owner.cleanup_failed)
		revision, digest := d.stamp.revision, d.stamp.digest
		d.owner.release_probe = {}
		testing.expect_value(t, close(&d.owner, d.token).reason, Reason.IO)
		if !rvs_reopen(t, d) {return}
		testing.expect(t, d.stamp.revision == revision && d.stamp.digest == digest && d.head.active_n == 1)
	}
}
