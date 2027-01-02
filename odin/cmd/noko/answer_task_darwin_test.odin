#+test
#+build darwin
package main

// Host tests of the answer profile over injected store operations. Real stores,
// processes and loopback sockets belong to tests/graphql_answer_task.

import "core:mem"
import "core:strings"
import "core:testing"
import runhost "../../runhost"
import rs "../../runtimesession"
import gql "../../../vendor/odin-graphql/graphql"

@(private = "file")
ANSWER_ROOT :: "/CANARY-ANSWER-ROOT/store"
// The last eight bytes of a question id are its little-endian Park revision 12.
@(private = "file")
ANSWER_Q :: CONTROL_Q_UNIT + CONTROL_Q_UNIT + CONTROL_Q_UNIT + CONTROL_Q_UNIT + CONTROL_Q_UNIT + CONTROL_Q_UNIT + CONTROL_Q_UNIT +
	CONTROL_Q_UNIT + CONTROL_Q_UNIT + CONTROL_Q_UNIT + CONTROL_Q_UNIT + CONTROL_Q_UNIT + CONTROL_Q_UNIT + "0c00000000000000"
@(private = "file")
ANSWER_PARK :: u64(12)
@(private = "file")
ANSWER_HEAD :: u64(17)

@(private = "file")
ANSWER_SELECTION :: ` { taskId taskState decisionKind requestId errors { code message } } }`
@(private = "file")
ANSWER_SUCCESS :: `{"data":{"answerTask":{"taskId":"t-a","taskState":"scheduled","decisionKind":"answer","requestId":null,"errors":[]}}}`

@(private = "file")
Answer_Fake :: struct {
	lookups, delivers, pages:    int,
	sealed:                      runhost.Task_Sealed,
	found:                       bool,
	lookup_code, recheck_code:   runhost.Task_Code,
	drift, paged, drop_record:   bool,
	outcome:                     runhost.Control_Outcome,
	recorded, value:             bool,
}

@(private = "file")
answer_text :: proc(text: ^runhost.Task_Text, s: string) {
	text.n = copy(text.b[:], s)
}

@(private = "file")
answer_fake :: proc() -> (f: Answer_Fake) {
	f.found, f.outcome = true, .Confirmed
	f.sealed.current, f.sealed.needs_answer = true, true
	f.sealed.generation, f.sealed.run_id = 1, 7
	answer_text(&f.sealed.question_id, ANSWER_Q)
	answer_text(&f.sealed.handover, "h-0123456789abcdef0123456789abcdef")
	answer_text(&f.sealed.request, "x-0123456789abcdef0123456789abcdef")
	return
}

@(private = "file")
answer_fake_lookup :: proc(ctx: rawptr, root, topic, task: string) -> (runhost.Task_Sealed, bool, runhost.Task_Code) {
	f := cast(^Answer_Fake)ctx
	f.lookups += 1
	sealed := f.sealed
	if f.recorded { sealed.needs_answer = false }
	// The second lookup is the recheck under the run owner.
	if f.lookups == 2 {
		if f.drift { sealed.digest[0] = 1 }
		if f.recheck_code != .None { return {}, false, f.recheck_code }
	}
	return sealed, f.found, f.lookup_code
}

@(private = "file")
answer_fake_deliver :: proc(ctx: rawptr, req: runhost.Request, guard: ^runhost.Control_Guard) -> runhost.Control_Result {
	f := cast(^Answer_Fake)ctx
	f.delivers += 1
	f.value = req.answer
	if guard.op != .Continue || guard.revision != ANSWER_PARK || !guard.admit(guard.admit_ctx) { return {outcome = .Refused} }
	f.recorded = f.outcome == .Confirmed && !f.drop_record
	return {outcome = f.outcome, revision = ANSWER_HEAD}
}

@(private = "file")
answer_fake_events :: proc(ctx: rawptr, root: string, run_id, after, limit: u64) -> (runhost.Event_Page, bool) {
	f := cast(^Answer_Fake)ctx
	f.pages += 1
	page := runhost.Event_Page{session_id = run_id, head_revision = ANSWER_HEAD, next_after = ANSWER_PARK}
	park := runhost.Event_Row{revision = ANSWER_PARK, kind = .Park, has_key = true, serial = 3, attempt = 3}
	given := runhost.Event_Row{revision = ANSWER_PARK + 1, kind = .Answer_True if f.value else .Answer_False, has_key = true, serial = 3, attempt = 3}
	if after < ANSWER_PARK {
		page.rows[0], page.count = park, 1
		if f.paged {
			page.has_more = true
			return page, true
		}
	}
	if f.recorded {
		page.rows[page.count] = given
		page.count += 1
	}
	return page, true
}

@(private = "file")
answer_host :: proc(t: ^testing.T, server: ^Answer_Server, fake: ^Answer_Fake, identified := true) {
	answer_server_init(server, {root = ANSWER_ROOT, topic = "topic:demo", task = "t-a", actor = "operator-1", question = ANSWER_Q, generation = 1, run_id = 7, revision = ANSWER_PARK})
	server.ports = {ctx = rawptr(fake), lookup = answer_fake_lookup, deliver = answer_fake_deliver, events = answer_fake_events}
	testing.expect(t, answer_server_mount_ok(server))
	testing.expect(t, rs.rs_prepare(&server.session, true) && rs.rs_bind(&server.session, true))
	testing.expect(t, rs.rs_begin(&server.session))
	if identified { testing.expect(t, rs.rs_identify(&server.session, true)) }
}

@(private = "file")
answer_document :: proc(task, question, answer: string, extra := "", selection := ANSWER_SELECTION) -> string {
	return strings.concatenate({`{"query":"mutation { answerTask(input: {taskId: \"`, task, `\", questionId: \"`, question,
		`\", answer: `, answer, extra, `})`, selection, `"}`}, context.temp_allocator)
}

@(private = "file")
answer_send :: proc(t: ^testing.T, server: ^Answer_Server, body: string, principal: rawptr = nil) -> string {
	who := principal if principal != nil else answer_principal(server)
	response, err := answer_execute_proc(rawptr(server), who, transmute([]byte)body, work_limits(), context.allocator)
	defer gql.destroy_response(&response, context.allocator)
	testing.expect_value(t, err, gql.Exec_Error.None)
	text := strings.clone(string(response.body), context.temp_allocator)
	testing.expect(t, !strings.contains(text, "CANARY"), text)
	return text
}

// One fresh host per call, so each attempt has its own single dispatch.
@(private = "file")
answer_once :: proc(t: ^testing.T, fake: ^Answer_Fake, body: string) -> (text: string, server: Answer_Server) {
	host := new(Answer_Server)
	defer free(host)
	answer_host(t, host, fake)
	text = answer_send(t, host, body)
	return text, host^
}

@(private = "file")
answer_refusal :: proc(code, message: string) -> string {
	return strings.concatenate({`{"data":{"answerTask":{"taskId":null,"taskState":null,"decisionKind":null,"requestId":null,"errors":[{"code":"`,
		code, `","message":"`, message, `"}]}}}`}, context.temp_allocator)
}

@(test)
answer_task_parse_accepts_only_the_ordered_grant :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	good := []string {
		"--profile", "answer", "--task", "t-a", "--generation", "1", "--principal", "operator-1", "--run-id", "7",
		"--question-id", ANSWER_Q, "--if-revision", "12", "--allow", "answer", "--once",
		"--authorize-launch", "--claude", "/opt/claude", "--workdir", "/tmp/work", "--home", "/tmp/home",
	}
	options, ok := answer_task_parse(ANSWER_ROOT, "topic:demo", good)
	testing.expect(t, ok)
	testing.expect_value(t, options.actor, "operator-1")
	testing.expect_value(t, options.revision, ANSWER_PARK)
	testing.expect_value(t, options.req.op, runhost.Operation.Continue)
	// The packet profiles keep their own grammar.
	_, other := task_serve_parse(good)
	testing.expect(t, !other)

	_, without := answer_task_parse(ANSWER_ROOT, "topic:demo", good[:ANSWER_GRANT_AT])
	testing.expect(t, !without, "a launch grant is required")
	Change :: struct { at: int, value: string }
	for change in ([]Change{
		{1, "packet"}, {2, "--generation"}, {3, "T-A"}, {5, "0"}, {5, "01"}, {7, ""}, {7, "two words"}, {9, "0"},
		{11, "abc"}, {13, "0"}, {13, "4097"}, {15, "handover"}, {16, "--twice"}, {17, "--once"}, {17, "--run-id"},
	}) {
		tail := make([]string, len(good), context.temp_allocator)
		copy(tail, good)
		tail[change.at] = change.value
		_, accepted := answer_task_parse(ANSWER_ROOT, "topic:demo", tail)
		testing.expectf(t, !accepted, "operand %d = %q", change.at, change.value)
	}
}

@(test)
answer_task_refusals_perform_no_store_call :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	unauthorized := answer_refusal("unauthorized", "handover request is unauthorized")
	invalid := answer_refusal("invalid_input", "invalid handover input")
	other_q := strings.concatenate({"f", ANSWER_Q[1:]}, context.temp_allocator)
	Case :: struct { body, want: string }
	cases := []Case {
		// The historical spoof query of handover_boundary.rs, verbatim.
		{`{"query":"mutation { answerTask(input: { taskId: \"t\", questionId: \"q\", answer: {}, principal: \"other\" }) { errors { code } } }"}`,
			`{"data":{"answerTask":{"errors":[{"code":"unauthorized"}]}}}`},
		{answer_document("t-a", ANSWER_Q, `{answer: true}`, `, principal: \"Operator-1\"`), unauthorized},
		{answer_document("t-b", ANSWER_Q, `{answer: true}`), unauthorized},
		{answer_document("t-a", other_q, `{answer: true}`), unauthorized},
		{answer_document("T", ANSWER_Q, `{answer: true}`), invalid},
		{answer_document("t-a", "q", `{answer: true}`), invalid},
		{answer_document("t-a", ANSWER_Q, `{}`), invalid},
		{answer_document("t-a", ANSWER_Q, `{answer: \"true\"}`), invalid},
		{answer_document("t-a", ANSWER_Q, `{answer: 1}`), invalid},
		{answer_document("t-a", ANSWER_Q, `{answer: null}`), invalid},
		{answer_document("t-a", ANSWER_Q, `{answer: true, extra: false}`), invalid},
		{answer_document("t-a", ANSWER_Q, `{Answer: true}`), invalid},
	}
	for c in cases {
		fake := answer_fake()
		text, server := answer_once(t, &fake, c.body)
		testing.expectf(t, text == c.want, "%s: %s", c.body, text)
		testing.expect_value(t, fake.lookups + fake.delivers + fake.pages, 0)
		testing.expect_value(t, server.calls, 0)
	}
	// Engine refusals publish no data.
	VALID :: `answerTask(input: {taskId: \"t-a\", questionId: \"` + ANSWER_Q + `\", answer: {answer: true}}) { errors { code } }`
	for document in ([]string {
		`mutation { x: ` + VALID + ` }`,
		`mutation { ` + VALID + ` ` + VALID + ` }`,
		`mutation { ` + VALID + ` requestTaskHandover { errors { code } } }`,
		`query { ` + VALID + ` }`,
		`query { answerUnavailable }`,
		`mutation { answerTask(input: {taskId: \"t-a\", questionId: \"q\", answer: \"{}\"}) { errors { code } } }`,
		`mutation { answerTask(input: {taskId: \"t-a\", questionId: \"q\", answer: {}, revision: 1}) { errors { code } } }`,
		`mutation { answerTask(input: {taskId: \"t-a\", answer: {}}) { errors { code } } }`,
		`mutation { answerTask(input: {taskId: \"t-a\", questionId: \"q\", answer: {answer: true, answer: false}}) { errors { code } } }`,
	}) {
		fake := answer_fake()
		text, _ := answer_once(t, &fake, strings.concatenate({`{"query":"`, document, `"}`}, context.temp_allocator))
		testing.expectf(t, !strings.contains(text, `"data":{`), "%s: %s", document, text)
		testing.expect_value(t, fake.lookups + fake.delivers, 0)
	}
	// Duplicate decoded keys in variables are refused by the engine.
	fake := answer_fake()
	duplicate := `{"query":"mutation($a: JSONObject!) { answerTask(input: {taskId: \"t-a\", questionId: \"` + ANSWER_Q +
		`\", answer: $a}) { errors { code } } }","variables":{"a":{"answer":true,"answer":false}}}`
	text, _ := answer_once(t, &fake, duplicate)
	testing.expect(t, !strings.contains(text, `"data":{`), text)
	testing.expect_value(t, fake.lookups + fake.delivers, 0)
	// A foreign principal and a transport that never identified the caller.
	for identified in ([]bool{true, false}) {
		unused := answer_fake()
		host := new(Answer_Server)
		defer free(host)
		answer_host(t, host, &unused, identified)
		other_identity: u8
		who := rawptr(&other_identity) if identified else nil
		refused := answer_send(t, host, answer_document("t-a", ANSWER_Q, `{answer: true}`), who)
		testing.expect(t, !strings.contains(refused, `"data":{`), refused)
		testing.expect_value(t, unused.lookups + unused.delivers, 0)
	}
}

@(test)
answer_task_delivers_each_boolean_once :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for value in ([]bool{true, false}) {
		for paged in ([]bool{false, true}) {
			fake := answer_fake()
			fake.paged = paged
			literal := `{answer: true}` if value else `{answer: false}`
			extra := `, principal: null` if paged else `, principal: \"operator-1\"`
			text, server := answer_once(t, &fake, answer_document("t-a", ANSWER_Q, literal, extra))
			testing.expect_value(t, text, ANSWER_SUCCESS)
			testing.expect_value(t, fake.value, value)
			testing.expect_value(t, fake.delivers, 1)
			testing.expect_value(t, server.calls, 1)
			testing.expect_value(t, server.continuations, 1)
			testing.expect_value(t, server.rechecks, 1)
			testing.expect_value(t, server.admissions, 1)
			testing.expect_value(t, fake.pages, 2 if paged else 1)
		}
	}
	// Variables: a whole input and individual scalars.
	whole := `{"query":"mutation($i: AnswerTaskInput!) { answerTask(input: $i)` + ANSWER_SELECTION + `","variables":{"i":{"taskId":"t-a","questionId":"` +
		ANSWER_Q + `","answer":{"answer":false}}}}`
	each := `{"query":"mutation($t: String!, $q: String!, $a: JSONObject!) { answerTask(input: {taskId: $t, questionId: $q, answer: $a})` +
		ANSWER_SELECTION + `","variables":{"t":"t-a","q":"` + ANSWER_Q + `","a":{"answer":false}}}`
	for body in ([]string{whole, each}) {
		fake := answer_fake()
		text, _ := answer_once(t, &fake, body)
		testing.expect_value(t, text, ANSWER_SUCCESS)
		testing.expect_value(t, fake.value, false)
	}
}

@(test)
answer_task_stale_state_and_uncertain_effects_never_report_success :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	conflict := answer_refusal("conflict", "handover state conflicts with the request")
	internal := answer_refusal("internal", "handover provider failed")
	missing := answer_refusal("not_found", "handover was not found")
	body := answer_document("t-a", ANSWER_Q, `{answer: true}`)
	Case :: struct { name: string, change: proc(f: ^Answer_Fake), want: string, delivers: int }
	cases := []Case {
		{"consumed", proc(f: ^Answer_Fake) { f.sealed.needs_answer = false }, conflict, 0},
		{"terminal", proc(f: ^Answer_Fake) { f.sealed.terminal = true }, conflict, 0},
		{"successor", proc(f: ^Answer_Fake) { f.sealed.current = false }, conflict, 0},
		{"presence", proc(f: ^Answer_Fake) { f.sealed.presence = true }, conflict, 0},
		{"generation", proc(f: ^Answer_Fake) { f.sealed.generation = 2 }, conflict, 0},
		{"run", proc(f: ^Answer_Fake) { f.sealed.run_id = 8 }, conflict, 0},
		{"question", proc(f: ^Answer_Fake) { f.sealed.question_id.b[0] = 'f' }, conflict, 0},
		{"no packet", proc(f: ^Answer_Fake) { f.found = false }, missing, 0},
		{"corrupt", proc(f: ^Answer_Fake) { f.lookup_code = .Internal }, internal, 0},
		{"drift", proc(f: ^Answer_Fake) { f.drift = true }, conflict, 1},
		{"recheck corrupt", proc(f: ^Answer_Fake) { f.recheck_code = .Internal }, internal, 1},
		{"refused", proc(f: ^Answer_Fake) { f.outcome = .Refused }, conflict, 1},
		{"busy", proc(f: ^Answer_Fake) { f.outcome = .Unavailable }, conflict, 1},
		{"failed", proc(f: ^Answer_Fake) { f.outcome = .Failed }, internal, 1},
		{"unrecorded", proc(f: ^Answer_Fake) { f.drop_record = true }, internal, 1},
	}
	for c in cases {
		fake := answer_fake()
		c.change(&fake)
		text, server := answer_once(t, &fake, body)
		testing.expectf(t, text == c.want, "%s: %s", c.name, text)
		testing.expectf(t, fake.delivers == c.delivers, "%s: %d deliveries", c.name, fake.delivers)
		testing.expect_value(t, server.calls, 1)
	}
	// An expired attempt reads once and never continues.
	fake := answer_fake()
	host := new(Answer_Server)
	defer free(host)
	answer_host(t, host, &fake)
	host.start = {}
	testing.expect_value(t, answer_send(t, host, body), conflict)
	testing.expect_value(t, fake.delivers, 0)
	testing.expect(t, !answer_admit_proc(rawptr(host)))
	// The same host never dispatches a second time.
	again := answer_fake()
	twice := new(Answer_Server)
	defer free(twice)
	answer_host(t, twice, &again)
	testing.expect_value(t, answer_send(t, twice, body), ANSWER_SUCCESS)
	testing.expect_value(t, answer_send(t, twice, body), internal)
	testing.expect_value(t, again.delivers, 1)
}

// Each allocation of one request fails in turn. A failure before the store
// leaves it untouched, and after delivery the reserved success is returned.
@(test)
answer_task_allocation_failure_never_publishes_a_partial_success :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	body := answer_document("t-a", ANSWER_Q, `{answer: true}`)
	for fail_at in 0 ..< 4096 {
		fake := answer_fake()
		host := new(Answer_Server)
		defer free(host)
		answer_host(t, host, &fake)
		fail := Typed_Fail{backing = context.allocator, fail_at = fail_at}
		allocator := mem.Allocator{procedure = typed_fail_proc, data = &fail}
		response, _ := answer_execute_proc(rawptr(host), answer_principal(host), transmute([]byte)body, work_limits(), allocator)
		delivered := fake.delivers == 1
		success := string(response.body) == ANSWER_SUCCESS
		testing.expectf(t, delivered == success, "allocation %d: delivered %v, success %v", fail_at, delivered, success)
		if response.body != nil { gql.destroy_response(&response, allocator) }
		if fail.seen <= fail_at {
			testing.expect(t, success)
			return
		}
	}
	testing.expect(t, false, "the sweep did not reach a clean run")
}
