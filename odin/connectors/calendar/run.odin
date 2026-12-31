// Sends one Plan with the Google account of the user. A read is sent at most
// twice, the second time only after a 401. A change follows change_next, so it
// is never sent again once Google may have carried it out.
package connector_calendar

import "core:mem"
import "core:strings"
import "core:sync"
import "core:time"
import auth "../auth"
import google "../google"
import registry "../registry"
import secret "../secret"
import transport "../transport"

@(private)
READ_LIMIT :: 4 * 1024 * 1024
@(private)
CHANGE_LIMIT :: 64 * 1024
@(private)
ERROR_LIMIT :: 64 * 1024
@(private)
MAX_REASONS :: 16
@(private)
WAIT_SLICE_MS :: 50

// The text of Applied_Unread. The host uses it too, when a change was accepted
// but its answer could not be written.
UNREAD_TEXT :: "Google accepted the change, but its answer could not be shown. Do not repeat it."

// Borrowed pointers only; one thread. lifetime: the owner of google_env, client and
// ctx keeps them until run has returned.
Env :: struct {
	google_env: ^google.Env,
	client:     ^transport.Client, // opened with the hosts of family "calendar"
	pause:      proc(ctx: rawptr, ms: i64) -> bool, // nil waits in steps; false: cancelled
	ctx:        rawptr,
	sign_in:    google.Status, // why the last lease failed
	http:       int, // last HTTP status
	reason:     [64]u8, // Google's reason word for the last refusal
	reason_n:   int,
	code:       transport.Code,
	saved:      ^Saved_Guard, // set only within execute_saved
}

// The exit code and the error code of a status. A refused 401 and a failed
// sign-in are reported with their own codes by run.
exit_of :: proc(st: Status) -> (int, string) {
	switch st {
	case .Ok:                                     return 0, ""
	case .Usage, .Invalid_Request:                return 2, "USAGE"
	case .Write_Disabled:                         return 2, "WRITE_DISABLED"
	case .Unsupported, .Memory:                   return 1, "STORE"
	case .Sign_In:                                return 4, "AUTH_REQUIRED"
	case .Refused:                                return 1, "SERVICE"
	case .Rate_Limited, .Network:                 return 5, "TEMPORARY"
	case .Cancelled:                              return 130, "CANCELLED"
	case .Too_Large, .Bad_Response, .Unsafe_Response: return 1, "RESPONSE"
	case .Applied_Unread:                         return 7, "CHANGED"
	case .Outcome_Unknown:                        return 7, "OUTCOME_UNKNOWN"
	}
	return 1, "STORE"
}

@(private)
usage_text :: proc(st: Status) -> string {
	#partial switch st {
	case .Usage:           return "Bad arguments. Run: noko calendar --help"
	case .Invalid_Request: return "The request is not valid. Nothing was sent."
	case .Write_Disabled:  return "raw-api changes a calendar only with ACCESS write. Nothing was sent."
	case .Unsupported:     return "noko calendar is not supported on this system."
	}
	return "Out of memory."
}

// The error line for a status that prepare returns.
write_usage_error :: proc(err: ^strings.Builder, st: Status) {
	_, name := exit_of(st)
	google.write_error(err, name, usage_text(st))
}

// Writes the line for a failure after prepare and returns the exit code.
@(private)
report :: proc(env: ^Env, p: ^Plan, st: Status, err: ^strings.Builder) -> int {
	change := is_change(p)
	code, name := exit_of(st)
	text := strings.builder_make(context.temp_allocator)
	w :: strings.write_string
	unchanged := change ? " Nothing was changed." : ""
	switch st {
	case .Ok:
		return 0
	case .Usage, .Invalid_Request, .Write_Disabled, .Unsupported, .Memory:
		w(&text, usage_text(st))
		if st == .Memory {w(&text, unchanged)}
	case .Sign_In:
		code, name = google.exit_of(env.sign_in)
		needs := [1]google.Need{{.Calendar, needed_access(p)}}
		google.message(&text, env.sign_in, p.account, needs[:])
	case .Refused:
		if env.http == 401 {
			code, name = google.exit_of(.Sign_In_Again)
			google.message(&text, .Sign_In_Again, p.account, nil)
			break
		}
		w(&text, "Google answered HTTP ")
		strings.write_int(&text, env.http)
		reason := string(env.reason[:env.reason_n])
		if reason != "" {
			w(&text, " (")
			w(&text, reason)
			w(&text, ")")
		}
		w(&text, ".")
		w(&text, unchanged)
		if reason == "accessNotConfigured" {w(&text, " Enable the Google Calendar API in your Google Cloud project.")}
	case .Rate_Limited:
		w(&text, "Google limits the number of requests. Try again later.")
		w(&text, unchanged)
	case .Network:
		if env.code == .None && env.http >= 500 {
			w(&text, "Google answered HTTP ")
			strings.write_int(&text, env.http)
			w(&text, ".")
		} else {
			w(&text, "Google was not reached (")
			w(&text, transport.code_text(env.code))
			w(&text, ").")
		}
		w(&text, unchanged)
	case .Cancelled:
		w(&text, "Cancelled.")
		w(&text, unchanged)
	case .Too_Large:
		w(&text, "The answer is larger than noko accepts.")
	case .Bad_Response:
		w(&text, "Google sent an answer that noko does not understand.")
	case .Unsafe_Response:
		w(&text, "The answer could not be shown safely.")
	case .Applied_Unread:
		w(&text, UNREAD_TEXT)
	case .Outcome_Unknown:
		w(&text, "The change may or may not have happened. Look at the calendar before you try again.")
	}
	google.write_error(err, name, strings.to_string(text))
	return code
}

@(private)
operation_id :: proc(op: Op) -> string {
	switch op {
	case .Calendars:  return "calendars"
	case .Events:     return "events"
	case .Event:      return "event"
	case .Free_Busy:  return "free_busy"
	case .Raw_Read:   return "raw_read"
	case .Create:     return "create"
	case .Update:     return "update"
	case .Delete:     return "delete"
	case .Raw_Write:  return "raw_write"
	case .Raw_Delete: return "raw_delete"
	}
	return ""
}

// Reader only for a row of the registry that reads.
@(private)
needed_access :: proc(p: ^Plan) -> google.Access {
	when MUTANT == "reader_writes" {
		return .Reader
	} else {
		if p.writer {return .Writer}
		family, found := registry.find(SERVICE)
		if !found {return .Writer}
		id := operation_id(p.op)
		for row in family.operations {
			if row.id == id {return row.effect == .Read ? .Reader : .Writer}
		}
		return .Writer
	}
}

// The family of the registry when it has a row for this operation.
@(private)
family_for :: proc(p: ^Plan) -> (^registry.Family, bool) {
	family, found := registry.find(SERVICE)
	if !found || len(family.credential_hosts) == 0 {return nil, false}
	id := operation_id(p.op)
	for row in family.operations {
		if row.id == id {return family, true}
	}
	return nil, false
}

@(private)
Saved_Send :: struct {
	guard: ^Saved_Guard,
	lease: ^auth.Lease,
}

@(private)
saved_send_live :: proc(ctx: rawptr) -> bool {
	gate := (^Saved_Send)(ctx)
	return gate.guard.active(gate.guard.ctx) && gate.guard.live(gate.guard.ctx, gate.lease)
}

@(private)
saved_first_write :: proc(ctx: rawptr) -> bool {
	gate := (^Saved_Send)(ctx)
	g := gate.guard
	if !saved_send_live(ctx) || g.may_send.allowed != nil && !g.may_send.allowed(g.may_send.ctx) {return false}
	if g.claim.allowed == nil {return true}
	if !g.claimed {g.claimed = g.claim.allowed(g.claim.ctx)}
	return g.claimed && saved_send_live(ctx) && (g.may_send.allowed == nil || g.may_send.allowed(g.may_send.ctx))
}

@(private)
send :: proc(env: ^Env, p: ^Plan, family: ^registry.Family, lease: ^auth.Lease) -> (transport.Response, transport.Failure) {
	limits := transport.default_limits()
	limits.body = is_change(p) ? CHANGE_LIMIT : READ_LIMIT
	limits.error_body = ERROR_LIMIT
	limits.attempts = 1
	limits.redirects = 0
	r := transport.Request {
		url    = p.url,
		limits = limits,
		cancel = env.google_env.cancel,
		// lifetime: the secret is the lease's, which the caller holds until the
		// call has returned.
		credential = transport.Credential {
			host = family.credential_hosts[0],
			header = family.credential_header,
			prefix = family.credential_prefix,
			value = lease.access,
		},
	}
	switch p.method {
	case .Get:    r.method = .GET
	case .Post:   r.method = .POST
	case .Put:    r.method = .PUT
	case .Patch:  r.method = .PATCH
	case .Delete: r.method = .DELETE
	}
	r.headers = {{"Accept", "application/json"}, {"Content-Type", "application/json"}}
	if p.body == nil {r.headers = r.headers[:1]}
	if p.body != nil {r.body = p.body}
	if env.saved == nil {return transport.perform(env.client, r)}
	// lifetime: the guarded transport uses this context on the calling thread.
	gate := Saved_Send{env.saved, lease}
	left := time.tick_diff(time.tick_now(), env.saved.deadline)
	if left <= 0 || !saved_send_live(&gate) {return {}, {code = .Cancelled, delivery = .Not_Sent}}
	r.limits.total = left
	r.foreground_admission = true
	r.admission = {&gate, saved_send_live}
	r.before_send = {&gate, saved_first_write}
	return transport.perform(env.client, r)
}

// The reasons of Google's error body. The first plain word is kept for the
// message; the answer is a rate limit only when every reason says so.
@(private)
read_reasons :: proc(env: ^Env, body: []u8, token: string, allocator: mem.Allocator) -> (rate_limited: bool) {
	env.reason_n = 0
	if len(body) == 0 || len(body) > ERROR_LIMIT {return false}
	root, e := json_parse(body, allocator, MAX_RESPONSE_MEMBERS)
	if e != .None {return false}
	error_value, _ := json_get(&root, "error")
	errors, found := json_get(error_value, "errors")
	if !found || errors.kind != .Array {return false}
	rate_limited = len(errors.members) >= 1 && len(errors.members) <= MAX_REASONS
	for &item in errors.members {
		reason, ok := json_string(&item.value, "reason")
		if !ok || (reason != "rateLimitExceeded" && reason != "userRateLimitExceeded") {rate_limited = false}
		if env.reason_n != 0 || !ok || len(reason) == 0 || len(reason) > len(env.reason) {continue}
		plain := true
		for i in 0 ..< len(reason) {
			c := reason[i]
			if !(c >= 'a' && c <= 'z') && !(c >= 'A' && c <= 'Z') {plain = false}
		}
		// A reason is letters only, so the token can only be in it literally.
		if plain && (token == "" || !strings.contains(reason, token)) {env.reason_n = copy(env.reason[:], reason)}
	}
	return rate_limited
}

// Appends the answer as one line. A change may be answered with nothing.
@(private)
render :: proc(body: []u8, token: string, change: bool, allocator: mem.Allocator, out: ^[dynamic]u8) -> Status {
	v: Value
	if len(body) == 0 && change {
		v = {kind = .Null, text = "null"}
	} else {
		e: Json_Error
		v, e = json_parse(body, allocator, MAX_RESPONSE_MEMBERS)
		switch e {
		case .Limit:  return .Too_Large
		case .Syntax: return .Bad_Response
		case .Memory: return .Memory
		case .None:
		}
	}
	// lifetime: v borrows from body, and is written before the response ends.
	switch json_line(out, v, token, allocator) {
	case .Memory: return .Memory
	case .Unsafe: return .Unsafe_Response
	case .None:
	}
	return .Ok
}

// The status for a request of which no byte left.
@(private)
unsent_status :: proc(code: transport.Code) -> Status {
	#partial switch code {
	case .Cancelled:                        return .Cancelled
	case .Memory:                           return .Memory
	case .Unsupported:                      return .Unsupported
	case .Host_Refused, .Invalid_Request:   return .Invalid_Request
	}
	return .Network
}

// Reacquires a lease bound to the same sign-in. Zero rejected generation
// applies ordinary freshness rules, and a 401 rejects the generation sent.
@(private)
renew :: proc(env: ^Env, p: ^Plan, lease: ^auth.Lease, rejected: u64) -> bool {
	login := lease.login
	auth.lease_destroy(lease)
	fresh: auth.Lease
	st: google.Status
	if env.saved != nil {
		fresh, st = env.saved.acquire(env.saved.ctx, rejected)
	} else {
		fresh, st = google.lease(env.google_env, p.account, {.Calendar, needed_access(p)}, rejected, login)
	}
	if st != .Ok {
		auth.lease_destroy(&fresh)
		env.sign_in = st
		return false
	}
	lease^ = fresh
	fresh = {}
	return true
}

@(private)
is_cancelled :: proc(env: ^Env) -> bool {
	c := env.google_env.cancel
	return c != nil && sync.atomic_load(&c.flag) != 0 ||
	       env.saved != nil && !env.saved.active(env.saved.ctx)
}

@(private)
wait :: proc(env: ^Env, ms: i64) -> bool {
	if env.pause != nil {return env.pause(env.ctx, ms) && !is_cancelled(env)}
	left := ms
	for {
		if is_cancelled(env) {return false}
		if left <= 0 {return true}
		time.sleep(time.Duration(min(left, WAIT_SLICE_MS)) * time.Millisecond)
		left -= WAIT_SLICE_MS
	}
}

@(private)
retry_after :: proc(env: ^Env, resp: ^transport.Response) -> i64 {
	value, found := transport.header(resp, "retry-after")
	if !found {return -1}
	seconds := transport.parse_retry_after(value, env.google_env.now(env.google_env.ctx))
	return seconds < 0 ? max(i64) : seconds
}

@(private)
read_loop :: proc(env: ^Env, p: ^Plan, family: ^registry.Family, lease: ^auth.Lease, allocator: mem.Allocator, out: ^[dynamic]u8) -> Status {
	renewed := false
	for {
		resp, f := send(env, p, family, lease)
		defer transport.response_destroy(&resp)
		env.code = f.code
		env.http = f.code == .None ? resp.status : f.status
		env.reason_n = 0
		status := env.http
		success := status >= 200 && status < 300
		if f.code != .None {
			#partial switch f.code {
			case .Cancelled, .Memory, .Unsupported, .Host_Refused, .Invalid_Request:
				return unsent_status(f.code)
			case .Too_Large:
				if success {return .Too_Large}
				if status == 0 {return .Bad_Response}
			case .Protocol, .Encoding:
				if success || status == 0 {return .Bad_Response}
			}
			if status == 0 || success {return .Network}
		}
		if success {return render(resp.body, secret.expose(lease.access), false, allocator, out)}
		if status == 401 {
			if renewed {return .Refused}
			renewed = true
			if !renew(env, p, lease, lease.generation) {return .Sign_In}
			continue
		}
		limited := read_reasons(env, resp.body, secret.expose(lease.access), allocator)
		if status == 429 || (status == 403 && limited) {return .Rate_Limited}
		if status >= 500 {
			env.code = .None
			return .Network
		}
		return status >= 300 ? .Refused : .Bad_Response
	}
}

@(private)
evidence :: proc(env: ^Env, resp: ^transport.Response, f: transport.Failure, token: string, allocator: mem.Allocator) -> Evidence {
	env.reason_n = 0
	if f.code != .None {
		env.http = f.status
		switch f.delivery {
		case .Not_Sent:
			return {kind = .Not_Sent, transient = f.code == .Resolution || f.code == .Connect}
		case .Unknown:
			return {kind = .Lost}
		case .Answered:
			return {kind = .Answered, status = f.status, retry_after = -1}
		}
		return {kind = .Lost}
	}
	env.http = resp.status
	e := Evidence{kind = .Answered, status = resp.status, readable = true, retry_after = retry_after(env, resp)}
	if resp.status >= 300 {e.rate_limited = read_reasons(env, resp.body, token, allocator)}
	return e
}

// One send of a change and what to do next. finished is false after a wait or
// a renewal that allows one more send.
@(private)
change_once :: proc(env: ^Env, p: ^Plan, family: ^registry.Family, lease: ^auth.Lease, c: ^Change, allocator: mem.Allocator, out: ^[dynamic]u8) -> (result: Status, finished: bool) {
	resp, f := send(env, p, family, lease)
	defer transport.response_destroy(&resp)
	env.code = f.code
	token := secret.expose(lease.access)
	step := change_next(c, evidence(env, &resp, f, token, allocator))
	switch step.kind {
	case .Wait:
		if !wait(env, step.wait_ms) {return .Cancelled, true}
		if !renew(env, p, lease, 0) {return .Sign_In, true}
		return .Ok, false
	case .Renew:
		if !renew(env, p, lease, lease.generation) {return .Sign_In, true}
		return .Ok, false
	case .Done:
	}
	switch step.outcome {
	case .Applied:
		// Google changed the calendar: no failure from here may say otherwise.
		return render(resp.body, token, true, allocator, out) == .Ok ? .Ok : .Applied_Unread, true
	case .Applied_Unread:              return .Applied_Unread, true
	case .Refused, .Unauthorized:      return .Refused, true
	// A cancel that cut the refusal off is still a cancel; nothing was changed.
	case .Rate_Limited:                return f.code == .Cancelled ? .Cancelled : .Rate_Limited, true
	case .Not_Sent:                    return unsent_status(f.code), true
	case .Unknown:                     return .Outcome_Unknown, true
	}
	return .Outcome_Unknown, true
}

@(private)
change_loop :: proc(env: ^Env, p: ^Plan, family: ^registry.Family, lease: ^auth.Lease, allocator: mem.Allocator, out: ^[dynamic]u8) -> Status {
	// Room for the usual answer is made before anything is sent.
	if reserve(out, len(out) + CHANGE_LIMIT) != nil {return .Memory}
	c: Change
	for {
		st, finished := change_once(env, p, family, lease, &c, allocator, out)
		if finished {return st}
	}
}

// Appends one JSON line to out, or one error line to err, and returns the exit
// code. p comes from prepare, and allocator is the arena of p.
run :: proc(env: ^Env, p: ^Plan, allocator: mem.Allocator, out: ^[dynamic]u8, err: ^strings.Builder) -> int {
	env.sign_in, env.http, env.reason_n, env.code = .Ok, 0, 0, .None
	// A missing row refuses before anything is sent.
	family, known := family_for(p)
	if !known {return report(env, p, .Invalid_Request, err)}
	lease, lst := google.lease(env.google_env, p.account, {.Calendar, needed_access(p)})
	defer auth.lease_destroy(&lease)
	if lst != .Ok {
		env.sign_in = lst
		return report(env, p, .Sign_In, err)
	}
	st: Status
	if is_change(p) {
		st = change_loop(env, p, family, &lease, allocator, out)
	} else {
		st = read_loop(env, p, family, &lease, allocator, out)
	}
	if st != .Ok {clear(out)}
	return report(env, p, st, err)
}
