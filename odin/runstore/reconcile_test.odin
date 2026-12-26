#+test
package runstore

import rs "../runstate"
import fc "../flowcore"
import "core:sys/posix"
import "core:testing"
import "core:mem"
import "core:os"
import "core:fmt"
import "core:strings"

V2_SINGLE :: `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`

@(private)
v2_header :: proc() -> rs.Header {
	return rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 8, deadline_ms = 1000000}
}

// Build an image in memory with chosen header, frame and seal contracts. The
// frame at mixed_at uses the opposite contract and the chain continues past it.
@(private)
v2_build_image :: proc(header: rs.Header, header_contract: Contract, records: []rs.Record, frame_contract: Contract, mixed_at: int, seal_contract: Contract) -> (data: []u8, ok: bool) {
	hb, valid := encode_header(header, header_contract)
	if !valid {return nil, false}
	data = make([]u8, HEADER_BYTES+len(records)*FRAME_BYTES+SEAL_BYTES)
	copy(data, hb[:])
	digest: Digest
	copy(digest[:], hb[112:144])
	for rec, i in records {
		body := write_record_body(rec)
		contract := frame_contract
		if i == mixed_at {contract = .V1 if frame_contract == .V2 else .V2}
		frame, next, framed := encode_frame_envelope(body[:], digest, contract)
		if !framed {delete(data); return nil, false}
		copy(data[HEADER_BYTES+i*FRAME_BYTES:], frame[:])
		digest = next
	}
	seal, sealed := encode_seal(u64(len(records))+1, digest, seal_contract)
	if !sealed {delete(data); return nil, false}
	copy(data[len(data)-SEAL_BYTES:], seal[:])
	return data, true
}

// Reserve, Dispatch and the reconcile decision for one literal step.
@(private)
v2_records :: proc(t: ^testing.T, plan: ^fc.Plan, h: rs.Header) -> (records: [3]rs.Record, ok: bool) {
	work, ready := fixture_workspaces(rs.Workspace, 2)
	if !testing.expect(t, ready) {return}
	defer fixture_free_workspaces(work[:], context.allocator)
	a, b := work[0], work[1]
	if !testing.expect(t, rs.create_v2(a, plan, h)) {return}
	current, scratch := a, b
	for i in 0..<2 {
		cmd := rs.Command{event = {op = .Reserve}}
		if i == 1 {cmd = rs.Command{event = {op = .Dispatch, key = current.active[0].key}}}
		d := rs.prepare(current, plan, h.identity, current.revision, {now_ms = 1}, cmd, scratch)
		if !testing.expect_value(t, d.status, rs.Status.Prepared) {return}
		records[i] = d.record
		current, scratch = scratch, current
	}
	key := current.active[0].key
	hd, valid := header_digest(h, .V2)
	if !testing.expect(t, valid) {return}
	ev := rs.Evidence{header_digest = hd, id = rs.operation_id(hd, key), key = key, dispatch_revision = 3}
	d, verdict := rs.reconcile_failure(current, plan, h.identity, current.revision, {now_ms = 2}, ev, scratch)
	if !testing.expect(t, verdict == .Accepted && d.status == .Prepared) {return}
	records[2] = d.record
	return records, true
}

@(test)
v2_codec_keeps_version_one_bytes_and_separates_versions :: proc(t: ^testing.T) {
	h := v2_header()
	one, ok1 := encode_header(h)
	same, _ := encode_header(h, .V1)
	two, ok2 := encode_header(h, .V2)
	testing.expect(t, ok1 && ok2 && one == same && one != two)
	testing.expect_value(t, string(one[:8]), "NOKORUN1")
	testing.expect_value(t, string(two[:8]), "NOKORUN2")
	d1, _ := header_digest(h, .V1)
	d2, _ := header_digest(h, .V2)
	testing.expect(t, d1 != d2)
	_, ok := decode_header(one[:])
	testing.expect(t, ok)
	_, ok = decode_header(two[:])
	testing.expect(t, !ok)
	got, contract, any_ok := decode_header_any(two[:])
	testing.expect(t, any_ok && contract == .V2 && got == h)
	_, contract, any_ok = decode_header_any(one[:])
	testing.expect(t, any_ok && contract == .V1)
	// A version two tag on a version one number fails even with a valid hash.
	forged := two
	copy(forged[:8], "NOKORUN1")
	digest := hash_bytes(forged[:112])
	copy(forged[112:], digest[:])
	_, _, any_ok = decode_header_any(forged[:])
	testing.expect(t, !any_ok)
	forged = two
	forged[8] = 1
	digest = hash_bytes(forged[:112])
	copy(forged[112:], digest[:])
	_, _, any_ok = decode_header_any(forged[:])
	testing.expect(t, !any_ok)

	body: [1042]u8
	frame1, _, _ := encode_frame_envelope(body[:], {})
	frame2, _, _ := encode_frame_envelope(body[:], {}, .V2)
	testing.expect(t, frame1 != frame2)
	_, good := verify_frame_envelope(frame2[:], {})
	testing.expect(t, !good)
	_, good = verify_frame_envelope(frame1[:], {}, .V2)
	testing.expect(t, !good)
	_, good = verify_frame_envelope(frame2[:], {}, .V2)
	testing.expect(t, good)
	size, _ := image_size(1)
	seal2, _ := encode_seal(1, {}, .V2)
	_, _, good = decode_seal(seal2[:], size)
	testing.expect(t, !good)
	_, _, good = decode_seal(seal2[:], size, .V2)
	testing.expect(t, good)
}

@(test)
v2_images_reject_mixed_versions_and_forged_decisions :: proc(t: ^testing.T) {
	plan, code := fc.plan_compile(transmute([]u8)string(V2_SINGLE), context.allocator)
	if !testing.expect(t, code == .None && plan != nil) {return}
	defer fc.plan_release(&plan)
	h := v2_header()
	records, ok := v2_records(t, plan, h)
	if !ok {return}
	work, ready := fixture_workspaces(rs.Workspace, 2)
	if !testing.expect(t, ready) {return}
	defer fixture_free_workspaces(work[:], context.allocator)
	a, b := work[0], work[1]

	good, built := v2_build_image(h, .V2, records[:], .V2, -1, .V2)
	if !testing.expect(t, built) {return}
	defer delete(good)
	_, summary, valid := validate_image_envelope(good, 0, {})
	testing.expect(t, valid && summary.contract == .V2 && summary.revision == 4 && summary.terminal.cause == .Failed)
	head, replayed, reason := replay_image(good, h, plan, 0, {}, nil, nil, a, b)
	testing.expect(t, reason == .None && head != nil && replayed.contract == .V2)
	if head != nil {
		testing.expect(t, head.pause_uncertain && head.terminal.cause == .Failed && head.terminal.uncertain_count == 1)
	}

	// Each mixed or foreign form is rejected before any record is applied.
	Case :: struct {name: string, header, frames, seal: Contract, mixed_at: int, count: int}
	cases := [?]Case{
		{"v1 frames under v2 header", .V2, .V1, .V2, -1, 3},
		{"v2 frames under v1 header", .V1, .V2, .V1, -1, 3},
		{"v1 seal under v2 header", .V2, .V2, .V1, -1, 3},
		{"v2 seal under v1 header", .V1, .V1, .V2, -1, 3},
		{"one v1 frame inside v2 history", .V2, .V2, .V2, 1, 3},
		{"one v2 frame inside v1 history", .V1, .V1, .V1, 0, 2},
		{"reconcile record in v1 history", .V1, .V1, .V1, -1, 3},
	}
	for c in cases {
		data, made := v2_build_image(h, c.header, records[:c.count], c.frames, c.mixed_at, c.seal)
		if !testing.expect(t, made) {continue}
		_, _, accepted := validate_image_envelope(data, 0, {})
		testing.expectf(t, !accepted, "%s", c.name)
		_, _, reason = replay_image(data, h, plan, 0, {}, nil, nil, a, b)
		testing.expectf(t, reason != .None, "%s replay", c.name)
		delete(data)
	}

	// Version one history without the reconcile record still replays as v1.
	legacy, legacy_built := v2_build_image(h, .V1, records[:2], .V1, -1, .V1)
	if !testing.expect(t, legacy_built) {return}
	defer delete(legacy)
	head, replayed, reason = replay_image(legacy, h, plan, 0, {}, nil, nil, a, b)
	testing.expect(t, reason == .None && head != nil && replayed.contract == .V1 && !head.pause_uncertain)

	// A well framed decision for a key that was never dispatched fails replay.
	forged := records
	forged[2].event.key.attempt += 1
	data, made := v2_build_image(h, .V2, forged[:], .V2, -1, .V2)
	if !testing.expect(t, made) {return}
	defer delete(data)
	_, _, accepted := validate_image_envelope(data, 0, {})
	testing.expect(t, accepted)
	_, _, reason = replay_image(data, h, plan, 0, {}, nil, nil, a, b)
	testing.expect(t, reason != .None)
}

// Reserve, Dispatch and the live loss event for one literal step.
@(private)
v2_loss_records :: proc(t: ^testing.T, plan: ^fc.Plan, h: rs.Header) -> (records: [3]rs.Record, ok: bool) {
	work, ready := fixture_workspaces(rs.Workspace, 2)
	if !testing.expect(t, ready) {return}
	defer fixture_free_workspaces(work[:], context.allocator)
	a, b := work[0], work[1]
	if !testing.expect(t, rs.create_v2(a, plan, h)) {return}
	current, scratch := a, b
	for i in 0..<3 {
		cmd := rs.Command{event = {op = .Reserve}}
		if i == 1 {cmd = rs.Command{event = {op = .Dispatch, key = current.active[0].key}}}
		if i == 2 {cmd = rs.Command{event = {op = .Loss, key = current.active[0].key, outcome = .Lost}}}
		d := rs.prepare(current, plan, h.identity, current.revision, {now_ms = 1}, cmd, scratch)
		if !testing.expect_value(t, d.status, rs.Status.Prepared) {return}
		records[i] = d.record
		current, scratch = scratch, current
	}
	return records, true
}

@(test)
v2_loss_event_has_versioned_wire_form_and_replays :: proc(t: ^testing.T) {
	plan, code := fc.plan_compile(transmute([]u8)string(V2_SINGLE), context.allocator)
	if !testing.expect(t, code == .None && plan != nil) {return}
	defer fc.plan_release(&plan)
	h := v2_header()
	records, ok := v2_loss_records(t, plan, h)
	if !ok {return}
	work, ready := fixture_workspaces(rs.Workspace, 2)
	if !testing.expect(t, ready) {return}
	defer fixture_free_workspaces(work[:], context.allocator)
	a, b := work[0], work[1]

	// The body codec accepts the tag only under the version two contract.
	body := write_record_body(records[2])
	testing.expect_value(t, body[96], u8(11))
	got, v2_ok := read_record_body(body[:], .V2)
	testing.expect(t, v2_ok && got == records[2])
	_, v1_ok := read_record_body(body[:])
	testing.expect(t, !v1_ok)

	good, built := v2_build_image(h, .V2, records[:], .V2, -1, .V2)
	if !testing.expect(t, built) {return}
	defer delete(good)
	_, summary, valid := validate_image_envelope(good, 0, {})
	testing.expect(t, valid && summary.contract == .V2 && summary.revision == 4 && summary.terminal.cause == .None)
	head, _, reason := replay_image(good, h, plan, 0, {}, nil, nil, a, b)
	testing.expect(t, reason == .None && head != nil)
	if head != nil {
		testing.expect(t, head.pause_uncertain && head.active_n == 1 && head.active[0].lost)
		testing.expect_value(t, rs.project(head), rs.Projection.Paused_Uncertain)
	}

	// A version one image never carries a loss, however it is framed.
	legacy, legacy_built := v2_build_image(h, .V1, records[:], .V1, -1, .V1)
	if !testing.expect(t, legacy_built) {return}
	defer delete(legacy)
	_, _, accepted := validate_image_envelope(legacy, 0, {})
	testing.expect(t, !accepted)
	_, _, reason = replay_image(legacy, h, plan, 0, {}, nil, nil, a, b)
	testing.expect(t, reason != .None)

	check :: proc(t: ^testing.T, h: rs.Header, plan: ^fc.Plan, a, b: ^rs.Workspace, name: string, recs: []rs.Record, envelope_ok: bool) {
		data, made := v2_build_image(h, .V2, recs, .V2, -1, .V2)
		if !testing.expect(t, made) {return}
		defer delete(data)
		_, _, seen := validate_image_envelope(data, 0, {})
		testing.expectf(t, seen == envelope_ok, "%s envelope", name)
		_, _, why := replay_image(data, h, plan, 0, {}, nil, nil, a, b)
		testing.expectf(t, why != .None, "%s replay", name)
	}

	// Wrong outcome or a stop reason fails the canonical check.
	wrong := records
	wrong[2].event.outcome = .Failed
	check(t, h, plan, a, b, "failed outcome", wrong[:], false)
	wrong = records
	wrong[2].event.reason = .Cancel
	check(t, h, plan, a, b, "stop reason", wrong[:], false)
	wrong = records
	wrong[2].event.key = {}
	check(t, h, plan, a, b, "no key", wrong[:], false)
	// Canonical but semantically forged decisions fail replay.
	wrong = records
	wrong[2].event.key.attempt += 1
	check(t, h, plan, a, b, "foreign attempt", wrong[:], true)
	// A repeated loss is stale and leaves no second fact.
	repeated: [4]rs.Record
	copy(repeated[:3], records[:])
	repeated[3] = records[2]
	repeated[3].expected, repeated[3].revision = 4, 5
	check(t, h, plan, a, b, "repeated loss", repeated[:], true)
}

// One real store with a live owner. The owner holds a self pointer, so the
// rig is initialized in place and never copied.
@(private)
V2_Rig :: struct {
	test: ^testing.T,
	owner: Owner,
	token: u64,
	root: posix.FD,
	root_held: bool,
	path: [18]u8,
	a_allocator: mem.Allocator,
	meta: Metadata,
	plan: ^fc.Plan,
	h: rs.Header,
	binding: Binding,
	a, b, head, scratch: ^rs.Workspace,
	stamp: Stamp,
}

@(private)
v2_start :: proc(t: ^testing.T, r: ^V2_Rig, json: string, contract: Contract) -> bool {
	return testing.expect(t, v2_build(t, r, json, contract, context.allocator), "V2 fixture setup")
}

@(private)
v2_hold_root :: proc(t: ^testing.T, r: ^V2_Rig, prefix: string, a: mem.Allocator,
	audit: ^Fixture_Root_Audit = nil) -> bool {
	root, meta, ok := coverage_root(t, &r.owner, &r.token, prefix, &r.path, audit)
	if !ok {return false}
	r.test, r.root, r.root_held, r.meta, r.a_allocator = t, root, true, meta, a
	if audit != nil {
		audit.fd = root
		audit.path = r.path
		audit.owner_fds = {posix.FD(r.owner.root_fd), posix.FD(r.owner.lock_fd)}
		audit.owner_held = true
	}
	return true
}

@(private)
v2_build :: proc(t: ^testing.T, r: ^V2_Rig, json: string, contract: Contract, a: mem.Allocator,
	audit: ^Fixture_Root_Audit = nil) -> bool {
	if !v2_hold_root(t, r, "v2r", a, audit) {return false}
	published := false
	defer if !published {v2_finish(r, audit)}
	plan, code := fc.plan_compile(transmute([]u8)json, a)
	if code != .None || plan == nil {return false}
	r.plan = plan
	r.h = v2_header()
	r.binding = Binding{plan = plan, identity = r.h.identity, contract = contract}
	work, ready := fixture_workspaces(rs.Workspace, 2, a)
	if !ready {return false}
	r.a, r.b = work[0], work[1]
	if !fixture_stage(audit, .Create) {return false}
	created, stamp := create(&r.owner, r.token, r.h, r.binding, r.a)
	if created.status.reason != .None {return false}
	r.head, r.scratch, r.stamp = r.a, r.b, stamp
	published = true
	return true
}

@(private)
Fixture_Stage :: enum {None, Directory, Open, Metadata, Shape, Header, Acquire, Create}

@(private)
fixture_stage :: proc(audit: ^Fixture_Root_Audit, stage: Fixture_Stage) -> bool {
	if audit == nil {return true}
	audit.last = stage
	return audit.refuse != stage
}

@(private)
Fixture_Root_Audit :: struct {
	refuse, last: Fixture_Stage,
	owner_fds: [2]posix.FD,
	owner_held, owner_closed: bool,
	fd: posix.FD,
	path: [18]u8,
	closes: int,
	closed, removed: bool,
}

@(private)
fixture_check_root :: proc(t: ^testing.T, audit: Fixture_Root_Audit, held: bool) {
	testing.expect_value(t, audit.closes, int(held))
	if held {
		testing.expect(t, audit.closed && audit.removed)
		testing.expect(t, posix.fcntl(audit.fd, .GETFL) < 0 && posix.errno() == .EBADF)
	}
	path := audit.path
	if path[0] != 0 {
		testing.expect(t, audit.removed && posix.access(cstring(&path[0]), {}) != .OK && posix.errno() == .ENOENT)
	}
	if audit.owner_held {
		testing.expect(t, audit.owner_closed)
		for fd in audit.owner_fds {
			testing.expect(t, posix.fcntl(fd, .GETFL) < 0 && posix.errno() == .EBADF)
		}
	}
}

// Partial fixtures may never have created this entry.
@(private)
fixture_unlink :: proc(t: ^testing.T, root: posix.FD, name: cstring, flags: posix.AT_Flags) {
	result := posix.unlinkat(root, name, flags)
	testing.expectf(t, result == .OK || posix.errno() == .ENOENT, "fixture unlink %s", name)
}

@(private)
v2_finish :: proc(r: ^V2_Rig, audit: ^Fixture_Root_Audit = nil) {
	if r.owner.live {
		status := close(&r.owner, r.token)
		testing.expect_value(r.test, status.reason, Reason.None)
		if audit != nil {audit.owner_closed = status.reason == .None && !r.owner.live}
	}
	r.binding, r.head, r.scratch = {}, nil, nil
	if r.root_held {
		root := r.root
		r.root_held = false
		fixture_unlink(r.test, root, "0000000000000007/pending", {})
		fixture_unlink(r.test, root, "0000000000000007/journal", {})
		fixture_unlink(r.test, root, "0000000000000007", {.REMOVEDIR})
		fixture_unlink(r.test, root, "owner.lock", {})
		closed := posix.close(root)
		removed := posix.rmdir(cstring(&r.path[0]))
		testing.expect_value(r.test, closed, posix.result.OK)
		testing.expect_value(r.test, removed, posix.result.OK)
		if audit != nil {
			audit.closes += 1
			audit.closed = closed == .OK
			audit.removed = removed == .OK
		}
	}
	work := [2]^rs.Workspace{r.a, r.b}
	fixture_free_workspaces(work[:], r.a_allocator)
	if r.plan != nil {fc.plan_release(&r.plan)}
	r^ = {}
}

@(private)
v2_step :: proc(t: ^testing.T, r: ^V2_Rig, cmd: rs.Command) -> bool {
	d := rs.prepare(r.head, r.plan, r.h.identity, r.head.revision, {now_ms = 1}, cmd, r.scratch)
	if !testing.expect_value(t, d.status, rs.Status.Prepared) {return false}
	result, next := append(&r.owner, r.token, r.stamp, r.head, r.binding, {now_ms = 1}, cmd, d.record, nil, nil, r.scratch)
	if !testing.expect_value(t, result.status.reason, Reason.None) {return false}
	r.stamp = next
	r.head, r.scratch = r.scratch, r.head
	return true
}

// Close the owner, acquire again and rebuild under the given binding. Only a
// definite rebuild installs the head.
@(private)
v2_reopen :: proc(t: ^testing.T, r: ^V2_Rig, binding: Binding) -> Reason {
	testing.expect(t, close(&r.owner, r.token).reason == .None)
	r.owner = {}
	token, acquired := acquire(&r.owner, i32(r.root), r.meta.device, r.meta.inode)
	if !testing.expect(t, acquired.reason == .None && token != 0) {return .Invalid}
	r.token = token
	head, stamp, status := rebuild(&r.owner, r.token, r.h, binding, 0, {}, nil, nil, r.a, r.b)
	if status.reason != .None {return status.reason}
	r.head, r.stamp = head, stamp
	r.scratch = r.b if head == r.a else r.a
	return .None
}

@(private)
v2_request :: proc(t: ^testing.T, r: ^V2_Rig, dispatch_revision: u64, dispatch_digest: Digest) -> (req: Reconcile_Request, key: rs.Key, ok: bool) {
	hd, valid := head_header_digest(r.head)
	if !testing.expect(t, valid) {return}
	list: [2]rs.Pending
	if !testing.expect_value(t, rs.pending(r.head, hd, list[:]), 1) {return}
	key = list[0].key
	req = Reconcile_Request{head_revision = r.stamp.revision, head_digest = r.stamp.digest, operation = list[0].id, dispatch_revision = dispatch_revision, dispatch_digest = dispatch_digest}
	testing.expect_value(t, list[0].dispatch_revision, dispatch_revision)
	return req, key, true
}

@(private)
v2_pause :: proc(t: ^testing.T, r: ^V2_Rig) -> (dispatch_digest: Digest, ok: bool) {
	if !v2_step(t, r, {event = {op = .Reserve}}) {return}
	key := r.head.active[0].key
	if !v2_step(t, r, {event = {op = .Dispatch, key = key}}) {return}
	dispatch_digest = r.stamp.digest
	if !testing.expect_value(t, v2_reopen(t, r, r.binding), Reason.None) {return}
	return dispatch_digest, true
}

@(private)
v2_revision :: proc(t: ^testing.T, r: ^V2_Rig) -> Summary {
	summary, status := inspect(&r.owner, r.token, r.h.identity, 0, {})
	testing.expect_value(t, status.reason, Reason.None)
	return summary
}

@(private = "file")
V2_FD_CHILD :: "NOKO_TEST_V2_FD_ZERO"

@(private = "file")
v2_check_fd_zero_child :: proc(t: ^testing.T) {
	for at in ([3]int{0, 1, 4}) {
		rig: V2_Rig
		audit := Fixture_Root_Audit{fd = -1}
		before, after: posix.stat_t
		if !testing.expect_value(t, posix.fstat(0, &before), posix.result.OK) {return}
		v2_finish(&rig, &audit)
		if !testing.expect_value(t, posix.fstat(0, &after), posix.result.OK) {return}
		testing.expect(t, before.st_dev == after.st_dev && before.st_ino == after.st_ino && audit.closes == 0)
		if !testing.expect_value(t, posix.close(0), posix.result.OK) {return}
		f := Fixture_Alloc{backing = context.allocator, fail_at = at}
		made := v2_build(t, &rig, V2_SINGLE, .V2, {fixture_allocate, &f}, &audit)
		testing.expect_value(t, made, at == 0)
		testing.expect_value(t, audit.fd, posix.FD(0))
		v2_finish(&rig, &audit)
		fixture_check_root(t, audit, true)
		testing.expect(t, !rig.root_held && !rig.owner.live && f.live == 0 && f.bad == 0)

		sentinel := posix.open("/dev/null", {})
		if !testing.expect_value(t, sentinel, posix.FD(0)) {
			if sentinel >= 0 {posix.close(sentinel)}
			return
		}
		if !testing.expect_value(t, posix.fstat(0, &before), posix.result.OK) {return}
		v2_finish(&rig, &audit)
		if !testing.expect_value(t, posix.fstat(0, &after), posix.result.OK) {return}
		testing.expect(t, before.st_dev == after.st_dev && before.st_ino == after.st_ino && audit.closes == 1)
		fmt.println("V2 fd zero row complete")
	}
}

@(private = "file")
v2_check_fd_zero :: proc(t: ^testing.T) {
	stdin, input_err := os.open("/dev/null")
	if !testing.expect(t, input_err == nil && stdin != nil) {return}
	defer os.close(stdin)
	a := context.temp_allocator
	env, env_err := os.environ(a)
	if !testing.expect(t, env_err == nil) {return}
	child_env, alloc_err := make([]string, len(env)+1, a)
	if !testing.expect(t, alloc_err == nil && len(child_env) == len(env)+1) {return}
	copy(child_env, env)
	child_env[len(env)] = V2_FD_CHILD + "=1"
	exe, path_err := os.get_executable_path(a)
	if !testing.expect(t, path_err == nil && len(exe) > 0) {return}
	state, stdout, stderr, err := os.process_exec({
			command = {exe, "-tests:runstore.v2_creation_binds_contract_and_version_one_stays_exact"},
			env = child_env, stdin = stdin,
		}, a)
	testing.expectf(t, err == nil && state.exit_code == 0 && strings.count(string(stdout), "V2 fd zero row complete") == 3,
		"fd zero child exited %d (%v): %s%s", state.exit_code, err, stdout, stderr)
}

@(test)
v2_creation_binds_contract_and_version_one_stays_exact :: proc(t: ^testing.T) {
	if os.get_env(V2_FD_CHILD, context.temp_allocator) == "1" {
		v2_check_fd_zero_child(t)
		return
	}
	v2_check_fd_zero(t)
	for stage in ([5]Fixture_Stage{.Directory, .Open, .Metadata, .Acquire, .Create}) {
		candidate: V2_Rig
		audit := Fixture_Root_Audit{fd = -1, refuse = stage}
		made := v2_build(t, &candidate, V2_SINGLE, .V2, context.allocator, &audit)
		testing.expect(t, !made && !candidate.root_held && !candidate.owner.live && candidate.plan == nil)
		v2_finish(&candidate, &audit)
		testing.expect_value(t, audit.last, stage)
		fixture_check_root(t, audit, stage == .Metadata || stage == .Acquire || stage == .Create)
	}
	for at in 1..=5 {
		f := Fixture_Alloc{backing = context.allocator, fail_at = at}
		audit := Fixture_Root_Audit{fd = -1}
		candidate: V2_Rig
		made := v2_build(t, &candidate, V2_SINGLE, .V2, {fixture_allocate, &f}, &audit)
		testing.expect_value(t, made, at == 5)
		if !made {testing.expect(t, !candidate.owner.live && candidate.plan == nil && candidate.head == nil)}
		v2_finish(&candidate, &audit)
		v2_finish(&candidate, &audit)
		testing.expect_value(t, f.calls, min(at, 4))
		testing.expect(t, f.live == 0 && f.bad == 0)
		fixture_check_root(t, audit, true)
	}

	// Version one through the default binding keeps its exact header tag.
	one: V2_Rig
	if v2_start(t, &one, V2_SINGLE, .V1) {
		summary := v2_revision(t, &one)
		testing.expect(t, summary.contract == .V1 && !one.head.pause_uncertain)
		fd := posix.openat(one.root, "0000000000000007/journal", {})
		magic: [8]u8
		if testing.expect(t, fd >= 0) {
			testing.expect_value(t, posix.read(fd, raw_data(magic[:]), 8), 8)
			posix.close(fd)
		}
		testing.expect_value(t, string(magic[:]), "NOKORUN1")
		// A version two binding never opens a version one image.
		wrong := one.binding
		wrong.contract = .V2
		testing.expect_value(t, v2_reopen(t, &one, wrong), Reason.Identity_Mismatch)
		testing.expect_value(t, v2_reopen(t, &one, one.binding), Reason.None)
	}
	v2_finish(&one)

	two: V2_Rig
	if v2_start(t, &two, V2_SINGLE, .V2) {
		summary := v2_revision(t, &two)
		testing.expect(t, summary.contract == .V2 && summary.revision == 1 && two.head.pause_uncertain)
		fd := posix.openat(two.root, "0000000000000007/journal", {})
		magic: [8]u8
		if testing.expect(t, fd >= 0) {
			testing.expect_value(t, posix.read(fd, raw_data(magic[:]), 8), 8)
			posix.close(fd)
		}
		testing.expect_value(t, string(magic[:]), "NOKORUN2")
		// The binding, not argv or a default, must agree with the header.
		reserve := rs.Command{event = {op = .Reserve}}
		d := rs.prepare(two.head, two.plan, two.h.identity, 1, {now_ms = 1}, reserve, two.scratch)
		testing.expect_value(t, d.status, rs.Status.Prepared)
		stale := two.binding
		stale.contract = .V1
		result, _ := append(&two.owner, two.token, two.stamp, two.head, stale, {now_ms = 1}, reserve, d.record, nil, nil, two.scratch)
		testing.expect_value(t, result.status.reason, Reason.Identity_Mismatch)
		testing.expect(t, v2_revision(t, &two).revision == 1)
		wrong := two.binding
		wrong.contract = .V1
		testing.expect_value(t, v2_reopen(t, &two, wrong), Reason.Identity_Mismatch)
		testing.expect_value(t, v2_reopen(t, &two, two.binding), Reason.None)
		testing.expect(t, two.head.pause_uncertain && !two.owner.paused_uncertain)
	}
	v2_finish(&two)
}

@(test)
v2_open_dispatch_stays_paused_across_reopen_and_blocks_scheduling :: proc(t: ^testing.T) {
	r: V2_Rig
	defer v2_finish(&r)
	if !v2_start(t, &r, V2_SINGLE, .V2) {return}
	_, ok := v2_pause(t, &r)
	if !ok {return}
	testing.expect(t, r.owner.paused_uncertain && r.owner.recovery_required)
	testing.expect_value(t, rs.project(r.head), rs.Projection.Paused_Uncertain)
	head_revision, head_digest := r.stamp.revision, r.stamp.digest

	// Recovery writes nothing under two successive owners and grants no right.
	for i in 0..<2 {
		if i == 1 && !testing.expect_value(t, v2_reopen(t, &r, r.binding), Reason.None) {return}
		recovered, next := recover(&r.owner, r.token, r.stamp, r.head, r.binding, {now_ms = 5}, r.scratch)
		testing.expect(t, recovered.status.reason == .None && recovered.outcome == .Idle)
		testing.expect(t, next.revision == head_revision && next.digest == head_digest)
		r.stamp = next
	}
	testing.expect(t, r.owner.paused_uncertain && !r.owner.recovery_required)

	// Late settlement and every other scheduling operation stay blocked.
	key := r.head.active[0].key
	for outcome in ([2]rs.Outcome{.Success, .Failed}) {
		cmd := rs.Command{event = {op = .Complete, key = key, outcome = outcome}}
		d := rs.prepare(r.head, r.plan, r.h.identity, r.head.revision, {now_ms = 6}, cmd, r.scratch)
		testing.expect_value(t, d.status, rs.Status.Prepared)
		blocked, _ := append(&r.owner, r.token, r.stamp, r.head, r.binding, {now_ms = 6}, cmd, d.record, nil, nil, r.scratch)
		testing.expect_value(t, blocked.status.reason, Reason.Invalid)
	}
	// Ordinary append cannot submit a reconcile record.
	hd, _ := head_header_digest(r.head)
	ev := rs.Evidence{header_digest = hd, id = rs.operation_id(hd, key), key = key, dispatch_revision = 3}
	decision, verdict := rs.reconcile_failure(r.head, r.plan, r.h.identity, r.head.revision, {now_ms = 6}, ev, r.scratch)
	testing.expect(t, verdict == .Accepted && decision.status == .Prepared)
	smuggled, _ := append(&r.owner, r.token, r.stamp, r.head, r.binding, {now_ms = 6}, {event = {op = .Reconcile, key = key, outcome = .Failed}}, decision.record, nil, nil, r.scratch)
	testing.expect_value(t, smuggled.status.reason, Reason.Invalid)
	summary := v2_revision(t, &r)
	testing.expect(t, summary.revision == head_revision && summary.digest == head_digest && summary.terminal.cause == .None)

	// A stop still wins and closes the run with its own cause.
	cancel := rs.Command{event = {op = .Stop, reason = .Cancel}}
	d := rs.prepare(r.head, r.plan, r.h.identity, r.head.revision, {now_ms = 7}, cancel, r.scratch)
	testing.expect_value(t, d.status, rs.Status.Prepared)
	stopped, next := append(&r.owner, r.token, r.stamp, r.head, r.binding, {now_ms = 7}, cancel, d.record, nil, nil, r.scratch)
	testing.expect_value(t, stopped.status.reason, Reason.None)
	r.stamp = next
	r.head, r.scratch = r.scratch, r.head
	testing.expect(t, r.head.terminal.cause == .Cancelled && !r.owner.paused_uncertain)
}

@(test)
v2_live_loss_commits_through_append_and_survives_reopen :: proc(t: ^testing.T) {
	r: V2_Rig
	defer v2_finish(&r)
	if !v2_start(t, &r, V2_SINGLE, .V2) {return}
	if !v2_step(t, &r, {event = {op = .Reserve}}) {return}
	key := r.head.active[0].key
	if !v2_step(t, &r, {event = {op = .Dispatch, key = key}}) {return}
	dispatch_digest := r.stamp.digest
	// The live owner records the loss. Nothing closes and nothing is granted.
	if !v2_step(t, &r, {event = {op = .Loss, key = key, outcome = .Lost}}) {return}
	testing.expect(t, r.head.active_n == 1 && r.head.active[0].lost && r.head.terminal.cause == .None)
	summary := v2_revision(t, &r)
	testing.expect(t, summary.revision == 4 && summary.digest == r.stamp.digest && summary.terminal.cause == .None)

	// A repeated loss is stale and never appends.
	again := rs.prepare(r.head, r.plan, r.h.identity, r.head.revision, {now_ms = 2}, {event = {op = .Loss, key = key, outcome = .Lost}}, r.scratch)
	testing.expect_value(t, again.status, rs.Status.Stale)

	// A fresh owner replays the same loss and stays paused.
	if !testing.expect_value(t, v2_reopen(t, &r, r.binding), Reason.None) {return}
	testing.expect(t, r.owner.paused_uncertain && r.head.active_n == 1 && r.head.active[0].lost)
	testing.expect_value(t, r.stamp.revision, u64(4))

	// A paused owner cannot append another loss around the open dispatch.
	cmd := rs.Command{event = {op = .Loss, key = key, outcome = .Lost}}
	d := rs.prepare(r.head, r.plan, r.h.identity, r.head.revision, {now_ms = 3}, cmd, r.scratch)
	testing.expect_value(t, d.status, rs.Status.Stale)

	// The lost dispatch still reconciles once with real chain evidence.
	req, _, requested := v2_request(t, &r, 3, dispatch_digest)
	if !requested {return}
	result, next := reconcile(&r.owner, r.token, r.stamp, r.head, r.binding, {now_ms = 4}, req, r.scratch)
	testing.expect(t, result.status.reason == .None && result.reconciled)
	r.stamp = next
	r.head, r.scratch = r.scratch, r.head
	testing.expect(t, r.head.terminal.cause == .Failed && r.head.terminal.uncertain_count == 1)
}

@(test)
v2_reconcile_rejects_bad_evidence_then_commits_once :: proc(t: ^testing.T) {
	r: V2_Rig
	defer v2_finish(&r)
	if !v2_start(t, &r, V2_SINGLE, .V2) {return}
	dispatch_digest, ok := v2_pause(t, &r)
	if !ok {return}
	req, key, requested := v2_request(t, &r, 3, dispatch_digest)
	if !requested {return}
	head_revision, head_digest := r.stamp.revision, r.stamp.digest

	bad_id := req
	bad_id.operation[0] ~= 1
	bad_digest := req
	bad_digest.dispatch_digest[31] ~= 1
	bad_frame := req
	bad_frame.dispatch_revision = 2
	beyond := req
	beyond.dispatch_revision = head_revision+1
	stale_digest := req
	stale_digest.head_digest[0] ~= 1
	stale_revision := req
	stale_revision.head_revision -= 1
	Case :: struct {name: string, request: Reconcile_Request, want: Reason}
	cases := [?]Case{
		{"forged operation id", bad_id, .Identity_Mismatch},
		{"wrong dispatch digest", bad_digest, .Identity_Mismatch},
		{"frame is not a dispatch", bad_frame, .Stale},
		{"revision beyond head", beyond, .Stale},
		{"stale head digest", stale_digest, .Stale},
		{"stale head revision", stale_revision, .Stale},
	}
	for c in cases {
		result, next := reconcile(&r.owner, r.token, r.stamp, r.head, r.binding, {now_ms = 9}, c.request, r.scratch)
		testing.expectf(t, result.status.reason == c.want && next == (Stamp{}) && !result.reconciled, "%s got %v", c.name, result.status.reason)
		summary := v2_revision(t, &r)
		testing.expectf(t, summary.revision == head_revision && summary.digest == head_digest, "%s appended", c.name)
	}
	// A version one binding cannot decide a version two run.
	legacy := r.binding
	legacy.contract = .V1
	result, _ := reconcile(&r.owner, r.token, r.stamp, r.head, legacy, {now_ms = 9}, req, r.scratch)
	testing.expect_value(t, result.status.reason, Reason.Unsupported)
	// A live owner that never reopened cannot fail an effect it may hold.
	r.owner.paused_uncertain = false
	result, _ = reconcile(&r.owner, r.token, r.stamp, r.head, r.binding, {now_ms = 9}, req, r.scratch)
	testing.expect_value(t, result.status.reason, Reason.Invalid)
	r.owner.paused_uncertain = true
	testing.expect(t, v2_revision(t, &r).revision == head_revision)

	next: Stamp
	result, next = reconcile(&r.owner, r.token, r.stamp, r.head, r.binding, {now_ms = 9}, req, r.scratch)
	if !testing.expect(t, result.status.reason == .None && result.reconciled && result.verdict == .Accepted) {return}
	testing.expect(t, result.revision == head_revision+1 && next.revision == head_revision+1 && !r.owner.paused_uncertain)
	r.head, r.scratch, r.stamp = r.scratch, r.head, next
	end := r.head.terminal
	testing.expect(t, end.cause == .Failed && end.decisive == key && end.uncertain_count == 1 && end.uncertain[0] == key && end.sink == (rs.Ref{}))
	summary := v2_revision(t, &r)
	testing.expect(t, summary.revision == head_revision+1 && summary.contract == .V2 && summary.terminal.cause == .Failed)
	testing.expect_value(t, summary.digest, next.digest)

	// The same decision cannot repeat and appends nothing.
	again, _ := reconcile(&r.owner, r.token, r.stamp, r.head, r.binding, {now_ms = 10}, req, r.scratch)
	testing.expect(t, again.status.reason != .None && !again.reconciled)
	testing.expect(t, v2_revision(t, &r).revision == head_revision+1)

	// Reopen: one terminal, no output, one uncertain receipt, nothing pending.
	testing.expect_value(t, v2_reopen(t, &r, r.binding), Reason.None)
	testing.expect(t, r.head.terminal.cause == .Failed && !r.owner.paused_uncertain && !r.owner.recovery_required)
	hd, _ := head_header_digest(r.head)
	list: [2]rs.Pending
	testing.expect_value(t, rs.pending(r.head, hd, list[:]), 0)
	receipt, found := rs.receipt(r.head, key.ticket)
	testing.expect(t, found && receipt.disposition == .Uncertain && receipt.output == (rs.Ref{}))
	testing.expect_value(t, rs.project(r.head), rs.Projection.Terminal)
}

@(test)
v2_reconcile_unknown_commit_resolves_both_ways :: proc(t: ^testing.T) {
	for selected in 0..<2 {
		r: V2_Rig
		if v2_start(t, &r, V2_SINGLE, .V2) {
			dispatch_digest, ok := v2_pause(t, &r)
			req, _, requested := v2_request(t, &r, 3, dispatch_digest)
			if ok && requested {
				old_revision, old_digest := r.stamp.revision, r.stamp.digest
				fault := fault_select_after_rename if selected == 1 else fault_select
				failed, next := reconcile_internal(&r.owner, r.token, r.stamp, r.head, r.binding, {now_ms = 9}, req, r.scratch, nil, nil, fault)
				testing.expect(t, failed.status.reason == .Unknown_Commit && failed.revision == old_revision+1 && failed.digest != (Digest{}) && next == (Stamp{}) && r.owner.poisoned)
				testing.expect_value(t, v2_reopen(t, &r, r.binding), Reason.None)
				outcome, resolved := resolve(&r.owner, r.token, r.h.identity, old_revision, old_digest, old_revision+1, failed.digest)
				testing.expect_value(t, resolved.reason, Reason.None)
				if selected == 1 {
					// The decision already won. The reopened head shows it.
					testing.expect_value(t, outcome, Resolution.Selected)
					testing.expect(t, r.head.terminal.cause == .Failed && r.head.revision == old_revision+1 && r.stamp.digest == failed.digest)
				} else {
					// Exact predecessor. Nothing was decided, so a fresh
					// explicit command is required and then succeeds.
					testing.expect_value(t, outcome, Resolution.Not_Selected)
					testing.expect(t, r.head.terminal.cause == .None && r.head.revision == old_revision && r.owner.paused_uncertain)
					again, _, _ := v2_request(t, &r, 3, dispatch_digest)
					redo, redo_stamp := reconcile(&r.owner, r.token, r.stamp, r.head, r.binding, {now_ms = 9}, again, r.scratch)
					testing.expect(t, redo.status.reason == .None && redo.reconciled && redo_stamp.revision == old_revision+1)
				}
			}
		}
		v2_finish(&r)
	}
}

@(test)
v2_reconcile_closes_reserved_sibling_unlaunched :: proc(t: ^testing.T) {
	r: V2_Rig
	defer v2_finish(&r)
	if !v2_start(t, &r, fanout_json, .V2) {return}
	if !v2_step(t, &r, {event = {op = .Reserve}}) {return}
	seed := r.head.active[0].key
	if !v2_step(t, &r, {event = {op = .Dispatch, key = seed}}) {return}
	if !v2_step(t, &r, {event = {op = .Complete, key = seed, outcome = .Success}}) {return}
	if !v2_step(t, &r, {event = {op = .Reserve}}) {return}
	if !v2_step(t, &r, {event = {op = .Reserve}}) {return}
	if !testing.expect_value(t, r.head.active_n, 2) {return}
	first, second := r.head.active[0].key, r.head.active[1].key
	// Only the second sibling reaches Dispatch. The first stays reserved.
	if !v2_step(t, &r, {event = {op = .Dispatch, key = second}}) {return}
	dispatch_digest, dispatch_revision := r.stamp.digest, r.stamp.revision
	if !testing.expect_value(t, v2_reopen(t, &r, r.binding), Reason.None) {return}
	testing.expect(t, r.owner.paused_uncertain && r.head.active_n == 2)
	req, key, requested := v2_request(t, &r, dispatch_revision, dispatch_digest)
	if !requested {return}
	testing.expect(t, key == second)
	result, next := reconcile(&r.owner, r.token, r.stamp, r.head, r.binding, {now_ms = 9}, req, r.scratch)
	if !testing.expect(t, result.status.reason == .None && result.reconciled) {return}
	r.head, r.scratch, r.stamp = r.scratch, r.head, next
	testing.expect(t, r.head.terminal.cause == .Failed && r.head.terminal.decisive == second && r.head.terminal.uncertain_count == 1)
	kept, kept_ok := rs.receipt(r.head, second.ticket)
	testing.expect(t, kept_ok && kept.disposition == .Uncertain)
	closed, closed_ok := rs.receipt(r.head, first.ticket)
	testing.expect(t, closed_ok && closed.disposition == .Unlaunched && closed.output == (rs.Ref{}))
	testing.expect_value(t, v2_reopen(t, &r, r.binding), Reason.None)
	testing.expect(t, r.head.terminal.cause == .Failed && r.head.revision == next.revision)
}

// The dispatch evidence counts only when its read closed. Nothing is decided on
// it otherwise, and a clean retry commits once.
@(test)
v2_reconcile_refuses_evidence_whose_read_did_not_close :: proc(t: ^testing.T) {
	r: V2_Rig
	defer v2_finish(&r)
	if !v2_start(t, &r, V2_SINGLE, .V2) {return}
	dispatch_digest, ok := v2_pause(t, &r)
	if !ok {return}
	req, _, requested := v2_request(t, &r, 3, dispatch_digest)
	if !requested {return}
	head_revision, head_digest := r.stamp.revision, r.stamp.digest

	for fail in u8(1)..=3 {
		release := Release_Fixture{fail = fail}
		r.scratch.revision = 99
		result, next := reconcile_internal(&r.owner, r.token, r.stamp, r.head, r.binding, {now_ms = 9}, req, r.scratch, nil, nil, nil, release_fixture, &release)
		testing.expectf(t, result.status.reason == .IO && next == (Stamp{}) && !result.reconciled, "%d: %v", fail, result.status.reason)
		testing.expectf(t, release.calls == 2 && !release.kinds[0] && release.kinds[1], "%d: %d releases", fail, release.calls)
		testing.expect(t, r.scratch.revision == 0 && !r.owner.poisoned && r.owner.paused_uncertain)
		testing.expect(t, cursor_valid(&r.owner, r.token, i32(posix.getpid()), r.stamp, r.head))
		summary := v2_revision(t, &r)
		testing.expect(t, summary.revision == head_revision && summary.digest == head_digest)
	}

	result, next := reconcile(&r.owner, r.token, r.stamp, r.head, r.binding, {now_ms = 9}, req, r.scratch)
	testing.expect(t, result.status.reason == .None && result.reconciled && next.revision == head_revision + 1)
	r.head, r.scratch, r.stamp = r.scratch, r.head, next
	testing.expect_value(t, v2_revision(t, &r).revision, head_revision + 1)
}
