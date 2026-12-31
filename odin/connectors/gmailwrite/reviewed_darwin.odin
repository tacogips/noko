package connector_gmailwrite

import "core:encoding/json"
import "core:time"
import gmail "../gmail"
import transport "../transport"
import intent "intent"

REVIEWED_TARGET :: intent.TARGET

Reviewed_Send :: struct {
	deadline: time.Tick,
	admission: transport.Live_Admission,
}

Reviewed_Outcome :: enum {Uncertain, Rejected, Created}

Reviewed_Reply :: struct {
	outcome: Reviewed_Outcome,
	id: [128]u8,
	length: int,
}

// The workflow host calls this only after verified durable consumption. It
// owns the credential, cancellation, deadline and synchronous live guard.
// There is no renewal, redirect, upload or send permit on this path.
send_reviewed :: proc(env: ^gmail.Env, body: []u8, guard: Reviewed_Send) -> Reviewed_Reply {
	if env == nil || env.bearer == nil || len(body) < 1 || len(body) > REVIEWED_BODY_LIMIT {return {}}
	review := guard
	headers := [?]Field{{"Content-Type", "application/json; charset=UTF-8"}}
	resp, outcome, _, _ := mutate(env, {}, {verb = .Post, url = REVIEWED_TARGET, body = body,
		headers = headers[:], review = &review})
	defer transport.response_destroy(&resp)
	if outcome == .Refused && env.http >= 300 && env.http < 500 {return {outcome = .Rejected}}
	if outcome != .Accepted || gmail.refuse_echo(env, resp.body) != .Ok {return {}}
	scratch := Scrub{backing = context.allocator}
	defer scrub_destroy(&scratch)
	context.temp_allocator = scrub_allocator(&scratch)
	value, obj, parsed := gmail.parse_object(resp.body, MAX_ANSWER, context.temp_allocator)
	if !parsed {return {}}
	defer json.destroy_value(value, context.temp_allocator)
	id, _, _, valid := draft_fields(obj)
	if !valid || len(id) > len(Reviewed_Reply{}.id) {return {}}
	result := Reviewed_Reply{outcome = .Created, length = len(id)}
	copy(result.id[:], id)
	return result
}
