// An external host that composes answergraphql beside another mutation root. The
// shared payload types are registered once and both roots answer through them.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import ag "../../../odin/answergraphql"
import gql "../../../vendor/odin-graphql/graphql"

OTHER_FIELD :: "requestTaskHandover"

Host :: struct {
	calls:  int,
	answer: bool,
}

expect :: proc(ok: bool, what: string) {
	if !ok {
		fmt.eprintln("consumer:", what)
		os.exit(1)
	}
}

authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	return .Allow
}

answered :: proc(ctx: rawptr, input: ag.Input) -> ag.Payload {
	h := cast(^Host)ctx
	h.calls += 1
	answer, shaped := ag.publish_answer(input.answer)
	if !shaped {return {code = "invalid_input", message = "invalid handover input"}}
	h.answer = answer
	return {task_id = input.task_id}
}

resolve_answer :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	return ag.resolve(host, answered, args, arena)
}

resolve_other :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	value, built := ag.payload_value({task_id = "t-other"}, arena)
	return value, .None if built else .Failed
}

resolve_ping :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	return gql.v_str("pong"), .None
}

send :: proc(server: ^gql.Server, host: ^Host, body, want: string) {
	response, err := gql.execute_single_json(server, rawptr(host), transmute([]byte)body, gql.default_limits(), context.allocator)
	defer gql.destroy_response(&response, context.allocator)
	expect(err == .None, "execution failed")
	if string(response.body) != want {
		fmt.eprintln(string(response.body))
		expect(false, body)
	}
}

run :: proc() {
	storage: ag.Storage
	shared := ag.shared_types(&storage)
	inputs := ag.input_types(&storage)
	types := [?]gql.Type_Def{shared[0], shared[1], inputs[0], inputs[1]}
	queries := [?]gql.Root{{name = "ping", result = gql.ty("String"), resolve = resolve_ping}}
	mutations := [?]gql.Root{
		ag.root(&storage, resolve_answer),
		{name = OTHER_FIELD, result = gql.ty_nn(ag.PAYLOAD_TYPE), resolve = resolve_other},
	}
	host: Host
	server, config := gql.mount({types = types[:], queries = queries[:], mutations = mutations[:]}, authorize, rawptr(&host), gql.default_limits())
	expect(config == .None, "mount failed")

	send(&server, &host,
		`{"query":"mutation { answerTask(input: {taskId: \"t-a\", questionId: \"q\", answer: {answer: false}}) { taskId taskState decisionKind requestId errors { code } } }"}`,
		`{"data":{"answerTask":{"taskId":"t-a","taskState":"scheduled","decisionKind":"answer","requestId":null,"errors":[]}}}`)
	expect(host.calls == 1 && !host.answer, "false was not preserved")
	// The empty object passes the scalar. The question schema refuses it.
	send(&server, &host,
		`{"query":"mutation { answerTask(input: {taskId: \"t-a\", questionId: \"q\", answer: {}}) { errors { code message } } }"}`,
		`{"data":{"answerTask":{"errors":[{"code":"invalid_input","message":"invalid handover input"}]}}}`)
	send(&server, &host,
		`{"query":"mutation { requestTaskHandover { taskId } }"}`,
		`{"data":{"requestTaskHandover":{"taskId":"t-other"}}}`)
	expect(host.calls == 2, "another root reached the answer callback")
}

main :: proc() {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)
	run()
	expect(len(track.allocation_map) == 0 && len(track.bad_free_array) == 0, "bad memory")
	mem.tracking_allocator_destroy(&track)
}
