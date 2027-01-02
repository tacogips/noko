#+build darwin
#+test
package runstore

import "base:builtin"
import "base:runtime"
import "core:sys/posix"
import "core:testing"
import fc "../flowcore"
import rp "../reviewpersist"
import rs "../runstate"

// Typed journals in a real private store. A failed append changes nothing and
// a reopen reads the tagged set back by reference.

@(private = "file")
PLAN :: `{"format":"noko-local-v1","id":"rv","entryStepId":"start",
 "nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"}],
 "steps":[{"id":"start","nodeId":"seed"},{"id":"v","nodeId":"ag"},{"id":"r","nodeId":"ag"},{"id":"p","nodeId":"ag"},{"id":"a","nodeId":"ag"}],
 "transitions":[
 {"fromStepId":"start","target":{"kind":"local","toStepId":"v"}},
 {"fromStepId":"v","target":{"kind":"local","toStepId":"r"}},
 {"fromStepId":"r","target":{"kind":"local","toStepId":"a","otherwise":true}},
 {"fromStepId":"r","target":{"kind":"local","toStepId":"p","equals":"x"}},
 {"fromStepId":"p","target":{"kind":"local","toStepId":"a"}}]}`

@(private = "file")
Stored :: struct {
	ref: rs.Ref,
	data: []u8,
}

@(private = "file")
Store :: struct {
	path: [18]u8,
	root: posix.FD,
	owner: Owner,
	token: u64,
	plan: ^fc.Plan,
	header: rs.Review_Header,
	head, spare: ^rs.Review_Workspace,
	stamp: Stamp,
	clock: u64,
	blobs: [dynamic]Stored,
	hide: rs.Ref,
}

// Fails one allocation and passes every other request to the backing allocator.
@(private = "file")
Failing :: struct {
	backing: runtime.Allocator,
	fail_at, seen: int,
	failed: bool,
}

@(private = "file")
failing_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	f := cast(^Failing)data
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.seen += 1
		if f.seen - 1 == f.fail_at {
			f.failed = true
			return nil, .Out_Of_Memory
		}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private = "file")
digest :: proc(n: u8) -> (d: [32]u8) {
	d[0] = n
	return
}

@(private = "file")
acquire_store :: proc(t: ^testing.T, s: ^Store) -> bool {
	meta, ok := fd_metadata(i32(s.root))
	if !testing.expect(t, ok) {return false}
	s.owner = {}
	status: Status
	s.token, status = acquire(&s.owner, i32(s.root), meta.device, meta.inode)
	return testing.expect_value(t, status.reason, Reason.None)
}

@(private = "file")
store_free :: proc(s: ^Store) {
	if s.owner.live {close(&s.owner, s.token)}
	if s.root >= 0 {
		posix.unlinkat(s.root, "0000000000000007/journal", {})
		posix.unlinkat(s.root, "0000000000000007/pending", {})
		posix.unlinkat(s.root, "0000000000000007", {.REMOVEDIR})
		posix.unlinkat(s.root, "owner.lock", {})
		posix.close(s.root)
		posix.rmdir(cstring(&s.path[0]))
	}
	for blob in s.blobs {delete(blob.data)}
	delete(s.blobs)
	free(s.head)
	free(s.spare)
	if s.plan != nil {fc.plan_release(&s.plan)}
	free(s)
}

@(private = "file")
store_new :: proc(t: ^testing.T) -> (s: ^Store, ok: bool) {
	s = new(Store)
	s.root = -1
	s.path = [18]u8{'.', 'r', 'a', 'v', 'e', 'n', '/', 'r', 'v', 't', '-', 'X', 'X', 'X', 'X', 'X', 'X', 0}
	if !testing.expect(t, posix.mkdtemp(&s.path[0]) != nil) {
		free(s)
		return nil, false
	}
	s.root = posix.open(cstring(&s.path[0]), {.DIRECTORY})
	plan, code := fc.plan_compile(transmute([]u8)string(PLAN), context.allocator)
	s.plan = plan
	s.head, s.spare = new(rs.Review_Workspace), new(rs.Review_Workspace)
	s.header = {
		base = {identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 16, deadline_ms = 1000},
		steps = {1, 2, 3, 4}, contract = {0 = 3},
		max_visits = rp.MAX_VISITS, max_equal = rp.MAX_EQUAL, device = 5, inode = 6,
		initial = .Design,
	}
	if !testing.expect(t, s.root >= 0 && code == .None) || !acquire_store(t, s) {
		store_free(s)
		return nil, false
	}
	return s, true
}

@(private = "file")
put :: proc(s: ^Store, data: []u8) -> rs.Ref {
	stored := make([]u8, len(data))
	copy(stored, data)
	ref := review_payload_ref(data)
	builtin.append(&s.blobs, Stored{ref = ref, data = stored})
	return ref
}

@(private = "file")
read :: proc(ctx: rawptr, key: rs.Key, ref: rs.Ref, dst: []u8) -> (n: int, status: Reason) {
	s := cast(^Store)ctx
	if ref == s.hide {return 0, .Missing_Result}
	for blob in s.blobs {
		if blob.ref != ref {continue}
		if len(dst) < len(blob.data) {return 0, .Bad_Result}
		copy(dst, blob.data)
		return len(blob.data), .None
	}
	return 0, .Missing_Result
}

@(private = "file")
advance :: proc(s: ^Store, result: Commit_Result, successor: Stamp) -> Commit_Result {
	if result.status.reason == .None {
		s.head, s.spare = s.spare, s.head
		s.stamp = successor
	}
	return result
}

@(private = "file")
append_command :: proc(s: ^Store, command: rs.Review_Command, sync_fn: Sync_Fn = nil) -> Commit_Result {
	s.clock += 1
	result, successor := review_append_internal(&s.owner, s.token, s.stamp, s.head, s.plan, {now_ms = s.clock}, command, read, s, s.spare, false, nil, nil, nil, sync_fn)
	return advance(s, result, successor)
}

@(private = "file")
start :: proc(t: ^testing.T, s: ^Store) -> (key: rs.Key, ok: bool) {
	reserved := append_command(s, {event = {op = .Reserve}})
	if !testing.expect_value(t, reserved.status.reason, Reason.None) {return}
	key = s.head.active[0].key
	sent := append_command(s, {event = {op = .Dispatch, key = key, claim = s.head.conv.claim}})
	return key, testing.expect_value(t, sent.status.reason, Reason.None)
}

// Store the payload of one successful reply and build its completion.
@(private = "file")
reply :: proc(s: ^Store, key: rs.Key, verdict: fc.Review_Verdict, e: rs.Review_Evidence) -> rs.Review_Command {
	claim, content := s.head.conv.claim, s.head.gate.revision
	payload := encode_review_payload(s.head.gate.pending, verdict, key, claim, content, e)
	return {
		event = {op = .Complete, key = key, claim = claim, content = content, outcome = .Success, verdict = verdict},
		evidence = e, output = put(s, payload[:]),
	}
}

@(private = "file")
sync_failed :: proc "contextless" (fd: i32) -> Reason {
	return .IO
}

@(private = "file")
reopen :: proc(t: ^testing.T, s: ^Store) -> Reason {
	if s.owner.live {close(&s.owner, s.token)}
	if !acquire_store(t, s) {return .IO}
	head, stamp, status := review_open(&s.owner, s.token, s.header, s.plan, read, s, s.head, s.spare)
	if status.reason != .None {return status.reason}
	if head != s.head {s.head, s.spare = s.spare, s.head}
	s.stamp = stamp
	return .None
}

@(test)
review_target_store_failed_appends_change_nothing :: proc(t: ^testing.T) {
	s, ok := store_new(t)
	if !ok {return}
	defer store_free(s)
	created, stamp := review_create(&s.owner, s.token, s.header, s.plan, s.head)
	if !testing.expect_value(t, created.status.reason, Reason.None) {return}
	s.stamp = stamp

	verify := rs.Review_Evidence{input = digest(1), tree = digest(20), proof = digest(21), gate = .Design}
	key, started := start(t, s)
	if !started {return}
	if !testing.expect_value(t, append_command(s, reply(s, key, .Passed, verify)).status.reason, Reason.None) {return}
	key, started = start(t, s)
	if !started {return}

	set, _, err := rp.canonical_set([]rp.Finding{{rule = "r1", location = "a/one.odin", severity = .High, defect = "d1"}})
	defer delete(set)
	if !testing.expect_value(t, err, rp.Finding_Error.None) {return}
	blob := rp.tagged_set(.Implementation, set, context.allocator)
	defer delete(blob)
	crossed := rp.tagged_set(.Design, set, context.allocator)
	defer delete(crossed)
	reject := verify
	reject.destination = .Implementation
	reject.findings = rp.target_set_digest(.Implementation, set)
	reject.findings_ref = review_payload_ref(blob)

	before := s.stamp
	saved := new(rs.Review_Workspace)
	defer free(saved)
	saved^ = s.head^
	unchanged :: proc(t: ^testing.T, s: ^Store, before: Stamp, saved: ^rs.Review_Workspace, what: string) {
		summary, status := review_inspect(&s.owner, s.token, 7)
		testing.expectf(t, status.reason == .None && summary.revision == before.revision && summary.digest == before.digest, "journal moved after %s", what)
		testing.expectf(t, s.stamp == before && s.head^ == saved^ && !s.owner.poisoned, "head moved after %s", what)
	}

	// The set was never stored.
	command := reply(s, key, .Rejected, reject)
	testing.expect_value(t, append_command(s, command).status.reason, Reason.Missing_Result)
	unchanged(t, s, before, saved, "a missing set")

	// A set tagged for the other gate.
	wrong := reject
	wrong.findings_ref = put(s, crossed)
	testing.expect_value(t, append_command(s, reply(s, key, .Rejected, wrong)).status.reason, Reason.Bad_Result)
	unchanged(t, s, before, saved, "a crossed tag")

	// Evidence that answers for the other gate.
	put(s, blob)
	other_gate := reject
	other_gate.gate = .Implementation
	testing.expect_value(t, append_command(s, reply(s, key, .Rejected, other_gate)).status.reason, Reason.Invalid)
	unchanged(t, s, before, saved, "a foreign gate")

	testing.expect_value(t, append_command(s, command, sync_failed).status.reason, Reason.IO)
	unchanged(t, s, before, saved, "a sync failure")

	// Fail each allocation of the append in turn until one attempt commits.
	committed := false
	injected := 0
	for n in 0 ..< 64 {
		failing := Failing{backing = context.allocator, fail_at = n}
		result: Commit_Result
		{
			context.allocator = {procedure = failing_proc, data = &failing}
			result = append_command(s, command)
		}
		if result.status.reason == .None {
			committed = true
			break
		}
		testing.expectf(t, failing.failed, "attempt %d failed without an injected fault", n)
		injected += 1
		unchanged(t, s, before, saved, "an allocation fault")
	}
	if !testing.expect(t, committed && injected > 0) {return}

	view, _ := rs.review_view(s.head)
	testing.expect(t, view.target == .Implementation && view.pending == .Repair && !view.verified)
	testing.expect(t, view.implementation_visits == 1 && view.design_visits == 0)

	// A duplicate of the committed reply changes nothing.
	before = s.stamp
	saved^ = s.head^
	testing.expect(t, append_command(s, command).status.reason != .None)
	unchanged(t, s, before, saved, "a duplicate reply")

	// A reopen needs the tagged set and restores the same view.
	s.hide = reject.findings_ref
	testing.expect_value(t, reopen(t, s), Reason.Missing_Result)
	s.hide = {}
	if !testing.expect_value(t, reopen(t, s), Reason.None) {return}
	again, _ := rs.review_view(s.head)
	testing.expect(t, again == view && s.stamp.revision == before.revision && s.stamp.digest == before.digest)

	s.clock += 1
	claimed, successor := review_claim(&s.owner, s.token, s.stamp, s.head, s.plan, {now_ms = s.clock}, s.spare)
	if !testing.expect_value(t, advance(s, claimed, successor).status.reason, Reason.None) {return}
	s.clock += 1
	recovered, next := review_recover(&s.owner, s.token, s.stamp, s.head, s.plan, {now_ms = s.clock}, s.spare)
	testing.expect(t, recovered.status.reason == .None && recovered.outcome == .Idle && next == s.stamp)

	// A reply under the retired claim is stale.
	if !testing.expect_value(t, append_command(s, {event = {op = .Reserve}}).status.reason, Reason.None) {return}
	before = s.stamp
	saved^ = s.head^
	late := append_command(s, {event = {op = .Dispatch, key = s.head.active[0].key, claim = 1}})
	testing.expect_value(t, late.status.reason, Reason.Stale)
	unchanged(t, s, before, saved, "a stale claim")
}
