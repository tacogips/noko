// The lease, one exchange, the second look after a 401 and the meaning of an
// answer. All requests here are reads, so each may be tried three times.
package connector_notion

import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:time"
import "core:unicode/utf8"
import auth "../auth"
import secret "../secret"
import transport "../transport"

@(private)
USER_AGENT :: "noko-notion/1"
@(private)
ATTEMPTS :: 3
@(private)
REQUEST_TIME :: 60 * time.Second

// One command run. token is a copy of the leased secret, kept so that the
// finished output can be searched for it (session_destroy).
@(private)
Session :: struct {
	env:     ^Env, // borrowed
	account: string, // borrowed
	token:   secret.Secret, // owned
}

@(private)
session_destroy :: proc(s: ^Session) {
	secret.destroy(&s.token)
	s^ = {}
}

@(private)
stopped :: proc(env: ^Env) -> bool {
	return env.cancel != nil && sync.atomic_load(&env.cancel.flag) != 0
}

// The limits of one read. Notion may take as long to start an answer as the
// whole request may take, so head and idle are not shorter than total.
@(private)
read_limits :: proc(body: u64) -> transport.Limits {
	limits := transport.default_limits()
	limits.body = body
	limits.error_body = MAX_ERROR_BODY
	limits.head = REQUEST_TIME
	limits.idle = REQUEST_TIME
	limits.total = REQUEST_TIME
	limits.attempts = ATTEMPTS
	return limits
}

// One request to the API with the token. The caller destroys the response.
@(private)
send :: proc(env: ^Env, post: bool, path, body: string, token: secret.Secret) -> (transport.Response, transport.Failure) {
	url, err := strings.concatenate({BASE_URL, path})
	if err != nil {return {}, {code = .Memory}}
	defer delete(url)
	request := transport.Request {
		method = .GET,
		url = url,
		headers = {{"Notion-Version", VERSION}, {"Accept", "application/json"}, {"User-Agent", USER_AGENT}, {"Content-Type", "application/json"}},
		limits = read_limits(MAX_BODY),
		cancel = env.cancel,
		credential = transport.Credential{host = API_HOST, header = "Authorization", prefix = "Bearer ", value = token},
	}
	if post {
		request.method = .POST
		request.body = mem.byte_slice(raw_data(body), len(body))
		when MUTANT != "read_once" {
			request.repeatable = true
		}
	} else {
		request.headers = request.headers[:3] // no Content-Type without a body
	}
	return transport.perform(env.client, request)
}

@(private)
status_of_http :: proc(status: int) -> Status {
	switch {
	case status >= 200 && status < 300: return .Ok
	case status == 401:                 return .Token_Refused
	case status == 403:                 return .Forbidden
	case status == 404:                 return .Not_Found
	case status == 429:                 return .Rate_Limited
	case status >= 500:                 return .Unavailable
	case status >= 400:                 return .Refused
	}
	return .Bad_Response
}

@(private)
retry_wait :: proc(seconds: i64) -> i64 {
	return seconds >= 0 && seconds <= MAX_RETRY_AFTER ? seconds : -1
}

// Notion's code and message from an error answer. The token is replaced before
// the message is cut, so that no part of it can remain.
@(private)
provider_error :: proc(f: ^Fault, body: []u8, token: string) {
	text := string(body)
	if len(body) == 0 || !utf8.valid_string(text) || !json.is_valid(body, .JSON, true) {return}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	value, err := json.parse(body, .JSON, true, mem.dynamic_arena_allocator(&arena))
	object, is_object := value.(json.Object)
	if err != .None || !is_object {return}
	if code, ok := object["code"].(json.String); ok && len(code) <= MAX_PROVIDER_CODE {
		plain := true
		for i in 0 ..< len(code) {
			c := code[i]
			if !((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_') {plain = false}
		}
		if plain {f.code_n = copy(f.code[:], code)}
	}
	message_text, ok := object["message"].(json.String)
	if !ok {return}
	if token != "" && strings.contains(message_text, token) {
		// An empty result means that there was no memory: no message then.
		replaced, _ := strings.replace_all(message_text, token, REDACTED, mem.dynamic_arena_allocator(&arena))
		message_text = replaced
	}
	cut := min(len(message_text), MAX_PROVIDER_MESSAGE)
	for cut > 0 && cut < len(message_text) && !utf8.rune_start(message_text[cut]) {cut -= 1}
	f.message_n = copy(f.message[:], message_text[:cut])
}

// What an exchange means. code and failure_wait come from the transport failure;
// status, retry_header and body from the answer.
@(private)
classify :: proc(code: transport.Code, status: int, failure_wait: i64, retry_header: string, body: []u8, token: string, now: i64) -> Fault {
	f := fault_of(.Ok)
	f.http_status = status
	#partial switch code {
	case .None:
		f.status = status_of_http(status)
		if status == 429 || status == 503 {
			f.retry_after = retry_wait(transport.parse_retry_after(retry_header, now))
		}
		if status >= 400 {provider_error(&f, body, token)}
	case .Rate_Limited:
		f.status = status == 503 ? .Unavailable : .Rate_Limited
		f.retry_after = retry_wait(failure_wait)
	case .Timeout:
		f.status = .Timed_Out
	case .Cancelled:
		f.status = .Cancelled
	case .Memory:
		f.status = .Memory
	case .Unsupported:
		f.status = .Unsupported
	case .Too_Large:
		f.status = status != 0 && (status < 200 || status >= 300) ? status_of_http(status) : .Too_Large
	case .Encoding, .Protocol:
		f.status = .Bad_Response
	case .Invalid_Request:
		f.status = .Invalid_Argument
	case:
		f.status = .Network
	}
	return f
}

@(private)
classify_exchange :: proc(env: ^Env, resp: ^transport.Response, failure: transport.Failure, token: string) -> Fault {
	if failure.code != .None {
		return classify(failure.code, failure.status, failure.retry_after, "", nil, token, 0)
	}
	after, _ := transport.header(resp, "Retry-After")
	return classify(.None, resp.status, -1, after, resp.body, token, env.now(env.ctx))
}

@(private)
lease_status :: proc(st: auth.Status, rejected: u64) -> Fault {
	#partial switch st {
	case .Absent, .Revoked:
		return fault_of(.Not_Signed_In)
	case .Login_Required:
		f := fault_of(.Token_Refused)
		if rejected != 0 {f.http_status = 401}
		return f
	case .Cancelled:
		return fault_of(.Cancelled)
	case .Memory:
		return fault_of(.Memory)
	case .Unsupported:
		return fault_of(.Unsupported)
	}
	return fault_of(.Store_Failed)
}

@(private)
lease_for :: proc(env: ^Env, account: string, rejected: u64) -> (auth.Lease, auth.Status) {
	return auth.acquire(env.store, {
		service = SERVICE,
		account = account,
		now = proc(ctx: rawptr) -> i64 {
			env := (^Env)(ctx)
			return env.now(env.ctx)
		},
		// A stored Notion token has no refresh key, so this is never asked.
		refresh = proc(_: rawptr, _: ^auth.Grant, _: ^auth.Refreshed) -> auth.Refresh_Result {return .Failed},
		cancelled = proc(ctx: rawptr) -> bool {return stopped((^Env)(ctx))},
		ctx = env, // lifetime: the caller's Env; acquire calls back before it returns
		rejected = rejected,
	})
}

// A read with the stored token. After a 401 the store is asked once more with
// the refused generation, and a second request goes out only for a newer token.
// Ok means a 2xx answer. The caller destroys the response in every case.
@(private)
call :: proc(s: ^Session, post: bool, path, body: string) -> (transport.Response, Fault) {
	env := s.env
	if env.store == nil || !env.store.open {return {}, fault_of(.Not_Signed_In)}
	rejected: u64
	for {
		if stopped(env) {return {}, fault_of(.Cancelled)}
		asked := rejected
		when MUTANT == "rejected_forgotten" {
			asked = 0
		}
		lease, st := lease_for(env, s.account, asked)
		if st != .Ok {return {}, lease_status(st, rejected)}
		token, made := secret.make_secret(secret.expose(lease.access))
		if !made {
			auth.lease_destroy(&lease)
			return {}, fault_of(.Memory)
		}
		secret.destroy(&s.token)
		s.token = token
		resp, failure := send(env, post, path, body, lease.access)
		generation := lease.generation
		auth.lease_destroy(&lease)
		if failure.code == .None && resp.status == 401 && rejected == 0 {
			rejected = generation
			transport.response_destroy(&resp)
			continue
		}
		return resp, classify_exchange(env, &resp, failure, secret.expose(s.token))
	}
}

// Parses a 2xx answer for looking at it. Never print from the result.
@(private)
parse_answer :: proc(body: []u8, allocator: mem.Allocator) -> (json.Object, Status) {
	text := string(body)
	if len(body) == 0 || strings.index_byte(text, 0) >= 0 || !utf8.valid_string(text) || !json.is_valid(body, .JSON, true) {
		return nil, .Bad_Response
	}
	value, err := json.parse(body, .JSON, true, allocator)
	if err == .Out_Of_Memory || err == .Invalid_Allocator {return nil, .Memory}
	object, is_object := value.(json.Object)
	if err != .None || !is_object {return nil, .Bad_Response}
	return object, .Ok
}

// Appends the answer object to out with compact's spelling.
@(private)
append_answer :: proc(out: ^Sink, body: []u8) -> Fault {
	text := string(body)
	// An object starts with a brace, after white space only.
	if !strings.has_prefix(strings.trim_left(text, " \t\r\n"), "{") {return fault_of(.Bad_Response)}
	if err := reserve(&out.b.buf, len(out.b.buf) + len(body) + len(body) / 8 + 1024); err != nil {return fault_of(.Memory)}
	if !compact(out, text) {return fault_of(.Bad_Response)}
	return fault_of(out.failed ? .Memory : .Ok)
}

@(private)
run_with :: proc(s: ^Session, p: ^Plan, out: ^Sink) -> Fault {
	switch p.op.kind {
	case .Request:
		resp, f := call(s, p.op.post, p.path, p.body)
		defer transport.response_destroy(&resp)
		if f.status != .Ok {return f}
		return append_answer(out, resp.body)
	case .Find_Child:
		return find_child(s, p, out)
	case .Download_File, .Download_Image:
		return download_block(s, p, out)
	}
	return fault_of(.Usage)
}

// Runs one planned read and appends its value only.
run_operation :: proc(env: ^Env, account: string, p: ^Plan, out: ^Sink) -> Fault {
	s := Session{env = env, account = account}
	defer session_destroy(&s)
	return run_with(&s, p, out)
}
