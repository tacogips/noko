// The lease, one exchange, the second look after a 401 and the meaning of an
// answer. A read may be tried three times. A write is sent again only after 429,
// which says that it was not carried out, or once with a newer token after 401.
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

// The most different tokens one command may send. A sign-in between two of its
// requests adds one; no token beyond these is sent.
@(private)
MAX_TOKENS :: 8

// One command run. tokens are copies of every token it sent, kept so that no
// output keeps one of them, and zeroed by session_destroy.
@(private)
Session :: struct {
	env:      ^Env, // borrowed
	account:  string, // borrowed
	tokens:   [MAX_TOKENS]secret.Secret, // owned
	tokens_n: int,
	checkpoint: ^Checkpoint, // borrowed during checkpoint_locked
	partial:  Sink, // owned; what a broken composite write left in Notion
}

@(private)
session_destroy :: proc(s: ^Session) {
	for i in 0 ..< s.tokens_n {secret.destroy(&s.tokens[i])}
	sink_destroy(&s.partial)
	s^ = {}
}

// Keeps a copy of a token that is about to be sent. Anything but Ok means that
// it could not be kept, and then it must not be sent.
@(private)
hold_token :: proc(s: ^Session, text: string) -> Status {
	for i in 0 ..< s.tokens_n {
		if secret.expose(s.tokens[i]) == text {return .Ok}
	}
	if s.tokens_n >= MAX_TOKENS {return .Store_Failed}
	token, made := secret.make_secret(text)
	if !made {return .Memory}
	s.tokens[s.tokens_n] = token
	s.tokens_n += 1
	return .Ok
}

// Views of the held tokens, borrowed from s until session_destroy.
@(private)
held_tokens :: proc(s: ^Session, list: ^[MAX_TOKENS]string) -> []string {
	for i in 0 ..< s.tokens_n {list[i] = secret.expose(s.tokens[i])}
	return list[:s.tokens_n]
}

// Appends text to out with every one of tokens replaced. Occurrences that
// overlap are covered by one mark. At most MAX_TOKENS tokens. False without
// memory. The cost is one search of text per token and per occurrence.
@(private)
redacted :: proc(out: ^Sink, text: string, tokens: []string) -> bool {
	find :: proc(text, token: string, from: int) -> int {
		if token == "" || from >= len(text) {return -1}
		at := strings.index(text[from:], token)
		return at < 0 ? -1 : from + at
	}
	if len(tokens) > MAX_TOKENS {return false}
	next: [MAX_TOKENS]int
	for token, i in tokens {next[i] = find(text, token, 0)}
	done := 0 // text[:done] is written
	for {
		first := -1
		for _, i in tokens {
			if next[i] >= 0 && (first < 0 || next[i] < next[first]) {first = i}
		}
		if first < 0 {break}
		at := next[first]
		end := at + len(tokens[first])
		next[first] = find(text, tokens[first], at + 1)
		for grown := true; grown; {
			grown = false
			for token, i in tokens {
				if next[i] >= 0 && next[i] < end {
					end = max(end, next[i] + len(token))
					next[i] = find(text, token, next[i] + 1)
					grown = true
				}
			}
		}
		put(out, text[done:at], REDACTED)
		done = end
	}
	put(out, text[done:])
	return !out.failed
}

// Query is a POST that only reads.
@(private)
Http :: enum u8 {
	Get,
	Query,
	Post,
	Patch,
	Delete,
}

@(private)
Ask :: struct {
	http:    Http,
	path:    string, // after BASE_URL
	body:    []u8, // borrowed until the call returns
	content: string, // Content-Type; "" is application/json
}

@(private)
changes :: proc "contextless" (h: Http) -> bool {
	return h == .Post || h == .Patch || h == .Delete
}

// Whether the bytes of a failed write can have changed something.
outcome_of :: proc(code: transport.Code, delivery: transport.Delivery, status: int) -> Outcome {
	if code == .None {
		switch {
		case status >= 200 && status < 300: return .None
		case status >= 400 && status < 500: return .Refused
		}
		return .Unknown
	}
	if delivery == .Not_Sent {return .Not_Sent}
	return status >= 400 && status < 500 ? .Refused : .Unknown
}

// True only when running the same command again cannot repeat a change.
retryable_of :: proc(f: ^Fault) -> bool {
	#partial switch f.outcome {
	case .Refused:
		code := string(f.code[:f.code_n])
		return f.http_status == 429 || f.http_status == 409 || code == "rate_limited" || code == "conflict_error"
	case .Not_Sent:
		return f.status == .Network || f.status == .Timed_Out || f.status == .Rate_Limited || f.status == .Unavailable
	}
	return false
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
send :: proc(env: ^Env, ask: Ask, token: secret.Secret, checkpoint := false) -> (transport.Response, transport.Failure) {
	url, err := strings.concatenate({BASE_URL, ask.path})
	if err != nil {return {}, {code = .Memory}}
	defer delete(url)
	content := ask.content == "" ? "application/json" : ask.content
	request := transport.Request {
		method = .GET,
		url = url,
		headers = {{"Notion-Version", VERSION}, {"Accept", "application/json"}, {"User-Agent", USER_AGENT}, {"Content-Type", content}},
		limits = read_limits(MAX_BODY),
		cancel = env.cancel,
		credential = transport.Credential{host = API_HOST, header = "Authorization", prefix = "Bearer ", value = token},
	}
	switch ask.http {
	case .Get:
	case .Query, .Post: request.method = .POST
	case .Patch:        request.method = .PATCH
	case .Delete:       request.method = .DELETE
	}
	if ask.http == .Get || ask.http == .Delete {
		request.headers = request.headers[:3] // no Content-Type without a body
	} else {
		request.body = ask.body
	}
	if ask.http == .Query {
		when MUTANT != "read_once" {
			request.repeatable = true
		}
	}
	if changes(ask.http) {
		request.repeat_refused = true
		when MUTANT == "write_repeated" {
			request.repeatable = true
		}
	}
	if checkpoint {
		request.limits.attempts = 1
		request.repeat_refused = false
		request.repeatable = false
		if stopped(env) {return {}, {code = .Cancelled}}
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

// Notion's code and message from an error answer. The tokens are replaced
// before the message is cut, so that no part of one can remain.
@(private)
provider_error :: proc(f: ^Fault, body: []u8, tokens: []string) {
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
		// A provider may put a sent token where a code belongs: then there is no code.
		for token in tokens {
			if token != "" && strings.contains(code, token) {plain = false}
		}
		if plain {f.code_n = copy(f.code[:], code)}
	}
	message_text, ok := object["message"].(json.String)
	if !ok {return}
	// Without memory there is no message.
	clean: Sink
	clean.b.buf.allocator = mem.dynamic_arena_allocator(&arena)
	if !redacted(&clean, message_text, tokens) {return}
	message_text = sink_text(&clean)
	cut := min(len(message_text), MAX_PROVIDER_MESSAGE)
	for cut > 0 && cut < len(message_text) && !utf8.rune_start(message_text[cut]) {cut -= 1}
	f.message_n = copy(f.message[:], message_text[:cut])
}

// What an exchange means. code and failure_wait come from the transport failure;
// status, retry_header and body from the answer.
@(private)
classify :: proc(code: transport.Code, status: int, failure_wait: i64, retry_header: string, body: []u8, tokens: []string, now: i64) -> Fault {
	f := fault_of(.Ok)
	f.http_status = status
	#partial switch code {
	case .None:
		f.status = status_of_http(status)
		if status == 429 || status == 503 {
			f.retry_after = retry_wait(transport.parse_retry_after(retry_header, now))
		}
		if status >= 400 {provider_error(&f, body, tokens)}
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
classify_exchange :: proc(env: ^Env, resp: ^transport.Response, failure: transport.Failure, tokens: []string) -> Fault {
	if failure.code != .None {
		return classify(failure.code, failure.status, failure.retry_after, "", nil, tokens, 0)
	}
	after, _ := transport.header(resp, "Retry-After")
	return classify(.None, resp.status, -1, after, resp.body, tokens, env.now(env.ctx))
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

// Tests only: runs where a sign-in used to fit between a read of the record and
// the read of its token, so that a replacement there can be seen.
when ODIN_TEST {
	// lifetime: the test's, which clears it before its frame ends.
	@(private, thread_local)
	before_lease: proc(env: ^Env)
}

// The token and the description of the record that supplies it, from one read of
// the store. The caller destroys both, also after a refusal.
@(private)
lease_for :: proc(env: ^Env, account: string, rejected: u64) -> (auth.Lease, auth.Summary, auth.Status) {
	when ODIN_TEST {
		if before_lease != nil {before_lease(env)}
	}
	return auth.acquire_with_summary(env.store, {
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

// Whether the record that supplied a token lets it write.
@(private)
may_write :: proc(summary: auth.Summary) -> bool {
	when MUTANT != "grant_unchecked" {
		return scope_held(summary.scopes, "write")
	} else {
		return true
	}
}

// The check of a write command before it opens a file or sends anything: the
// account must be known and may write. A record that is not active gets the
// status that the lease names, so a missing, revoked or damaged account is not
// reported as read-only, nor a publish without blocks as done. Every request
// checks again.
@(private)
require_write :: proc(env: ^Env, account: string) -> Fault {
	lease, summary, st := lease_for(env, account, 0)
	defer auth.lease_destroy(&lease)
	defer auth.summary_destroy(&summary)
	if st != .Ok {return lease_status(st, 0)}
	if !may_write(summary) {return fault_of(.Write_Not_Allowed)}
	return fault_of(.Ok)
}

// The outcome of a write that never left, or of one that was refused and then
// could not be repeated.
@(private)
unsent :: proc(f: Fault, write: bool, rejected: u64) -> Fault {
	f := f
	if write {
		f.outcome = rejected != 0 ? .Refused : .Not_Sent
		f.retryable = retryable_of(&f)
	}
	return f
}

// One operation with the stored token. After a 401 the store is asked once more
// with the refused generation, and a second request goes out only for a newer
// token. A write goes out only for a record generation that allows writing.
// Ok means a 2xx answer. The caller destroys the response in every case.
@(private)
call :: proc(s: ^Session, ask: Ask) -> (transport.Response, Fault) {
	env := s.env
	write := changes(ask.http)
	if env.store == nil || !env.store.open {return {}, unsent(fault_of(.Not_Signed_In), write, 0)}
	rejected: u64
	for {
		if stopped(env) {return {}, unsent(fault_of(.Cancelled), write, rejected)}
		asked := rejected
		when MUTANT == "rejected_forgotten" {
			asked = 0
		}
		lease, summary, st := lease_for(env, s.account, asked)
		if st != .Ok {
			auth.summary_destroy(&summary)
			auth.lease_destroy(&lease)
			return {}, unsent(lease_status(st, rejected), write, rejected)
		}
		// The grant is that of the record the token came from.
		allowed := !write || may_write(summary)
		checkpoint := s.checkpoint
		if checkpoint != nil {
			identity, binding := checkpoint_lease(s.account, &lease, &summary)
			if binding == .Ok && identity != checkpoint.authority {binding = .Checkpoint_Store}
			if binding == .Ok && stopped(env) {binding = .Cancelled}
			if binding != .Ok {
				auth.summary_destroy(&summary)
				auth.lease_destroy(&lease)
				return {}, unsent(fault_of(binding), write, rejected)
			}
		}
		auth.summary_destroy(&summary)
		if !allowed {
			auth.lease_destroy(&lease)
			return {}, unsent(fault_of(.Write_Not_Allowed), write, rejected)
		}
		if held := hold_token(s, secret.expose(lease.access)); held != .Ok {
			auth.lease_destroy(&lease)
			return {}, unsent(fault_of(held), write, rejected)
		}
		if checkpoint != nil {
			status := Status.Ok
			if !checkpoint_current(env, &checkpoint.journal) {status = .Checkpoint_Store}
			if stopped(env) {status = .Cancelled}
			if status == .Ok && write && !checkpoint_step(&checkpoint.state, .Send, 1, true, false, false, false) {
				status = .Checkpoint_Store
			}
			if status != .Ok {
				auth.lease_destroy(&lease)
				return {}, unsent(fault_of(status), write, rejected)
			}
		}
		resp, failure := send(env, ask, lease.access, checkpoint != nil)
		generation := lease.generation
		auth.lease_destroy(&lease)
		if failure.code == .None && resp.status == 401 && rejected == 0 && checkpoint == nil {
			rejected = generation
			transport.response_destroy(&resp)
			continue
		}
		list: [MAX_TOKENS]string
		f := classify_exchange(env, &resp, failure, held_tokens(s, &list))
		if checkpoint != nil {
			f.message, f.message_n = {}, 0
			f.code, f.code_n = {}, 0
		}
		if write {
			status := failure.code == .None ? resp.status : failure.status
			f.outcome = outcome_of(failure.code, failure.delivery, status)
			f.retryable = retryable_of(&f)
		}
		return resp, f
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
	// The text may hold a token: all of it is reserved before the first byte, so
	// that growth leaves no copy behind.
	need, fits := compact_capacity(len(out.b.buf), body)
	if !fits {return fault_of(.Memory)}
	if err := reserve(&out.b.buf, need); err != nil {return fault_of(.Memory)}
	if !compact(out, text) {return fault_of(.Bad_Response)}
	return fault_of(out.failed ? .Memory : .Ok)
}

@(private)
run_with :: proc(s: ^Session, p: ^Plan, out: ^Sink) -> Fault {
	switch p.op.kind {
	case .Request:
		resp, f := call(s, {http = p.op.post ? .Query : .Get, path = p.path, body = mem.byte_slice(raw_data(p.body), len(p.body))})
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

// Writes one value and appends it to out with every held token replaced. out is
// left as it was unless the result is Ok. The unredacted value is private to
// this call and wiped.
@(private)
publish :: proc(s: ^Session, p: ^Plan, out: ^Sink, produce: proc(s: ^Session, p: ^Plan, value: ^Sink) -> Fault) -> Fault {
	if out.failed {return fault_of(.Memory)}
	value: Sink
	defer sink_wipe(&value)
	f := produce(s, p, &value)
	if f.status != .Ok {return f}
	if value.failed {return fault_of(.Memory)}
	list: [MAX_TOKENS]string
	before := len(out.b.buf)
	if !redacted(out, sink_text(&value), held_tokens(s, &list)) {
		// A refused growth keeps what fitted.
		resize(&out.b.buf, before)
		out.failed = false
		return fault_of(.Memory)
	}
	return f
}

// Runs one planned read and appends its value only: no envelope, and every token
// that was sent is replaced. p is borrowed.
run_operation :: proc(env: ^Env, account: string, p: ^Plan, out: ^Sink) -> Fault {
	session := Session{env = env, account = account}
	defer session_destroy(&session)
	return publish(&session, p, out, run_with)
}
