package main

// A general schema owner: an unrelated query root composed with all four manager
// roots. The owner is synthetic and opens nothing. Exit 1 on any difference.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import mg "../../../odin/managergraphql"
import mp "../../../odin/managerpolicy"
import gql "../../../vendor/odin-graphql/graphql"

DIGEST :: "0000000000000000000000000000000000000000000000000000000000000000"

Host :: struct {
	registry:  mg.Registry,
	principal: u8,
	rows:      [1]mg.Row,
}

owner :: proc(ctx: rawptr, request: ^mg.Request, reply: ^mg.Reply, arena: mem.Allocator) {
	host := cast(^Host)ctx
	if request.action == .Read {
		host.rows[0] = {id = "comm-7-1", order = 1, status = .Delivered, manager = "m", actions = true}
		reply.session = {found = true, execution = 7, workflow = DIGEST, revision = 3, rows = host.rows[:]}
		return
	}
	reply.id = "comm-7-1"
}

fence :: proc(ctx: rawptr, execution: string) -> (run_id, revision: u64, code: mp.Code) {
	if execution != "7" { return 0, 0, .Session_Not_Found }
	return 7, 3, .None
}

resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	if field == "health" { return gql.v_str("ok"), .None }
	return mg.resolve_root(&(cast(^Host)host).registry, principal, kind, field, args, arena)
}

authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	if field == "health" { return .Allow }
	return mg.authorize(&(cast(^Host)host).registry, principal, kind, field)
}

// Run one body against the composed schema for one grant.
post :: proc(grant: mg.Grant, body: string) -> (string, int) {
	host := new(Host, context.temp_allocator)
	principal := rawptr(&host.principal)
	if !mg.register(&host.registry, grant, principal, owner, fence, rawptr(host), resolve) { os.exit(1) }
	types, queries, mutations := mg.definitions(&host.registry)
	roots := make([]gql.Root, len(queries) + 1, context.temp_allocator)
	roots[0] = {name = "health", result = gql.ty_nn("String"), resolve = resolve}
	copy(roots[1:], queries)
	schema := gql.Schema{types = types, queries = roots, mutations = mutations}
	limits := gql.default_limits()
	server, config := gql.mount(schema, authorize, rawptr(host), limits)
	if config != .None { os.exit(1) }
	response, err := mg.execute(&server, &host.registry, principal, transmute([]byte)body, limits, context.allocator, context.allocator)
	if err != .None { os.exit(1) }
	defer gql.destroy_response(&response, context.allocator)
	text, _ := strings.clone(string(response.body), context.temp_allocator)
	return text, host.registry.owner_calls
}

expect :: proc(grant: mg.Grant, body, contains: string, calls: int) {
	text, owned := post(grant, body)
	if !strings.contains(text, contains) || owned != calls {
		fmt.eprintfln("consumer mismatch: want %s with %d calls, got %d calls %s", contains, calls, owned, text)
		os.exit(1)
	}
}

main :: proc() {
	all := mg.Grant{.Read, .Send, .Replay, .Retry}
	send := `{"query":"mutation { sendManagerMessage(input: {workflowId: \"` + DIGEST + `\", workflowExecutionId: \"7\", message: \"hi\", actions: []}) { managerMessageId } }"}`
	expect(all, `{"query":"{ health }"}`, `{"data":{"health":"ok"}}`, 0)
	expect(all, `{"query":"{ managerSession(managerSessionId: \"m\") { session messages } }"}`, `"communicationId":"comm-7-1","createdOrder":1`, 1)
	expect(all, `{"query":"{ managerSession { session messages } }"}`, `{"data":{"managerSession":null}}`, 0)
	expect(all, send, `{"data":{"sendManagerMessage":{"managerMessageId":"comm-7-1"}}}`, 1)
	expect(all, `{"query":"mutation { replayCommunication(input: {workflowId: \"` + DIGEST + `\", workflowExecutionId: \"7\", communicationId: \"comm-7-1\"}) { status } }"}`, `"status":"queued"`, 1)
	expect(all, `{"query":"mutation { retryCommunicationDelivery(input: {workflowId: \"` + DIGEST + `\", workflowExecutionId: \"7\", communicationId: \"comm-7-1\"}) { status } }"}`, `"status":"queued"`, 1)
	// A read grant mounts no mutation.
	expect({.Read}, send, `"errors"`, 0)
	fmt.println("managergraphql consumer ok")
}
