#+build darwin
package connector_gmailwrite

import "core:mem"
import "core:strings"
import "core:time"
import gmail "../gmail"
import secret "../secret"
import transport "../transport"

Mailbox_Exchange :: proc(client: ^transport.Client, request: transport.Request) -> (transport.Response, transport.Failure)

// One synchronous dispatch. The caller supplies the checked lease immediately
// after re-inspection. The exchange borrows the request only until it returns.
mailbox_execute :: proc(p: ^Mailbox_Prepared, env: ^gmail.Env, out: ^strings.Builder, exchange: Mailbox_Exchange = transport.perform) -> Result {
	if !mailbox_registry_ok(p) {return {st = .Storage}}
	if env.bearer == nil {return {st = .Denied}}
	if env.client == nil {return {st = .Unimplemented}}
	if is_cancelled(env) {return {st = .Cancelled}}

	row := MAILBOX_ROWS[p.plan.op]
	limit := 60 * time.Second + time.Duration((len(p.plan.body) + 65535) / 65536) * time.Second
	limits := transport.default_limits()
	limits.body, limits.error_body = MAX_ANSWER, gmail.MAX_ERROR_BODY
	limits.connect, limits.idle = 30 * time.Second, 30 * time.Second
	limits.head, limits.total = limit, limit
	limits.attempts, limits.redirects = 1, 0
	request := transport.Request{
		url = p.plan.url,
		credential = transport.Credential{MAILBOX_HOST, "Authorization", "Bearer ", env.bearer},
		cancel = env.cancel,
		limits = limits,
	}
	switch row.verb {
	case .Post: request.method = .POST
	case .Patch: request.method = .PATCH
	case .Delete: request.method = .DELETE
	}
	headers := [1]transport.Field{{"Content-Type", "application/json"}}
	if p.plan.body != "" {
		request.headers = headers[:]
		request.body = transmute([]u8)p.plan.body
	}
	response, failure := exchange(env.client, request)
	defer transport.response_destroy(&response)
	status := response.status if failure.code == .None else failure.status
	env.http = status
	if status >= 400 {env.reason = gmail.reason_of_body(status, response.body)}
	if failure.code == .Rate_Limited {env.reason = .Rate}
	if failure.code == .Cancelled && failure.delivery == .Not_Sent {return {st = .Cancelled}}
	switch outcome_of(failure.code, status, failure.delivery) {
	case .Unknown: return {st = .Transport, unknown = true}
	case .Refused: return {st = refusal_status(env, failure.code, status)}
	case .Accepted:
		if failure.code != .None {return {st = .Bad_Response, trouble = {.Accepted_Unread, ""}}}
		return mailbox_receipt(p, env, response.body, out)
	}
	return {st = .Transport, unknown = true}
}

@(private)
mailbox_receipt :: proc(p: ^Mailbox_Prepared, env: ^gmail.Env, body: []u8, out: ^strings.Builder) -> Result {
	unread := Result{st = .Bad_Response, trouble = {.Accepted_Unread, ""}}
	if len(body) > MAX_ANSWER {return unread}
	// Use the same echo check for real and injected exchanges. The token is
	// borrowed from the lease that is still held by the caller.
	echo := gmail.Env{token = secret.expose(env.bearer)}
	if gmail.refuse_echo(&echo, body) != .Ok {return unread}
	if MAILBOX_ROWS[p.plan.op].null_reply {
		if len(body) != 0 || !gmail.write_whole(out, "{\"ok\":true,\"data\":null}") {return unread}
		return {st = .Ok}
	}
	scratch: mem.Dynamic_Arena
	memory := Mailbox_JSON_Memory{backing = gmail.answer_allocator(env)}
	checked := mem.Allocator{mailbox_json_allocate, &memory}
	mem.dynamic_arena_init(&scratch, checked, checked)
	defer mem.dynamic_arena_destroy(&scratch)
	object, st := mailbox_object(transmute(string)body, mem.dynamic_arena_allocator(&scratch))
	if st != .Ok || memory.failed {return unread}
	id := object.id
	if !object.id_is_string || !gmail.valid_id(id) || (p.plan.op != .Create_Label && id != p.plan.id) {return unread}
	if gmail.refuse_echo(&echo, transmute([]u8)id) != .Ok {return unread}
	// A valid id is ASCII and cannot contain a JSON escape.
	if !gmail.write_whole(out, "{\"ok\":true,\"data\":{\"id\":\"", id, "\"}}") {return unread}
	return {st = .Ok}
}
