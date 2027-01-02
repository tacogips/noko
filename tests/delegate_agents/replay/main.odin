package main

// The trace supplies inputs. A private topic directory, drone DB and run
// lock supply outputs. The second policy directory has identical edits but
// a different inode, so changing the named owner cannot carry authority.

import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import q "../../../vendor/raven/quint-odin"
import d "../../../odin/delegate"
import store "../../../odin/delegate/store"
import tp "../../../odin/topics"
import ts "../../../odin/topics/store"
import wb "../../../odin/workboard"

STATE_VARS := [?]string{"inp", "row", "lock", "owner", "launches", "settlements", "crashed", "cancelReq", "endState",
	"launchedAfterCrash", "dead", "auth"}
INPUT_FIELDS := [?]string{"op", "ev", "res", "actor"}
AUTH_FIELDS := [?]string{"revision", "life", "scope", "captured", "capturedScope", "grant", "reason", "launchViolation", "claimViolation"}

ROWS := [?]string{"queued", "starting", "running", "completed", "truncated", "failedError", "cancelled", "unknown", "none"}
EVENTS := [?]string{"claim", "withdraw", "firstEvent", "settle", "ownerLost"}
OPS := [?]string{"init", "insert", "event", "refused", "lock", "launch", "crash", "cancel",
	"pause", "resume", "restart", "swap", "revoke", "denyInsert", "denyClaim", "denyStart"}

Op :: enum {Init, Insert, Event, Refused, Lock, Launch, Crash, Cancel, Pause, Resume, Restart, Swap, Revoke, Deny_Insert, Deny_Claim, Deny_Start}

Step :: struct {
	op: Op,
	actor: int,
	event: d.Event,
	result: d.State,
}

Observation :: struct {
	row, lock, owner, launches, settlements, revision, scope, captured, captured_scope: int,
	crashed, cancel, launched_after_crash, grant, launch_violation, claim_violation: bool,
	end_state, life, reason: string,
	dead: bit_set[1..=2],
}

State :: struct {
	root, raw: string, // owned by this trace
	fd: i32,
	topics: [2]i32,
	ids: [2]d.Topic_File,
	app: d.Topic_File,
	db: store.Store,
	run_lock: store.Lock,
	input_r: store.Record,
	input_l: store.Launch,
	last_reason: d.Topic_Reason,
	ob: Observation,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

code_of :: proc(table: []string, text: string) -> int {
	for entry, i in table {if entry == text {return i}}
	return -1
}

get_str :: proc(r: q.Record, name: string) -> (string, q.Decode_Error) {
	return q.expect_string(q.field_value(r, name))
}

get_int :: proc(r: q.Record, name: string) -> (int, q.Decode_Error) {
	return q.expect_int(q.field_value(r, name), int)
}

get_bool :: proc(r: q.Record, name: string) -> (bool, q.Decode_Error) {
	return q.expect_bool(q.field_value(r, name))
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (step: Step, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	rec := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(rec, INPUT_FIELDS[:]) or_return
	op := get_str(rec, "op") or_return
	ev := get_str(rec, "ev") or_return
	res := get_str(rec, "res") or_return
	code := code_of(OPS[:], op)
	if code < 0 {return step, fault("unknown operation")}
	step.op = Op(code)
	step.actor = get_int(rec, "actor") or_return
	if (step.op == .Lock && (step.actor < 1 || step.actor > 2)) || (step.op != .Lock && step.actor != 0) {
		return step, fault("unexpected actor")
	}
	if ev != "" {
		code = code_of(EVENTS[:], ev)
		if code < 0 {return step, fault("unknown event")}
		step.event = d.Event(code)
	} else if step.op == .Event || step.op == .Refused {return step, fault("missing event")}
	if res != "" {
		code = code_of(ROWS[:8], res)
		if code < 0 {return step, fault("unknown result")}
		step.result = d.State(code)
	}
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Observation, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	text := get_str(row, "row") or_return
	e.row = code_of(ROWS[:], text)
	if e.row < 0 {return e, fault("unknown row")}
	e.lock = get_int(row, "lock") or_return
	e.owner = get_int(row, "owner") or_return
	e.launches = get_int(row, "launches") or_return
	e.settlements = get_int(row, "settlements") or_return
	e.crashed = get_bool(row, "crashed") or_return
	e.cancel = get_bool(row, "cancelReq") or_return
	e.launched_after_crash = get_bool(row, "launchedAfterCrash") or_return
	e.end_state = get_str(row, "endState") or_return
	dead := q.expect_set(q.field_value(row, "dead")) or_return
	for value in dead {
		actor := q.expect_int(value, int) or_return
		if actor < 1 || actor > 2 {return e, fault("unknown dead owner")}
		e.dead += {actor}
	}
	auth := q.expect_record(q.field_value(row, "auth")) or_return
	q.require_exact_fields(auth, AUTH_FIELDS[:]) or_return
	e.revision = get_int(auth, "revision") or_return
	e.scope = get_int(auth, "scope") or_return
	e.captured = get_int(auth, "captured") or_return
	e.captured_scope = get_int(auth, "capturedScope") or_return
	e.life = get_str(auth, "life") or_return
	e.grant = get_bool(auth, "grant") or_return
	e.reason = get_str(auth, "reason") or_return
	e.launch_violation = get_bool(auth, "launchViolation") or_return
	e.claim_violation = get_bool(auth, "claimViolation") or_return
	return
}

topic_id :: proc() -> tp.Topic_ID {
	id, _ := wb.topic_make("topic:general")
	return id
}

open_dir :: proc(path: string) -> i32 {
	name, err := strings.clone_to_cstring(path, context.temp_allocator)
	if err != nil {return -1}
	return i32(posix.open(name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
}

file_id :: proc(fd: i32) -> (d.Topic_File, bool) {
	st: posix.stat_t
	if posix.fstat(posix.FD(fd), &st) != .OK {return {}, false}
	return {u64(u32(st.st_dev)), u64(st.st_ino)}, true
}

apply_init :: proc(s: ^State, step: Step) -> bool {
	s.fd = -1
	s.topics = {-1, -1}
	if step.op != .Init {return false}
	root, err := os.make_directory_temp("", "delegate-replay-*", context.allocator)
	if err != nil {return false}
	s.root = root
	s.fd = open_dir(root)
	var_ok: bool
	s.app, var_ok = file_id(s.fd)
	if !var_ok {return false}
	for suffix, i in ([]string{"/topics-a", "/topics-b"}) {
		path, allocated := strings.concatenate({root, suffix}, context.temp_allocator)
		if allocated != nil || os.make_directory(path, os.perm(0o700)) != nil {return false}
		s.topics[i] = open_dir(path)
		s.ids[i], var_ok = file_id(s.topics[i])
		if !var_ok || ts.seed_default(s.topics[i], 1) != .None {return false}
	}
	status: store.Status
	s.db, status = store.open(s.fd, root, .Create)
	if status != .Ok {return false}
	s.input_r = {id = "trace", topic = "topic:general", working_dir = root, model = "fixture", deadline_ms = 1000}
	s.input_l = {"trace", "/fixture", root}
	s.ob.scope = 1
	s.ob.grant = true
	s.last_reason = .Allowed
	return true
}

cleanup :: proc(s: ^State) {
	store.lock_release(&s.run_lock)
	store.close(&s.db)
	if s.root == "" {return}
	for fd in s.topics {if fd >= 0 {_ = posix.close(posix.FD(fd))}}
	if s.fd >= 0 {_ = posix.close(posix.FD(s.fd))}
	_ = os.remove_all(s.root)
	delete(s.root)
	delete(s.raw)
}

scope :: proc(s: ^State) -> store.Topic_Scope {
	i := s.ob.scope - 1
	return {
		s.topics[i], s.app, s.ids[i], 1, s,
		proc(data: rawptr) -> d.Topic_Reason {return .Allowed},
		proc(data: rawptr, r: store.Record, l: store.Launch, grant: store.Launch_Grant) -> bool {
			return (^State)(data).ob.grant
		},
	}
}

save_grant :: proc(s: ^State, bytes: string, result: store.Topic_Result) -> bool {
	raw, err := strings.clone(bytes)
	if err != nil {return false}
	delete(s.raw)
	s.raw = raw
	s.ob.captured = int(result.observed.binding.revision)
	s.ob.captured_scope = s.ob.scope
	return true
}

insert :: proc(s: ^State, result: d.State, denial: bool) -> bool {
	mode: store.Launch_Mode = .Direct if result == .Starting else .Hosted
	_, evidence, got := store.authorized_insert(&s.db, scope(s), s.input_r, s.input_l, result,
		{mode = mode, explicit = true})
	if denial {
		s.last_reason = got.reason
		return got.reason != .Allowed && got.status == .Ok
	}
	if got.reason != .Allowed || got.status != .Ok {return false}
	if result == .Starting {s.ob.owner = s.ob.lock}
	return save_grant(s, evidence, got)
}

claim :: proc(s: ^State, denied: bool) -> bool {
	r, l, raw, got := store.authorized_claim(&s.db, scope(s), s.input_r.id, 123)
	if denied {
		s.last_reason = got.reason
		row, status := store.get(&s.db, s.input_r.id)
		if !got.withdrawn || got.status != .Ok || status != .Ok ||
		   row.state != .Cancelled || row.reason != d.topic_reason(got.reason) {return false}
		store.lock_release(&s.run_lock)
		s.ob.lock = 0
		s.ob.settlements += 1
		s.ob.end_state = "cancelled"
		return true
	}
	if got.status != .Ok || got.reason != .Allowed || raw != s.raw ||
	   r.id != s.input_r.id || l != s.input_l {return false}
	v, why := ts.get(scope(s).dir, 1, topic_id())
	s.ob.claim_violation ||= why != .None || v.life != .Active || int(v.revision) != s.ob.captured ||
		s.ob.captured_scope != s.ob.scope || !s.ob.grant
	s.ob.owner = s.ob.lock
	return true
}

launch :: proc(s: ^State, denied: bool) -> bool {
	result := store.authorized_start(&s.db, scope(s), s.input_r, s.input_l, s.raw, s,
		proc(data: rawptr, grant: store.Launch_Grant) -> d.Topic_Reason {
			s := (^State)(data)
			policy, got := ts.get(scope(s).dir, 1, topic_id())
			r, row := store.get(&s.db, s.input_r.id)
			s.ob.launch_violation ||= got != .None || row != .Ok || r.state != .Starting || r.cancel_requested ||
				!s.ob.grant || policy.life != .Active || u64(policy.revision) != grant.binding.revision ||
				grant.binding.directory != scope(s).directory || !s.run_lock.held || s.ob.launches != 0
			s.ob.launched_after_crash ||= s.ob.crashed
			s.ob.launches += 1
			return .Allowed
		})
	if !denied {return result.status == .Ok && result.reason == .Allowed}
	s.last_reason = result.reason
	return result.status == .Ok && result.reason != .Allowed
}

row_event :: proc(s: ^State, step: Step) -> bool {
	r, status := store.get(&s.db, s.input_r.id)
	if status != .Ok {return false}
	predicted, accepted := d.step(r.state, step.event, step.result)
	if step.op == .Refused {return !accepted}
	if !accepted {return false}
	switch step.event {
	case .Claim: return claim(s, false)
	case .First_Event: status = store.progress(&s.db, r.id, 1, 0)
	case .Owner_Lost: status = store.lost(&s.db, r.id)
	case .Withdraw: status = store.withdraw(&s.db, r.id, "")
	case .Settle:
		reason := d.topic_reason(s.last_reason) if step.op == .Deny_Start else ""
		status = store.settle(&s.db, r.id, step.result, reason, "", "", "", 0)
	}
	if status != .Ok {return false}
	observed, got := store.get(&s.db, r.id)
	if got != .Ok || observed.state != predicted {return false}
	if step.op == .Deny_Start && observed.reason != d.topic_reason(s.last_reason) {return false}
	if d.terminal(observed.state) {
		s.ob.settlements += 1
		s.ob.end_state = ROWS[int(observed.state)]
	}
	if step.event == .Settle {
		store.lock_release(&s.run_lock)
		s.ob.lock = 0
	}
	return true
}

apply_step :: proc(s: ^State, step: Step) -> bool {
	switch step.op {
	case .Init: return false
	case .Insert, .Deny_Insert: return insert(s, step.result, step.op == .Deny_Insert)
	case .Event, .Refused: return row_event(s, step)
	case .Lock:
		if step.actor in s.ob.dead || store.lock_acquire(&s.run_lock, s.fd, "run-trace.lock", false) != .Free {return false}
		s.ob.lock = step.actor
	case .Launch: return launch(s, false)
	case .Crash:
		r, status := store.get(&s.db, s.input_r.id)
		s.ob.crashed ||= status == .Ok && (r.state == .Starting || r.state == .Running)
		s.ob.dead += {s.ob.lock}
		store.lock_release(&s.run_lock)
		s.ob.lock = 0
	case .Cancel:
		_, status := store.request_cancel(&s.db, s.input_r.id)
		return status == .Ok
	case .Pause, .Resume:
		op: tp.Op = tp.Pause{} if step.op == .Pause else tp.Resume{}
		for fd in s.topics {
			if ts.apply_default(fd, 1, topic_id(), op).reason != .None {return false}
		}
	case .Restart:
		store.close(&s.db)
		status: store.Status
		s.db, status = store.open(s.fd, s.root, .Create)
		return status == .Ok
	case .Swap: s.ob.scope = 2
	case .Revoke: s.ob.grant = false
	case .Deny_Claim: return claim(s, true)
	case .Deny_Start: return launch(s, true) && row_event(s, step)
	}
	return true
}

compare :: proc(s: ^State, e: Observation, diffs: ^[dynamic]q.Field_Diff) -> bool {
	actual := s.ob
	r, status := store.get(&s.db, s.input_r.id)
	if status != .Ok && status != .Not_Found {return false}
	actual.row = int(r.state) if status == .Ok else 8
	actual.cancel = r.cancel_requested
	check_lock := store.lock_probe(s.fd, "run-trace.lock")
	if check_lock == .Failed || (check_lock == .Held) != (actual.lock != 0) {return false}
	current, why := ts.get(scope(s).dir, 1, topic_id())
	if why != .None {return false}
	actual.revision = int(current.revision)
	actual.life = "active" if current.life == .Active else "paused" if current.life == .Paused else "unexpected"
	actual.reason = d.topic_reason(s.last_reason)
	return q.check_field(diffs, "observation", e, actual)
}

action_name :: proc(step: Step) -> string {return OPS[int(step.op)]}

main :: proc() {
	driver := q.Driver(State, Observation, Step) {
		name = "delegate", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	os.exit(q.run_cli(driver))
}
