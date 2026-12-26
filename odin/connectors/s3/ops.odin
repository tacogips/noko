// The operations: one request through odin/connectors/transport and what is
// written for it. A write or a delete is sent once; a read may be repeated by
// the transport.
package connector_s3

import "core:mem"
import "core:strconv"
import "core:time"
import auth "../auth"
import secret "../secret"
import transport "../transport"
import http "../../../vendor/odin-http-client/odin/http"
import s3xml "../../../vendor/soko/odin/s3xml"

@(private)
MAX_READ_ATTEMPTS :: 3
@(private)
UPLOAD_BYTES_PER_SECOND :: 128 << 10

limits_of :: proc "contextless" (v: Verb, max_bytes, body: int) -> transport.Limits {
	l := transport.Limits {
		body       = MAX_ERROR,
		error_body = MAX_ERROR,
		head       = 30 * time.Second,
		idle       = 30 * time.Second,
		total      = 2 * time.Minute,
		attempts   = MAX_READ_ATTEMPTS,
	}
	switch v {
	case .List:
		l.body = MAX_XML
	case .Get:
		l.body = u64(max_bytes)
		l.total = 10 * time.Minute
	case .Put:
		// The head limit of the transport also covers the upload.
		l.head = 60 * time.Second + time.Duration((body + UPLOAD_BYTES_PER_SECOND - 1) / UPLOAD_BYTES_PER_SECOND) * time.Second
		l.total = l.head + 30 * time.Second
		l.attempts = 1
	case .Delete:
		l.head = 60 * time.Second
		l.total = 90 * time.Second
		l.attempts = 1
	case .Help, .Login, .Accounts, .Logout, .Check, .Head:
	}
	return l
}

// The client and the response of one exchange. The response memory belongs to
// the client's allocator, which points into this struct: never copy it.
@(private)
Call :: struct {
	client:   transport.Client,
	response: transport.Response,
	hosts:    [1]string,
	open:     bool,
}

@(private)
call_close :: proc(c: ^Call) {
	transport.response_destroy(&c.response)
	if c.open {transport.client_close(&c.client)}
	c.open = false
}

// Everything borrowed for the duration of one exchange. lease holds the raw key
// and is destroyed by call_send once the request is signed, before a connection.
@(private)
Exchange :: struct {
	verb:        Verb,
	method:      http.Method,
	url, host:   string,
	account:     Account,
	lease:       ^auth.Lease, // lifetime: the caller's, which outlives call_send
	extra:       []http.Field,
	body:        []u8,
}

@(private)
call_send :: proc(call: ^Call, env: ^Env, x: ^Exchange) -> (Answer, Status) {
	signed: Signed
	defer signed_destroy(&signed)
	now := env.now(env.ctx)
	signed_st := signed_make(&signed, x.method, x.url, x.account.key_id, secret.expose(x.lease.access), x.account.region, x.extra, x.body, now)
	// Nothing after the signature needs the key.
	auth.lease_destroy(x.lease)
	if signed_st != .Ok {return {}, signed_st}
	call.hosts[0] = x.host
	if code := env.connect(env.ctx, &call.client, call.hosts[:]); code != .None {
		return {code = code, delivery = .Not_Sent}, .Ok
	}
	call.open = true
	response, failure := transport.perform(&call.client, {
		method = x.method,
		url = x.url,
		headers = signed.fields[:signed.count],
		body = x.body,
		credential = transport.Credential{host = x.host, header = "Authorization", prefix = CREDENTIAL_PREFIX, value = signed.credential},
		limits = limits_of(x.verb, x.account.max_bytes, len(x.body)),
		cancel = env.cancel,
		// An object stored with Content-Encoding: gzip is returned as stored.
		gzip = x.verb == .Get || x.verb == .Head,
	})
	call.response = response
	answer := Answer{code = failure.code, delivery = failure.delivery, status = failure.status}
	if failure.code == .None {
		answer.status = call.response.status
		if answer.status >= 300 {answer.reason = reason_of(answer.status, call.response.body)}
	}
	return answer, .Ok
}

// A result nobody received: a change may still have happened.
@(private)
lost :: proc "contextless" (v: Verb, st: Status) -> Status {
	return v == .Put || v == .Delete ? .Unknown_Result : st
}

@(private)
emit :: proc(env: ^Env, v: Verb, t: ^Text) -> Status {
	text_put(t, "\n")
	if t.bad {return lost(v, .Memory)}
	if !env.write(env.ctx, .Out, t.buf[:]) {return lost(v, .Output_Failed)}
	return .Ok
}

@(private)
text_etag :: proc(t: ^Text, etag: string) {
	if etag == "" {
		text_put(t, "null")
	} else {
		text_json(t, etag)
	}
}

@(private)
object_line :: proc(t: ^Text, key: string, size: u64, etag: string) {
	text_put(t, `{"key":`)
	text_json(t, key)
	text_put(t, `,"size":`)
	text_u64(t, size)
	text_put(t, `,"etag":`)
	text_etag(t, etag)
	text_put(t, "}")
}

@(private)
list_lines :: proc(t: ^Text, page: ^s3xml.List_Objects_V2_Result, next_cursor: string) {
	text_put(t, `{"objects":[`)
	for item, i in page.contents {
		if i > 0 {text_put(t, ",")}
		object_line(t, item.key, item.size, item.etag)
	}
	text_put(t, `],"commonPrefixes":[`)
	for common, i in page.common_prefixes {
		if i > 0 {text_put(t, ",")}
		text_json(t, common)
	}
	text_put(t, `],"nextCursor":`)
	if next_cursor == "" {
		text_put(t, "null")
	} else {
		text_json(t, next_cursor)
	}
	text_put(t, "}")
}

// The next request of a listing, built by the rules that will send it: .Ok when
// its target is within MAX_TARGET.
@(private)
continuation_fits :: proc(binding: Binding, token: string, allocator := context.allocator) -> Status {
	query, query_st := list_query(binding.list_prefix, binding.delimiter, token, binding.limit, allocator)
	if query_st != .Ok {return query_st}
	defer delete(query, allocator)
	_, host, ok := endpoint_parse(binding.endpoint)
	if !ok {return .Store_Failed}
	url, url_st := url_build({endpoint = binding.endpoint, bucket = binding.bucket}, host, "", query, allocator)
	delete(url, allocator)
	return url_st
}

// What is written after an answer that classify calls Ok.
@(private)
succeed :: proc(env: ^Env, r: ^Request, call: ^Call, binding: Binding, sent_token: string, sent_bytes: int) -> Status {
	t: Text
	defer delete(t.buf)
	status := call.response.status
	switch r.verb {
	case .Check:
		text_put(&t, `{"status":"ok","account":`)
		text_json(&t, r.name)
		text_put(&t, `,"bucket":`)
		text_json(&t, binding.bucket)
		text_put(&t, "}")
	case .Put:
		etag, _ := transport.header(&call.response, "etag")
		object_line(&t, r.key, u64(sent_bytes), etag_ok(etag) ? etag : "")
	case .Head:
		length_text, has_length := transport.header(&call.response, "content-length")
		length, length_ok := number(length_text, max(u64))
		etag, has_etag := transport.header(&call.response, "etag")
		if !has_length || !length_ok || (has_etag && !etag_ok(etag)) {return .Bad_Response}
		object_line(&t, r.key, length, etag)
	case .Get:
		body := call.response.body
		if wanted, ranged := r.range.?; ranged {
			if status != 206 {return .Bad_Range}
			text, _ := transport.header(&call.response, "content-range")
			first, last, total, ok := content_range(text)
			if !ok {return .Bad_Range}
			holds := range_ok(wanted, first, last, total, u64(len(body)))
			if !holds && MUTANT != "range_unchecked" {return .Bad_Range}
		} else if status != 200 {
			return .Bad_Response
		}
		// The object is written from the response, so it is held once.
		return env.write(env.ctx, .Out, body) ? .Ok : .Output_Failed
	case .List:
		page, st := page_read(call.response.body, binding.list_prefix, binding.limit, sent_token)
		if st != .Ok {return st}
		defer s3xml.destroy_list_objects_v2(&page)
		next: string
		defer delete(next)
		if page.is_truncated {
			token, _ := page.next_continuation_token.?
			// A cursor is published only if the request that it asks for can be sent.
			if st = continuation_fits(binding, token); st != .Ok {return st}
			next, st = cursor_seal(binding, token)
			if st != .Ok {return st}
		}
		list_lines(&t, &page, next)
	case .Delete:
		text_put(&t, `{"status":"ok","key":`)
		text_json(&t, r.key)
		text_put(&t, "}")
	case .Help, .Login, .Accounts, .Logout:
		return .Usage
	}
	return emit(env, r.verb, &t)
}

// Reads the body of put. A command the account refuses never reads its input.
// approved is the record the input was admitted against; the caller destroys it
// after every outcome and compares it with the record that signs.
@(private)
put_body :: proc(env: ^Env, r: ^Request, body: ^[dynamic]u8, approved: ^auth.Summary) -> Status {
	summary, st := auth.inspect(env.store, SERVICE, r.name)
	if st != .Ok {return status_of(st)}
	approved^ = summary
	if summary.state != .Active {return .No_Account}
	a, ok := account_decode(summary.subject, summary.scopes)
	if !ok {return .Store_Failed}
	if refused := admit(a, r, ""); refused != .Ok {return refused}
	switch env.input(env.ctx, false, a.max_bytes, body) {
	case .Ok:
	case .Too_Large:
		return .Too_Large
	case .Unsafe:
		return .Unsafe_Input
	case .Failed:
		return .Input_Failed
	case .Memory:
		return .Memory
	}
	return len(body) > a.max_bytes ? .Too_Large : .Ok
}

// Whether both reads saw one active record. A record that was replaced, or
// deleted and made again, differs in its generation, destination or rights.
@(private)
same_record :: proc(approved, opened: auth.Summary) -> bool {
	return opened.state == .Active && approved.generation == opened.generation &&
		approved.subject == opened.subject && approved.scopes == opened.scopes
}

// check, put, get, head, list and delete.
@(private)
object :: proc(env: ^Env, r: ^Request) -> Status {
	if env.store == nil || !env.store.open {return .No_Account}
	body: [dynamic]u8
	defer delete(body)
	approved: auth.Summary // of put only
	defer auth.summary_destroy(&approved)
	if r.verb == .Put {
		if st := put_body(env, r, &body, &approved); st != .Ok {return st}
	}
	if env.armed != nil {env.armed(env.ctx)}

	opened: Opened
	defer opened_destroy(&opened)
	if st := account_open(env, r.name, &opened); st != .Ok {return st}
	// The bytes were read for one destination; they are signed for no other.
	if r.verb == .Put && !same_record(approved, opened.summary) {return .Store_Busy}
	a := opened.account
	list_prefix := r.prefix.? or_else a.prefix
	if st := admit(a, r, list_prefix); st != .Ok {return st}
	if r.verb == .Put && len(body) > a.max_bytes {return .Too_Large}
	_, host, endpoint_ok := endpoint_parse(a.endpoint)
	if !endpoint_ok {return .Store_Failed}

	binding := Binding {
		endpoint       = a.endpoint,
		region         = a.region,
		bucket         = a.bucket,
		account_prefix = a.prefix,
		list_prefix    = list_prefix,
		delimiter      = r.delimiter,
		limit          = r.limit,
	}
	token, query: string
	defer delete(token)
	defer delete(query)
	key := r.key
	method: http.Method
	#partial switch r.verb {
	case .Check:
		method, key = .HEAD, ""
	case .Put:
		method = .PUT
	case .Get:
		method = .GET
	case .Head:
		method = .HEAD
	case .Delete:
		method = .DELETE
	case .List:
		method, key = .GET, ""
		st: Status
		if r.cursor != "" {
			token, st = cursor_open(binding, r.cursor)
			if st != .Ok {return st}
		}
		query, st = list_query(list_prefix, r.delimiter, token, r.limit)
		if st != .Ok {return st}
	}
	url, url_st := url_build(a, host, key, query)
	if url_st != .Ok {return url_st}
	defer delete(url)

	// The headers borrow range_text, so it lives as long as the exchange.
	range_text: [48]u8
	extra: [3]http.Field
	count := 0
	if wanted, ranged := r.range.?; ranged && r.verb == .Get {
		digits: [2][24]u8
		l := Line{buf = range_text[:]}
		line_put(&l, "bytes=", strconv.write_uint(digits[0][:], wanted.first, 10), "-", strconv.write_uint(digits[1][:], wanted.last, 10))
		extra[count] = {"range", string(range_text[:l.n])}
		count += 1
	}
	if r.if_match != "" {
		extra[count] = {"if-match", r.if_match}
		count += 1
	}
	if r.if_none_match != "" {
		extra[count] = {"if-none-match", r.if_none_match}
		count += 1
	}

	exchange := Exchange {
		verb        = r.verb,
		method      = method,
		url         = url,
		host        = host,
		account     = a,
		lease       = &opened.lease,
		extra       = extra[:count],
		body        = body[:],
	}
	call: Call
	defer call_close(&call)
	answer, sent := call_send(&call, env, &exchange)
	if sent != .Ok {return sent}
	if st := classify(r.verb, answer); st != .Ok {return st}
	return succeed(env, r, &call, binding, token, len(body))
}

// Tests only: replaces what the store reported for a change it already made or
// refused, so that an uncertain or damaged answer can be checked.
when ODIN_TEST {
	// lifetime: the test's, which clears it before its frame ends.
	@(private, thread_local)
	store_answer: proc(st: auth.Status) -> auth.Status
}

@(private)
answered :: proc(st: auth.Status) -> auth.Status {
	when ODIN_TEST {
		if store_answer != nil {return store_answer(st)}
	}
	return st
}

// The success line of a change of one account, built before the change so that
// reporting it needs no allocation after it.
@(private)
account_line :: proc(t: ^Text, name: string) -> bool {
	text_put(t, `{"status":"ok","account":`)
	text_json(t, name)
	text_put(t, "}\n")
	return !t.bad
}

// Reads the key file and stores the account. The input and the parsed key are
// wiped when this returns, before anything is written.
@(private)
login_store :: proc(env: ^Env, r: ^Request, t: ^Text) -> Status {
	// The callback reserves limit + 1 bytes once, so no copy of the secret is
	// left in freed memory.
	input: [dynamic]u8
	defer {
		if cap(input) > 0 {mem.zero_explicit(raw_data(input), cap(input))}
		delete(input)
	}
	switch env.input(env.ctx, true, MAX_CREDENTIAL, &input) {
	case .Ok:
	case .Too_Large:
		return .Bad_Credential
	case .Unsafe:
		return .Unsafe_Input
	case .Failed:
		return .Input_Failed
	case .Memory:
		return .Memory
	}
	// Nothing here watches the cancel flag, so a signal keeps ending the process;
	// the record is replaced by one rename.
	key_id, private_key, st := credential_parse(input[:])
	if st != .Ok {return st}
	defer delete(key_id)
	defer secret.destroy(&private_key)
	account := r.account
	account.key_id = key_id
	subject, scopes, encoded := account_encode(account)
	if encoded != .Ok {return encoded}
	defer delete(subject)
	defer delete(scopes)
	if !account_line(t, r.name) {return .Memory}
	// Without --replace the record must not exist yet.
	expect: Maybe(u64)
	if !r.replace {expect = 0}
	_, put_st := auth.put(env.store, SERVICE, r.name, {subject = subject, scopes = scopes, access = private_key}, expect)
	stored := answered(put_st)
	if stored == .Conflict {return .Account_Exists}
	return stored == .Ok ? .Ok : status_of(stored)
}

// Saves the account. The key file is read from the input and not kept.
@(private)
login :: proc(env: ^Env, r: ^Request) -> Status {
	if env.store == nil || !env.store.open {return .Store_Failed}
	t: Text
	defer delete(t.buf)
	if st := login_store(env, r, &t); st != .Ok {return st}
	return env.write(env.ctx, .Out, t.buf[:]) ? .Ok : .Saved_Unreported
}

// One unreadable record does not hide the others.
@(private)
accounts :: proc(env: ^Env) -> Status {
	names: []string
	if env.store != nil && env.store.open {
		st: auth.Status
		names, st = auth.list(env.store, SERVICE)
		if st != .Ok {return status_of(st)}
	}
	defer auth.accounts_destroy(names)
	t: Text
	defer delete(t.buf)
	text_put(&t, `{"accounts":[`)
	for name, i in names {
		summary, st := auth.inspect(env.store, SERVICE, name)
		defer auth.summary_destroy(&summary)
		a, ok := account_decode(summary.subject, summary.scopes)
		ready := st == .Ok && summary.state == .Active && ok
		if i > 0 {text_put(&t, ",")}
		text_put(&t, `{"account":`)
		text_json(&t, name)
		if !ready {
			text_put(&t, `,"state":"unreadable"}`)
			continue
		}
		text_put(&t, `,"state":"ready","endpoint":`)
		text_json(&t, a.endpoint)
		text_put(&t, `,"region":`)
		text_json(&t, a.region)
		text_put(&t, `,"bucket":`)
		text_json(&t, a.bucket)
		text_put(&t, `,"prefix":`)
		text_json(&t, a.prefix)
		text_put(&t, `,"allow":[`)
		first := true
		for right in Right {
			if right not_in a.rights {continue}
			if !first {text_put(&t, ",")}
			text_json(&t, right_name(right))
			first = false
		}
		text_put(&t, `],"maxBytes":`)
		text_u64(&t, u64(a.max_bytes))
		text_put(&t, "}")
	}
	text_put(&t, "]}")
	return emit(env, .Accounts, &t)
}

@(private)
logout :: proc(env: ^Env, r: ^Request) -> Status {
	if env.store == nil || !env.store.open {return .No_Account}
	t: Text
	defer delete(t.buf)
	if !account_line(&t, r.name) {return .Memory}
	if st := answered(auth.delete_account(env.store, SERVICE, r.name)); st != .Ok {return status_of(st)}
	return env.write(env.ctx, .Out, t.buf[:]) ? .Ok : .Saved_Unreported
}

// Writes the result or one error line and returns the exit code.
run :: proc(env: ^Env, r: ^Request) -> int {
	st := Status.Ok
	switch r.verb {
	case .Help:
		usage := USAGE
		if !env.write(env.ctx, .Out, transmute([]u8)usage) {st = .Output_Failed}
	case .Login:
		st = login(env, r)
	case .Accounts:
		st = accounts(env)
	case .Logout:
		st = logout(env, r)
	case .Check, .Put, .Get, .Head, .List, .Delete:
		st = object(env, r)
	}
	return st == .Ok ? 0 : write_error(env, st)
}
