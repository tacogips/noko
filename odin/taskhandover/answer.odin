package taskhandover

// Pure admission and settlement of the answerTask operation
// (docs/migration/noko-graphql-answer-task.md). No host, storage or transport
// import. The host reads the packet, calls the continuation and reopens the
// journal. These procedures only decide what those observations mean.

// The revision is stored little-endian as the last eight bytes of a question id.
QUESTION_REVISION_HEX :: 16
MAX_ACTOR_BYTES :: 128

Answer_Code :: enum u8 {
	Ok,
	Unauthorized,
	Invalid_Input,
	Not_Found,
	Conflict,
	Internal,
}

// What the request shows before any store operation.
Answer_Request :: struct {
	identity, principal_supplied, principal_equal: bool,
	ids_valid, task_equal, question_equal:         bool,
	answer_shape_ok:                               bool,
}

// A supplied principal is compared before any domain validation.
answer_request_code :: proc(r: Answer_Request) -> Answer_Code {
	if !r.identity || (r.principal_supplied && !r.principal_equal) {return .Unauthorized}
	if !r.ids_valid {return .Invalid_Input}
	if !r.task_equal || !r.question_equal {return .Unauthorized}
	if !r.answer_shape_ok {return .Invalid_Input}
	return .Ok
}

// The launch grant. question is borrowed from the host.
Answer_Scope :: struct {
	generation, run_id, revision: u64,
	question:                     string,
}

// The identity of one verified sealed packet.
Answer_Pin :: struct {
	handover, request:    [ID_BYTES]u8,
	digest:               [64]u8,
	instance, park_chain: [32]u8,
}

// What one verified lookup shows. question is borrowed from the lookup.
Answer_View :: struct {
	found, current, terminal, needs_answer, presence: bool,
	generation, run_id:                               u64,
	question:                                         string,
	pin:                                              Answer_Pin,
}

answer_question_revision :: proc(question: string) -> (u64, bool) {
	if !question_id_ok(question) {return 0, false}
	tail := question[len(question) - QUESTION_REVISION_HEX:]
	value: u64
	for i in 0 ..< QUESTION_REVISION_HEX / 2 {
		high, low := hex_value(tail[2 * i]), hex_value(tail[2 * i + 1])
		value |= u64(high << 4 | low) << uint(8 * i)
	}
	return value, true
}

@(private = "file")
hex_value :: proc(c: u8) -> u8 {
	return c - '0' if c <= '9' else c - 'a' + 10
}

// The current sealed input packet of exactly the granted attempt, still waiting.
// An older packet or a newer pending question never substitutes for it.
answer_view_code :: proc(scope: Answer_Scope, view: Answer_View) -> Answer_Code {
	if !view.found {return .Not_Found}
	if view.question != scope.question || view.generation != scope.generation || view.run_id != scope.run_id {return .Conflict}
	if !view.current || view.terminal || view.presence || !view.needs_answer {return .Conflict}
	when TASKHANDOVER_MUTANT != "answer_revision" {
		revision, ok := answer_question_revision(view.question)
		if !ok || revision != scope.revision {return .Conflict}
	}
	return .Ok
}

// The check repeated under the run owner, immediately before the answer.
answer_admit :: proc(scope: Answer_Scope, pinned: Answer_Pin, view: Answer_View) -> bool {
	return answer_view_code(scope, view) == .Ok && view.pin == pinned
}

Answer_Delivery :: enum u8 {
	Confirmed,
	Refused,
	Unavailable,
	Failed,
}

// Evidence reopened after a confirmed continuation.
Answer_Evidence :: struct {
	head_equal:     bool, // reopened head revision equals the confirmed revision
	park_found:     bool, // the confirmed Park at the granted revision
	answers:        int, // later answer records of that serial and attempt
	value_equal:    bool, // the recorded Boolean is the submitted one
	packet_settled: bool, // the same packet no longer needs an answer
}

answer_evidence_complete :: proc(e: Answer_Evidence) -> bool {
	return e.head_equal && e.park_found && e.answers == 1 && e.value_equal && e.packet_settled
}

// Success needs one admission, a confirmed continuation and complete evidence.
// An uncertain effect is never reported as rolled back.
answer_settle_code :: proc(delivery: Answer_Delivery, admissions: int, evidence: Answer_Evidence) -> Answer_Code {
	switch delivery {
	case .Refused, .Unavailable:
		return .Conflict
	case .Failed:
		return .Internal
	case .Confirmed:
	}
	if admissions != 1 || !answer_evidence_complete(evidence) {return .Internal}
	return .Ok
}

// The trusted launcher names the actor. Printable ASCII without spaces.
answer_actor_ok :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > MAX_ACTOR_BYTES {return false}
	for i in 0 ..< len(s) {
		if s[i] <= ' ' || s[i] > '~' {return false}
	}
	return true
}
