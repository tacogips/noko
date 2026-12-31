#+build darwin
package connector_gmailwrite

import "core:fmt"
import "core:strings"
import "core:time"
import gmail "../gmail"
import ga "../gmail/spec"
import review "../productivityreview"
import "../secret"
import "../transport"

Saved_Guard :: struct {
	ctx: rawptr,
	claim: proc(ctx: rawptr) -> bool,
	deadline: time.Tick,
	// Mutable only on the synchronous dispatcher and its before-send hook.
	claimed, attempted, renewed: bool,
}

@(private)
Saved_Admission :: struct {
	env: ^gmail.Env,
	guard: ^Saved_Guard,
}

@(private)
saved_guard_live :: proc(env: ^gmail.Env, guard: ^Saved_Guard) -> bool {
	return !is_cancelled(env) && time.tick_diff(time.tick_now(), guard.deadline) > 0 &&
	       env.live != nil && env.live(env)
}

@(private)
saved_admission_live :: proc(ctx: rawptr) -> bool {
	ad := (^Saved_Admission)(ctx)
	return saved_guard_live(ad.env, ad.guard) && ad.env.lease_valid != nil && ad.env.lease_valid(ad.env)
}

@(private)
saved_before_send :: proc(ctx: rawptr) -> bool {
	ad := (^Saved_Admission)(ctx)
	if !saved_admission_live(ctx) {return false}
	if !ad.guard.claimed {
		if ad.guard.claim == nil || !ad.guard.claim(ad.guard.ctx) {return false}
		ad.guard.claimed = true
	}
	if !saved_admission_live(ctx) {return false}
	ad.guard.attempted = true
	return true
}

@(private)
saved_exchange :: proc(env: ^gmail.Env, guard: ^Saved_Guard, permit: Permit, method: type_of(transport.Request{}.method),
                      url: string, headers: []transport.Field, body: []u8, cap: time.Duration,
                      budget: ^Upload_Budget = nil, mime: int = 0, sending := false, can_renew := true) -> (transport.Response, int, transport.Failure) {
	if sending && (!permit.asked || !permit.granted) {
		return {}, 0, {code = .Invalid_Request}
	}
	admission := Saved_Admission{env, guard}
	for attempt in 0..<2 {
		if !saved_guard_live(env, guard) {return {}, 0, {code = .Cancelled}}
		if budget != nil {
			charged, fits := budget_admit(budget^, mime)
			if !fits {return {}, 0, {code = .Too_Large}}
			budget^ = charged
		}
		if env.renew == nil {return {}, 0, {code = .Invalid_Request}}
		if st := env.renew(env, attempt == 1); st != .Ok {
			return {}, 0, {code = .Cancelled if st == .Cancelled else .Invalid_Request}
		}
		left := time.tick_diff(time.tick_now(), guard.deadline)
		if left <= 0 || env.bearer == nil {return {}, 0, {code = .Cancelled}}
		wait := min(left, cap)
		limits := transport.default_limits()
		limits.body, limits.error_body = MAX_ANSWER, gmail.MAX_ERROR_BODY
		limits.connect, limits.idle, limits.head, limits.total = min(wait, 30*time.Second), min(wait, 30*time.Second), wait, wait
		limits.attempts, limits.redirects = 1, 0
		req := transport.Request{
			method = method, url = url, headers = headers, body = body,
			credential = {MAILBOX_HOST, "Authorization", "Bearer ", env.bearer},
			admission = {&admission, saved_admission_live}, foreground_admission = true,
			before_send = {&admission, saved_before_send}, limits = limits, cancel = env.cancel,
		}
		answer, failure := transport.perform(env.client, req)
		status := answer.status if failure.code == .None else failure.status
		if can_renew && status == 401 && attempt == 0 && !guard.renewed && failure.delivery != .Unknown {
			transport.response_destroy(&answer)
			guard.renewed = true
			continue
		}
		env.http = status
		if status >= 400 {env.reason = gmail.reason_of_body(status, answer.body)}
		return answer, status, failure
	}
	return {}, 0, {code = .Invalid_Request}
}

saved_execute :: proc(env: ^gmail.Env, r: Saved_Request, original, expected: review.Digest,
                      frozen: review.Frozen, permit: Permit, guard: ^Saved_Guard, out: ^strings.Builder) -> Result {
	if env == nil || guard == nil || guard.claim == nil || guard.claimed || guard.attempted || guard.renewed ||
	   env.client == nil || !saved_guard_live(env, guard) {return {st = .Denied}}
	row := ga.get(r.operation)
	sending := row.allowance == .Send
	if sending != (permit.asked && permit.granted) || (!sending && permit != {}) {return {st = .Denied}}
	actual, ok := saved_request_digest(r, original, frozen.body, frozen.upload)
	if !ok || actual != expected {return {st = .Denied}}
	if st := saved_original_matches(env, r, original); st != .Ok {return {st = st}}
	wire, built := saved_wire(r, len(frozen.upload) != 0)
	if !built {return {st = .Denied}}
	if len(frozen.upload) != 0 {
		return saved_upload(env, r, wire, frozen, permit, guard, out)
	}
	headers := [1]transport.Field{{"Content-Type", wire.content_type}}
	n := 1 if wire.content_type != "" else 0
	response, status, failure := saved_exchange(env, guard, permit, wire.method, wire.url, headers[:n], frozen.body, 120*time.Second, sending = sending,
		can_renew = row.registry_family != MAILBOX_FAMILY)
	defer transport.response_destroy(&response)
	switch outcome_of(failure.code, status, failure.delivery) {
	case .Accepted: return saved_answer(env, r, &response, failure, out)
	case .Refused: return {st = refusal_status(env, failure.code, status)}
	case .Unknown: return {st = refusal_status(env, failure.code, status), unknown = true}
	}
	return {st = .Transport, unknown = true}
}

@(private)
saved_answer :: proc(env: ^gmail.Env, r: Saved_Request, response: ^transport.Response, failure: transport.Failure,
                     out: ^strings.Builder) -> Result {
	if failure.code != .None {return {st = .Bad_Response, trouble = {.Accepted_Unread, ""}}}
	row := ga.get(r.operation)
	switch row.registry_family {
	case "gmail-ingest":
		return saved_ingest_answer(env, response, failure, out)
	case MAILBOX_FAMILY:
		p: Mailbox_Prepared
		defer mailbox_destroy(&p)
		if saved_mailbox(r, &p) != .Ok {return {st = .Bad_Response, trouble = {.Accepted_Unread, ""}}}
		return mailbox_receipt(&p, env, response.body, out)
	}
	changed := r.selection.values[.Id] if r.operation == .Draft_Update else ""
	return finish_write(env, saved_write_op(r.operation), changed, response, out)
}

@(private)
saved_location :: proc(s: string) -> bool {
	// Require a fixed authority and path. Transport validates the URL again
	// before attaching any bearer and rejects redirects.
	return (valid_location(s) || (strings.has_prefix(s, "https://gmail.googleapis.com:443/") &&
	       valid_location_check(s))) && !strings.contains(s, "\\")
}

@(private)
valid_location_check :: proc(s: string) -> bool {
	if len(s) > MAX_LOCATION {return false}
	for c in transmute([]u8)s {
		if c < 0x21 || c > 0x7e || c == '#' {return false}
	}
	return true
}

@(private)
saved_upload :: proc(env: ^gmail.Env, r: Saved_Request, wire: Saved_Wire, frozen: review.Frozen,
                     permit: Permit, guard: ^Saved_Guard, out: ^strings.Builder) -> Result {
	row := ga.get(r.operation)
	ingest := row.registry_family == "gmail-ingest"
	sending := row.allowance == .Send
	budget := Upload_Budget{total = len(frozen.upload)}
	length: [24]u8
	opening := [3]transport.Field{{"Content-Type", wire.content_type}, {"X-Upload-Content-Type", "message/rfc822"},
		{"X-Upload-Content-Length", fmt.bprintf(length[:], "%d", len(frozen.upload))}}
	answer, status, failure := saved_exchange(env, guard, permit, wire.method, wire.url,
		opening[:], frozen.body, 120*time.Second, nil if ingest else &budget, sending = sending)
	defer transport.response_destroy(&answer)
	// A session creation cannot finish a message by itself.
	if outcome_of(failure.code, status, failure.delivery) != .Accepted || failure.code != .None {
		return {st = refusal_status(env, failure.code, status)}
	}
	location, count := transport.header_counted(&answer, "location")
	if count != 1 || !saved_location(location) {return {st = .Bad_Response}}
	address, copied := secret.make_secret(location)
	if !copied {return {st = .Storage}}
	defer secret.destroy(&address)
	transport.response_destroy(&answer)
	if ingest {return saved_ingest_session(env, guard, address, frozen.upload, out)}
	return saved_mime_session(env, r, guard, permit, address, frozen.upload, &budget, out)
}

@(private)
saved_mime_session :: proc(env: ^gmail.Env, r: Saved_Request, guard: ^Saved_Guard, permit: Permit,
                           address: secret.Secret, upload: []u8, budget: ^Upload_Budget, out: ^strings.Builder) -> Result {
	u := Upload{total = len(upload), requests = 1}
	step := Upload_Step.Send
	last := gmail.Status.Transport
	for {
		if !saved_guard_live(env, guard) {return {st = .Cancelled, unknown = u.unsure}}
		if step == .Refused || step == .Unknown {return {st = last, unknown = step == .Unknown}}
		range_buf: [64]u8
		body: []u8
		range_text: string
		if step == .Ask {
			range_text = fmt.bprintf(range_buf[:], "bytes */%d", u.total)
		} else {
			body = upload[u.offset:]
			range_text = fmt.bprintf(range_buf[:], "bytes %d-%d/%d", u.offset, u.total - 1, u.total)
		}
		if _, fits := budget_admit(budget^, len(body)); !fits {return {st = last, unknown = u.unsure}}
		if step == .Ask {wait_before_ask(env)}
		headers := [2]transport.Field{{"Content-Type", "message/rfc822"}, {"Content-Range", range_text}}
		response, status, failure := saved_exchange(env, guard, permit, .PUT, secret.expose(address),
			headers[:], body, 120*time.Second, budget, len(body), ga.get(r.operation).allowance == .Send)
		defer transport.response_destroy(&response)
		outcome := outcome_of(failure.code, status, failure.delivery)
		if outcome == .Accepted {return saved_answer(env, r, &response, failure, out)}
		event := Upload_Event{kind = .Refused}
		if status == 308 {
			event.kind = .Lost
			if response.status == 308 && failure.code == .None {
				value, count := transport.header_counted(&response, "range")
				if count == 0 {event = {kind = .Incomplete}}
				if have, valid := range_held(value); valid && count == 1 {event = {kind = .Incomplete, have = have}}
			}
		} else if outcome == .Unknown {
			event.kind = .Lost
		} else if failure.delivery == .Not_Sent && (failure.code == .Timeout || failure.code == .Io || failure.code == .Connect) {
			event.kind = .Unsent
		}
		last = refusal_status(env, failure.code, status)
		u, step = upload_next(u, event)
	}
}
