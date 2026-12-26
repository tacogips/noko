#+build darwin
package main

import "core:mem"
import "core:os"
import "core:sys/posix"
import q "../../../vendor/raven/quint-odin"
import store ".."
import rs "../../runstate"
import fc "../../flowcore"

View :: struct {
	owner, head: int,
	phase: string,
	attempt: int,
	receipt: string,
	receiptRev, launches, uncertain, acknowledged: int,
	lost: bool,
	proposed: int,
	dirty: bool,
}

Input :: struct { op: string, actor, expected: int }
Expected :: struct { prev, cur: View, outcome: string }

decode_view :: proc(v: q.Value) -> (x: View, err: q.Decode_Error) {
	r := q.expect_record(v) or_return
	q.require_exact_fields(r, {"owner","head","phase","attempt","receipt","receiptRev","launches","uncertain","acknowledged","lost","proposed","dirty"}) or_return
	x.owner = q.expect_int(q.field_value(r,"owner"),int) or_return
	x.head = q.expect_int(q.field_value(r,"head"),int) or_return
	x.phase = q.expect_string(q.field_value(r,"phase")) or_return
	x.attempt = q.expect_int(q.field_value(r,"attempt"),int) or_return
	x.receipt = q.expect_string(q.field_value(r,"receipt")) or_return
	x.receiptRev = q.expect_int(q.field_value(r,"receiptRev"),int) or_return
	x.launches = q.expect_int(q.field_value(r,"launches"),int) or_return
	x.uncertain = q.expect_int(q.field_value(r,"uncertain"),int) or_return
	x.acknowledged = q.expect_int(q.field_value(r,"acknowledged"),int) or_return
	x.lost = q.expect_bool(q.field_value(r,"lost")) or_return
	x.proposed = q.expect_int(q.field_value(r,"proposed"),int) or_return
	x.dirty = q.expect_bool(q.field_value(r,"dirty")) or_return
	return
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (x: Input, err: q.Decode_Error) {
	q.require_exact_fields(row, {"inp","prev","cur","outcome"}) or_return
	r := q.expect_record(q.field_value(row,"inp")) or_return
	q.require_exact_fields(r, {"op","actor","expected"}) or_return
	x.op = q.expect_string(q.field_value(r,"op")) or_return
	x.actor = q.expect_int(q.field_value(r,"actor"),int) or_return
	x.expected = q.expect_int(q.field_value(r,"expected"),int) or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (x: Expected, err: q.Decode_Error) {
	x.prev = decode_view(q.field_value(row,"prev")) or_return
	x.cur = decode_view(q.field_value(row,"cur")) or_return
	x.outcome = q.expect_string(q.field_value(row,"outcome")) or_return
	return
}

// An append releases the writer, the pinned candidate, the source image and
// then the run directory. When an earlier cancelled append left its staging file,
// the append first releases that pin too. The lateFail row fails the last
// release, the directory, after its real close. Only the copy replay_stage.py
// makes has a probe to arm.
APPEND_RELEASES :: 4

when store.RELEASE_FAULTS {
	Late_Count :: store.Release_Count
} else {
	Late_Count :: struct {}
}

State :: struct {
	late: Late_Count,
	path: [64]u8,
	root: posix.FD,
	created: bool,
	device, inode, token: u64,
	owner: store.Owner,
	plan: ^fc.Plan,
	header: rs.Header,
	a, b: ^rs.Workspace,
	stamp, predecessor, proposed_stamp: store.Stamp,
	prev, cur: View,
	outcome: string,
	cancel_count: int,
	// A row was refused, so teardown must not assert over its report.
	rejected: bool,
}

// The replay creates ordinary journals only, never window images.
binding :: proc(s: ^State) -> store.Binding { return {plan = s.plan, identity = s.header.identity, mode = .Normal} }

apply_init :: proc(s: ^State, x: Input) -> bool {
	ok := init_step(s,x)
	if !ok { s.rejected = true }
	return ok
}

init_step :: proc(s: ^State, x: Input) -> bool {
	if x != (Input{"init",0,0}) { return false }
	s.prev = {phase="Missing",receipt="Absent"}
	s.cur = s.prev
	s.outcome = "Init"
	s.root = -1
	copy(s.path[:], ".raven/runstore-itf.XXXXXX")
	if posix.mkdtemp(&s.path[0]) == nil { return false }
	s.created = true
	s.root = posix.open(cstring(&s.path[0]), {.DIRECTORY})
	meta: posix.stat_t
	if s.root < 0 || posix.fstat(s.root,&meta) != .OK { return false }
	s.device, s.inode = u64(u32(meta.st_dev)), u64(meta.st_ino)
	source := `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`
	plan, err := fc.plan_compile(transmute([]u8)source,context.allocator)
	if err != .None || plan == nil { return false }
	s.plan = plan
	s.a, s.b = new(rs.Workspace), new(rs.Workspace)
	s.header = {identity={run_id=7,definition={0=1},policy={0=2}},limit=1,deadline_ms=10}
	return true
}

// The close outcome is the owner's own report, never the model's flag. The
// token and the slots are spent by the one close, whatever it reports.
release :: proc(s: ^State) -> bool {
	want: store.Reason = .IO if s.cur.dirty else .None
	status := store.close(&s.owner,s.token)
	s.owner = {}
	s.token = 0
	s.cur.owner = 0
	s.cur.dirty = false
	if status.reason == .IO { s.outcome = "CleanupIO" }
	return status.reason == want
}

cleanup :: proc(s: ^State) {
	// An owner still open at the end of an accepted trace must close as
	// expected. After a refused row the refusal is the report.
	if s.token != 0 {
		closed := release(s)
		assert(closed || s.rejected)
	}
	if s.plan != nil { fc.plan_release(&s.plan) }
	if s.a != nil { free(s.a) }
	if s.b != nil { free(s.b) }
	if !s.created { return }
	if s.root >= 0 {
		posix.unlinkat(s.root,"0000000000000007/pending",{})
		posix.unlinkat(s.root,"0000000000000007/journal",{})
		posix.unlinkat(s.root,"0000000000000007",{.REMOVEDIR})
		posix.unlinkat(s.root,"owner.lock",{})
		posix.close(s.root)
	}
	assert(posix.rmdir(cstring(&s.path[0])) == .OK)
}

// Derive receipt and terminal evidence from the workspace returned by the
// public transaction. A dispatch permission is counted only on a fresh append.
observe :: proc(s: ^State) -> bool {
	w := s.a
	if s.owner.workspace != w || w.revision != s.stamp.revision || w.header != s.header { return false }
	summary, st := store.inspect(&s.owner,s.token,s.header.identity,w.revision,s.stamp.digest)
	if st.reason != .None || summary.revision != w.revision || summary.digest != s.stamp.digest ||
	   summary.terminal != w.terminal || summary.identity != w.header.identity { return false }
	s.cur.head = int(summary.revision)
	s.cur.proposed = int(s.proposed_stamp.revision) if s.cur.lost else 0
	s.cur.attempt = int(w.highest_attempt)
	s.cur.uncertain = int(w.terminal.uncertain_count)
	r := w.receipts[0]
	s.cur.receiptRev = int(r.revision)
	#partial switch r.disposition {
	case .Absent: s.cur.receipt = "Absent"
	case .Failure: s.cur.receipt = "Failure"
	case .Uncertain: s.cur.receipt = "Uncertain"
	case .Success: s.cur.receipt = "Success"
	case: return false
	}
	if r.disposition != .Absent && (r.attempt != w.highest_attempt || r.ticket.serial != 1 || r.revision != w.revision) { return false }
	#partial switch w.terminal.cause {
	case .Failed: s.cur.phase = "Failed"
	case .Succeeded: s.cur.phase = "Succeeded"
	case .Ambiguous: s.cur.phase = "Ambiguous"
	case .None:
		if w.active_n == 0 { s.cur.phase = "Ready" }
		else if w.active_n == 1 {
			if w.active[0].key.attempt != w.highest_attempt { return false }
			s.cur.phase = "Reserved" if w.active[0].phase == .Reserved else "Dispatched"
		} else { return false }
	case: return false
	}
	return true
}

open_owner :: proc(s: ^State, actor: int) -> bool {
	token, status := store.acquire(&s.owner,i32(s.root),s.device,s.inode)
	if status.reason != .None || token == 0 { return false }
	s.token = token
	s.cur.owner = actor
	s.cur.dirty = false
	return true
}

takeover :: proc(s: ^State) -> bool {
	head, stamp, st := store.rebuild(&s.owner,s.token,s.header,binding(s),s.stamp.revision,s.stamp.digest,nil,nil,s.a,s.b)
	if st.reason != .None || head == nil || stamp.digest != s.stamp.digest { return false }
	if head == s.b { s.a,s.b = s.b,s.a }
	s.stamp = stamp
	if !observe(s) || s.cur.phase != s.prev.phase || s.cur.attempt != s.prev.attempt { return false }
	if head.terminal.cause == .None {
		// The recovery fence is observable only through public calls: a
		// correctly prepared ordinary append must be rejected until recover
		// commits (or idles). Never branch on the owner's internal flag.
		probe := rs.Command{event={op=.Reserve}}
		if head.active_n != 0 {
			probe.key = head.active[0].key
			if head.active[0].phase == .Reserved { probe.op = .Dispatch } else { probe.op, probe.outcome = .Complete, .Failed }
		}
		decision := rs.prepare(head,s.plan,s.header.identity,head.revision,{now_ms=1},probe,s.b)
		if decision.status == .Prepared {
			probe_result, probe_next := store.append(&s.owner,s.token,s.stamp,head,binding(s),{now_ms=1},probe,decision.record,nil,nil,s.b)
			if probe_result.status.reason == .None || probe_next != {} { return false }
		}
		result, next := store.recover(&s.owner,s.token,s.stamp,head,binding(s),{now_ms=1},s.b)
		if result.status.reason != .None { return false }
		if result.outcome == .Committed {
			s.a,s.b = s.b,s.a
		} else if result.outcome != .Idle { return false }
		s.stamp = next
	}
	s.cur.acknowledged = int(s.stamp.revision)
	return observe(s)
}

damage :: proc(s: ^State) -> bool {
	fd := posix.openat(s.root,"0000000000000007/journal",{.RDWR})
	if fd < 0 { return false }
	defer posix.close(fd)
	b: u8
	if posix.pread(fd,&b,1,0) != 1 { return false }
	b ~= 1
	if posix.pwrite(fd,&b,1,0) != 1 { return false }
	_, st := store.inspect(&s.owner,s.token,s.header.identity,0,{})
	b ~= 1
	if posix.pwrite(fd,&b,1,0) != 1 || st.reason != .Corrupt { return false }
	s.outcome = "Corrupt"
	return observe(s)
}

// Public cancellation that fires exactly at the Select sample of a
// revision-1 append: the five samples before it (selected-image validation,
// candidate staging and post-sync validation of the 224-byte rev-1 image)
// pass and the sixth (Select) fires. The attempt has staged and synced a
// genuine candidate and reports its exact proposed digest in
// Commit_Result, but selects nothing and does not poison the owner. If the
// package's sampling points change, the phase/digest assertions at the call
// sites fail loudly rather than silently selecting.
cancel_at_select :: proc "contextless" (ctx: rawptr) -> bool {
	c := cast(^int)ctx
	c^ += 1
	return c^ >= 6
}

apply_step :: proc(s: ^State, x: Input) -> bool {
	ok := step_row(s,x)
	if !ok { s.rejected = true }
	return ok
}

step_row :: proc(s: ^State, x: Input) -> bool {
	s.prev = s.cur
	s.outcome = "Ok"
	if x.actor < 1 || x.actor > 2 || x.expected < 0 || x.expected > rs.MAX_REVISION { return false }
	if x.op != "stale" && x.expected != s.prev.head { return false }
	switch x.op {
	case "acquire", "takeover", "resolve":
		if !open_owner(s,x.actor) { return false }
		if x.op == "acquire" { return s.cur.head == 0 }
		if x.op == "takeover" { return takeover(s) }
		old := s.predecessor
		prop := s.stamp
		want := store.Resolution.Selected
		if s.proposed_stamp.revision != 0 && s.proposed_stamp.digest != s.stamp.digest {
			prop = s.proposed_stamp
			want = .Not_Selected
		}
		res, status := store.resolve(&s.owner,s.token,s.header.identity,old.revision,old.digest,prop.revision,prop.digest)
		if status.reason != .None || res != want { return false }
		s.outcome = "Selected" if want == .Selected else "Not_Selected"
		s.cur.lost = false
		s.cur.proposed = 0
		s.proposed_stamp = {}
		s.cur.acknowledged = int(status.revision)
		return release(s)
	case "contend":
		if x.actor == s.cur.owner { return false }
		other: store.Owner
		token, status := store.acquire(&other,i32(s.root),s.device,s.inode)
		if token != 0 { store.close(&other,token); return false }
		s.outcome = "Busy"
		return status.reason == .Busy
	}
	if x.actor != s.cur.owner { return false }
	switch x.op {
	case "close": return release(s)
	case "inspect": return observe(s)
	case "damage": return damage(s)
	case "create":
		result, stamp := store.create(&s.owner,s.token,s.header,binding(s),s.a)
		if result.status.reason != .None || result.digest != stamp.digest { return false }
		s.stamp = stamp
		s.cur.acknowledged = int(result.revision)
		return observe(s)
	case "beforeSelect":
		// Stage the exact Reserve successor through the public append, stop
		// it before renameat, then resolve its genuine proposed digest:
		// nothing was selected, so no dispatch authority exists.
		probe := rs.Command{event={op=.Reserve}}
		decision := rs.prepare(s.a,s.plan,s.header.identity,s.a.revision,{now_ms=1},probe,s.b)
		if decision.status != .Prepared { return false }
		s.cancel_count = 0
		cancelled, next := store.append(&s.owner,s.token,s.stamp,s.a,binding(s),{now_ms=1},probe,decision.record,nil,nil,s.b,cancel_at_select,&s.cancel_count)
		if cancelled.status.reason != .Cancelled || cancelled.status.phase != .Select || next != {} { return false }
		if cancelled.revision != s.stamp.revision+1 || cancelled.digest == {} { return false }
		res, status := store.resolve(&s.owner,s.token,s.header.identity,s.stamp.revision,s.stamp.digest,
			cancelled.revision,cancelled.digest)
		if res != .Not_Selected || status.reason != .None { return false }
		s.outcome = "Not_Selected"
		return observe(s)
	}

	cmd: rs.Command
	switch x.op {
	case "reserve", "loseAck", "loseAckMiss", "lateFail": cmd.op = .Reserve
	case "dispatch", "stale": cmd.op = .Dispatch; cmd.key = s.a.active[0].key
	case "complete", "late", "completeOk":
		cmd.op = .Complete
		cmd.key = s.a.active[0].key
		cmd.outcome = .Success if x.op == "completeOk" else .Failed
		if x.op == "late" { cmd.key.attempt = cmd.key.attempt - 1 if cmd.key.attempt > 1 else 2 }
	case: return false
	}
	decision := rs.prepare(s.a,s.plan,s.header.identity,s.a.revision,{now_ms=1},cmd,s.b)
	if x.op == "late" {
		if decision.status != .Stale { return false }
		// A late reply must also be rejected by the public append boundary,
		// not only by the pure prepare decision.
		late_result, late_next := store.append(&s.owner,s.token,s.stamp,s.a,binding(s),{now_ms=1},cmd,decision.record,nil,nil,s.b)
		if late_result.status.reason == .None || late_next != {} { return false }
		s.outcome = "Stale"
		return observe(s)
	}
	if decision.status != .Prepared { return false }
	cursor := s.stamp
	cursor.revision = u64(x.expected)
	result: store.Commit_Result
	next: store.Stamp
	releases := APPEND_RELEASES
	if x.op == "loseAckMiss" {
		// Public pre-rename cancellation: a genuine candidate is staged and
		// synced, its exact digest is reported, and nothing is selected.
		s.cancel_count = 0
		result, next = store.append(&s.owner,s.token,cursor,s.a,binding(s),{now_ms=1},cmd,decision.record,nil,nil,s.b,cancel_at_select,&s.cancel_count)
	} else {
		if x.op == "lateFail" {
			// A cancelled append may have left its staging file, which this
			// append releases first. The disk says so, not the model.
			pending: posix.stat_t
			if posix.fstatat(s.root,"0000000000000007/pending",&pending,{.SYMLINK_NOFOLLOW}) == .OK {
				releases += 1
			} else if posix.get_errno() != .ENOENT {
				return false
			}
			when store.RELEASE_FAULTS {
				s.late = {fail_at = releases}
				s.owner.release_probe = {count = &s.late}
			} else {
				return false // this build cannot replay the row
			}
		}
		result, next = store.append(&s.owner,s.token,cursor,s.a,binding(s),{now_ms=1},cmd,decision.record,nil,nil,s.b)
		s.owner.release_probe = {}
		// The owner's own record, taken before anything can refuse the row, so
		// that teardown expects what close will really report.
		if x.op == "lateFail" && s.owner.cleanup_failed { s.cur.dirty = true }
	}
	if x.op == "stale" {
		if result.status.reason != .Stale || next != {} { return false }
		s.outcome = "Stale"
		return observe(s)
	}
	if x.op == "loseAckMiss" {
		if result.status.reason != .Cancelled || result.status.phase != .Select || result.revision != s.stamp.revision+1 || result.digest == {} { return false }
		s.predecessor = s.stamp
		s.proposed_stamp = {}
		s.proposed_stamp.revision = result.revision
		s.proposed_stamp.digest = result.digest
		s.proposed_stamp.identity = s.header.identity
		// Nothing was selected; the model view is the unchanged predecessor
		// plus the genuine proposed revision, resolved on reopen.
		s.cur.lost = true
		s.cur.proposed = int(result.revision)
		s.outcome = "Lost"
		return release(s)
	}
	if result.status.reason != .None || result.revision != next.revision || result.digest != next.digest { return false }
	s.predecessor,s.stamp = s.stamp,next
	s.a,s.b = s.b,s.a
	if !observe(s) { return false }
	if x.op == "loseAck" {
		// The successor was durably selected but its acknowledgement is
		// lost to the caller. Reopen under the other actor and resolve the
		// exact predecessor/proposed pair through the public API: the
		// resolution must be Selected before the model view (lost ack,
		// acknowledged still at the predecessor) is restored.
		pred := s.predecessor
		s.proposed_stamp = next
		if !release(s) { return false }
		if !open_owner(s,3-x.actor) { return false }
		res, status := store.resolve(&s.owner,s.token,s.header.identity,pred.revision,pred.digest,next.revision,next.digest)
		if status.reason != .None || res != .Selected { return false }
		if !release(s) { return false }
		s.cur.lost = true
		s.cur.proposed = int(next.revision)
		s.cur.acknowledged = int(pred.revision)
		s.outcome = "Lost"
		return true
	}
	// Only a release that really failed marks the owner.
	if x.op == "lateFail" {
		// Another count, or a fault on another release than the last, is not
		// the directory release. An unarmed probe fails none.
		when store.RELEASE_FAULTS {
			if s.late.calls != releases || (s.late.fail_at != 0 && s.late.fail_at != s.late.calls) { return false }
		}
		if !s.owner.cleanup_failed { return false }
	}
	if decision.record.event.op == .Dispatch { s.cur.launches += 1 }
	s.cur.acknowledged = int(result.revision)
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	q.check_field(diffs,"prev",e.prev,s.prev)
	q.check_field(diffs,"cur",e.cur,s.cur)
	q.check_field(diffs,"outcome",e.outcome,s.outcome)
	if len(diffs^) != 0 { s.rejected = true }
	return len(diffs^) == 0
}

action_name :: proc(x: Input) -> string { return x.op }

main :: proc() {
	driver := q.Driver(State,Expected,Input){
		name="runstore",decode_action=decode_action,decode_expected=decode_expected,
		apply_init=apply_init,apply_step=apply_step,compare=compare,action_name=action_name,cleanup=cleanup,
	}
	os.exit(q.run_cli(driver))
}
