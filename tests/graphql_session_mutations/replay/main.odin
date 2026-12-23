package main

// External consumer of the public sessionmutations and controlsession packages.
// It replays odin/sessionmutations/session_mutations.qnt traces through the
// production execute. Only recorded inputs reach production. Expected fields
// are decoded on their own and compared, never written into the state. Trace
// strings are decoded to closed alphabets before use.

import "core:mem"
import "core:os"
import cs "../../../odin/controlsession"
import sm "../../../odin/sessionmutations"
import q "../../../vendor/raven/quint-odin"

GENERATION :: 7
REVISION :: 12
WORKFLOW :: "wf"
SESSION :: "7"
ROOT_RUN :: 7

FIELDS := [?]string {
	"op", "verb", "question", "inReq", "inAnswer", "inHead", "inFresh", "inWrite", "inBack", "inExpire",
	"code", "accepted", "result", "session", "diagnostic", "reads", "writes", "reserved", "dispatches",
	"admissions", "settlements", "observations", "replies", "retired",
}

Op :: enum u8 {Init, Operate, Retire}
Req :: enum u8 {Ok, Wrong_Id, Override, Bad_Shape}
Head :: enum u8 {Pending, Succeeded, Failed, Cancelled, Unknown, Absent, Read_Fail}
Write :: enum u8 {Confirmed, Refused, Unconfirmed, Unadmitted}
Back :: enum u8 {Running, Completed, Failed, Cancelled, Drift, Read_Fail}
Expire :: enum u8 {Never, Before, During}

OPS := [Op]string{.Init = "init", .Operate = "operate", .Retire = "retire"}
REQS := [Req]string{.Ok = "ok", .Wrong_Id = "wrongId", .Override = "override", .Bad_Shape = "badShape"}
HEADS := [Head]string {
	.Pending = "pending", .Succeeded = "succeeded", .Failed = "failed", .Cancelled = "cancelled",
	.Unknown = "unknown", .Absent = "absent", .Read_Fail = "readFail",
}
WRITES := [Write]string{.Confirmed = "confirmed", .Refused = "refused", .Unconfirmed = "unconfirmed", .Unadmitted = "unadmitted"}
BACKS := [Back]string {
	.Running = "running", .Completed = "completed", .Failed = "failed", .Cancelled = "cancelled",
	.Drift = "drift", .Read_Fail = "readFail",
}
EXPIRES := [Expire]string{.Never = "never", .Before = "before", .During = "during"}
VERBS := [sm.Verb]string{.Stop = "Stop", .Resume = "Resume", .Continue = "Continue"}
DIAGNOSTICS := [sm.Diagnostic]string {
	.None = "", .Cancelled_Session = "cancelled", .Input_After_Completed = "afterCompleted", .Input_After_Cancelled = "afterCancelled",
}

Action :: struct {
	op:       Op,
	verb:     sm.Verb,
	question: bool,
	req:      Req,
	answer:   bool,
	head:     Head,
	current:  bool,
	write:    Write,
	back:     Back,
	expire:   Expire,
}

// The observable answer. Strings are production or closed alphabet constants.
Seen :: struct {
	code, result, session, diagnostic:                                        string,
	accepted:                                                                 bool,
	reads, writes:                                                            int,
	reserved, dispatches, admissions, settlements, observations, replies:    int,
	retired:                                                                  bool,
}

State :: struct {
	authority:     cs.Control,
	binding:       sm.Binding,
	input:         Action,
	reply:         sm.Reply,
	reads, writes: int,
	read_now:      int, // reads of the current request
	written:       bool,
	answered:      bool, // the answer the owner received matched the request
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

word :: proc(row: q.Record, name: string, alphabet: [$E]string) -> (out: E, err: q.Decode_Error) {
	text := q.expect_string(q.field_value(row, name)) or_return
	for candidate, key in alphabet {
		if candidate == text { return key, nil }
	}
	return out, fault("value outside the model alphabet")
}

flag :: proc(row: q.Record, name: string) -> (out: bool, err: q.Decode_Error) {
	return q.expect_bool(q.field_value(row, name))
}

count :: proc(row: q.Record, name: string) -> (out: int, err: q.Decode_Error) {
	x := q.expect_int(q.field_value(row, name), int) or_return
	if x < 0 || x > 1024 { return 0, fault("count outside the model alphabet") }
	return x, nil
}

model_record :: proc(row: q.Record) -> (inner: q.Record, err: q.Decode_Error) {
	q.require_exact_fields(row, []string{"st"}) or_return
	inner = q.expect_record(q.field_value(row, "st")) or_return
	q.require_exact_fields(inner, FIELDS[:]) or_return
	return
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (action: Action, err: q.Decode_Error) {
	r := model_record(row) or_return
	action.op = word(r, "op", OPS) or_return
	action.verb = word(r, "verb", VERBS) or_return
	action.question = flag(r, "question") or_return
	action.req = word(r, "inReq", REQS) or_return
	action.answer = flag(r, "inAnswer") or_return
	action.head = word(r, "inHead", HEADS) or_return
	action.current = flag(r, "inFresh") or_return
	action.write = word(r, "inWrite", WRITES) or_return
	action.back = word(r, "inBack", BACKS) or_return
	action.expire = word(r, "inExpire", EXPIRES) or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (seen: Seen, err: q.Decode_Error) {
	r := model_record(row) or_return
	seen.code = q.expect_string(q.field_value(r, "code")) or_return
	seen.result = q.expect_string(q.field_value(r, "result")) or_return
	seen.session = q.expect_string(q.field_value(r, "session")) or_return
	seen.diagnostic = q.expect_string(q.field_value(r, "diagnostic")) or_return
	seen.accepted = flag(r, "accepted") or_return
	seen.reads = count(r, "reads") or_return
	seen.writes = count(r, "writes") or_return
	seen.reserved = count(r, "reserved") or_return
	seen.dispatches = count(r, "dispatches") or_return
	seen.admissions = count(r, "admissions") or_return
	seen.settlements = count(r, "settlements") or_return
	seen.observations = count(r, "observations") or_return
	seen.replies = count(r, "replies") or_return
	seen.retired = flag(r, "retired") or_return
	return
}

head_outcome :: proc(head: Head) -> sm.Head_Outcome {
	switch head {
	case .Pending: return .Pending
	case .Succeeded: return .Succeeded
	case .Failed: return .Workflow_Failed
	case .Cancelled: return .Cancelled
	case .Unknown, .Absent, .Read_Fail: return .Unknown
	}
	return .Unknown
}

observe :: proc(ctx: rawptr) -> sm.Observation {
	s := cast(^State)ctx
	s.reads += 1
	s.read_now += 1
	in_ := s.input
	if s.read_now == 1 {
		#partial switch in_.head {
		case .Absent: return {status = .Absent}
		case .Read_Fail: return {status = .Failed}
		}
		revision: u64 = REVISION if in_.current else REVISION + 1
		return {status = .Confirmed, revision = revision, outcome = head_outcome(in_.head), root = ROOT_RUN}
	}
	after := sm.Observation{status = .Confirmed, revision = REVISION + 1, root = ROOT_RUN}
	switch in_.back {
	case .Running: after.outcome = .Pending
	case .Completed: after.outcome = .Succeeded
	case .Failed: after.outcome = .Workflow_Failed
	case .Cancelled: after.outcome = .Cancelled
	case .Drift: after.revision = REVISION + 2
	case .Read_Fail: after.status = .Failed
	}
	return after
}

dispatch :: proc(ctx: rawptr, action: sm.Owner_Action, answer: bool) -> sm.Write_Result {
	s := cast(^State)ctx
	s.writes += 1
	s.written = true
	s.answered = action != .Continue || answer == s.input.answer
	if s.input.write == .Confirmed || s.input.write == .Unconfirmed {
		_ = cs.cs_admit(&s.authority, GENERATION, sm.scope(s.binding), REVISION, true)
	}
	return {
		confirmed = s.input.write == .Confirmed || s.input.write == .Unadmitted,
		revision = REVISION + 1,
		terminal = s.input.back != .Running && s.input.back != .Drift && s.input.back != .Read_Fail,
	}
}

live :: proc(ctx: rawptr) -> bool {
	s := cast(^State)ctx
	switch s.input.expire {
	case .Never: return true
	case .Before: return false
	case .During: return !s.written
	}
	return false
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != .Init { return false }
	s^ = {}
	s.binding = {verb = action.verb, workflow_id = WORKFLOW, session_id = SESSION, question = action.question}
	s.answered = true
	return cs.cs_init(&s.authority, sm.scope(s.binding), GENERATION, REVISION)
}

apply_step :: proc(s: ^State, action: Action) -> bool {
	s.input = action
	s.reply = {}
	s.read_now = 0
	s.written = false
	switch action.op {
	case .Init:
		return false
	case .Retire:
		_ = cs.cs_retire(&s.authority)
	case .Operate:
		request := sm.Request{verb = s.binding.verb, workflow_id = WORKFLOW, session_id = SESSION}
		if s.binding.verb == .Continue {
			request.input = .Empty
			if s.binding.question { request.input = .Answer_True if action.answer else .Answer_False }
		}
		switch action.req {
		case .Ok:
		case .Wrong_Id: request.workflow_id = "other"
		case .Override: request.has_reason = true
		case .Bad_Shape: if s.binding.verb == .Continue { request.input = .Other }
		}
		owner := sm.Owner{ctx = s, observe = observe, dispatch = dispatch, live = live}
		s.reply = sm.execute(&s.authority, GENERATION, s.binding, request, owner)
	}
	// An answer that differs from the request is a state no model trace has.
	return s.answered
}

compare :: proc(s: ^State, expected: Seen, diffs: ^[dynamic]q.Field_Diff) -> bool {
	c := &s.authority
	ok := q.check_field(diffs, "code", expected.code, sm.code_name(s.reply.code))
	ok = q.check_field(diffs, "accepted", expected.accepted, s.reply.accepted) && ok
	ok = q.check_field(diffs, "result", expected.result, sm.status_name(s.reply.result)) && ok
	ok = q.check_field(diffs, "session", expected.session, sm.status_name(s.reply.session)) && ok
	ok = q.check_field(diffs, "diagnostic", expected.diagnostic, DIAGNOSTICS[s.reply.diagnostic]) && ok
	ok = q.check_field(diffs, "reads", expected.reads, s.reads) && ok
	ok = q.check_field(diffs, "writes", expected.writes, s.writes) && ok
	ok = q.check_field(diffs, "reserved", expected.reserved, int(c.reserved)) && ok
	ok = q.check_field(diffs, "dispatches", expected.dispatches, int(c.dispatches)) && ok
	ok = q.check_field(diffs, "admissions", expected.admissions, int(c.admissions)) && ok
	ok = q.check_field(diffs, "settlements", expected.settlements, int(c.settlements)) && ok
	ok = q.check_field(diffs, "observations", expected.observations, int(c.observations)) && ok
	ok = q.check_field(diffs, "replies", expected.replies, int(c.replies)) && ok
	ok = q.check_field(diffs, "retired", expected.retired, c.retired) && ok
	return ok
}

action_name :: proc(action: Action) -> string {
	return OPS[action.op]
}

cleanup :: proc(s: ^State) {}

main :: proc() {
	driver := q.Driver(State, Seen, Action) {
		name            = "session_mutations",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
		cleanup         = cleanup,
	}
	os.exit(q.run_cli(driver))
}
