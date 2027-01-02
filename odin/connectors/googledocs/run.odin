// One command: check the input, lease a token, send, check the reply, write.
// One thread; nothing is kept between two calls.
package connector_googledocs

import "core:mem"
import "core:strconv"
import "core:strings"
import "core:time"
import "core:unicode/utf8"
import auth "../auth"
import google "../google"
import secret "../secret"
import transport "../transport"
import http "../../../vendor/odin-http-client/odin/http"

Env :: struct { // borrowed pointers only; one thread
	google: ^google.Env, // store, token client, clock
	client: ^transport.Client, // opened with the hosts of registry.find("googledocs")
	cancel: ^transport.Cancel, // may be nil
	save_probe: transport.Save_Probe, // for tests of a download; zero in the command
}

@(private)
MAX_PAGE_BYTES :: u64(64 * 1024 * 1024)
@(private)
MAX_NODES :: 16_384
@(private)
JSON_LIMIT :: u64(8 * 1024 * 1024)
// Token renewals after a 401 for one request.
when MUTANT == "retry_twice" {
	@(private)
	RENEWALS :: 2
} else {
	@(private)
	RENEWALS :: 1
}

// The token of one command; session_destroy releases it.
@(private)
Session :: struct {
	env:   ^Env,
	r:     ^Request,
	lease: auth.Lease,
	login: Maybe(auth.Login), // of the first lease; every later one must match
	saved: ^Saved_Run, // synchronous authority, nil for the direct command
	fetched: bool, // the first fetch uses the lease acquired by the command
}

@(private)
session_destroy :: proc(s: ^Session) {
	auth.lease_destroy(&s.lease)
}

// Takes a token, or a renewed one when rejected is the generation of the token
// that Google refused. The old lease ends first; only .Ok publishes a new one.
// The pages and writes of one command go to one sign-in: a renewal that finds
// another one fails.
@(private)
session_lease :: proc(s: ^Session, rejected: u64) -> Outcome {
	auth.lease_destroy(&s.lease)
	lease: auth.Lease
	st: google.Status
	if s.saved != nil {
		g := s.saved.guard
		if !saved_live(g) {return {status = .Cancelled}}
		lease, st = g.acquire(g.ctx, s.r.values[.Account], COMMANDS[s.r.op].need, rejected)
		if st == .Ok && (lease.login != g.login || !saved_lease_live(s, &lease)) {st = .Replaced}
	} else {
		lease, st = google.lease(s.env.google, s.r.values[.Account], COMMANDS[s.r.op].need, rejected, s.login)
	}
	if st != .Ok {
		auth.lease_destroy(&lease)
		if st == .Cancelled {return {status = .Cancelled}}
		return {status = .Sign_In, sign_in = st}
	}
	s.lease = lease
	s.login = lease.login
	return {status = .Ok}
}

// The answer to one request. response is owned by the holder.
@(private)
Sent :: struct {
	response: transport.Response,
	bytes:    u64, // written to the output file
	status:   int,
	failure:  transport.Failure,
}

@(private)
Kind :: enum u8 {
	Read,
	Write, // a change in one request
	Start, // opens an upload session; creates no file
	Part, // a part of an upload that is not the last one
	Last, // the part with the last byte
	Probe, // status of an unfinished resumable session
}

@(private)
Call :: struct {
	kind:        Kind,
	url, host:   string, // lifetime: the caller of fetch
	body:        []u8, // lifetime: the caller of fetch
	path:        string, // download target of a Read
	from, total: u64, // Start: total only. Part and Last: the position of body
}

@(private)
wire_request :: proc(c: ^Command, call: Call, media: bool, fields: ^[4]http.Field, buf: []u8) -> transport.Request {
	method := http.Method.GET
	n := 1
	fields[0] = {"Accept", "*/*" if media else "application/json"}
	fields[1] = {"Content-Type", "application/json"}
	body := call.body
	switch call.kind {
	case .Read:
		if .Post in c.traits {method, n = .POST, 2}
	case .Write:
		method, n = .POST, 2
		#partial switch c.change {
		case .Put: method = .PUT
		case .Patch: method = .PATCH
		case .Delete: method, n, body = .DELETE, 1, nil
		}
	case .Start:
		method, n = .POST, 4
		fields[1] = {"Content-Type", "application/json; charset=UTF-8"}
		fields[2] = {"X-Upload-Content-Length", strconv.write_uint(buf, call.total, 10)}
		fields[3] = {"X-Upload-Content-Type", "application/octet-stream"}
	case .Part, .Last, .Probe:
		method, n = .PUT, 2
		number: [24]u8
		w := google.Writer{buffer = buf}
		google.put(&w, "bytes ")
		if call.kind == .Probe {
			google.put(&w, "*/")
		} else {
			google.put(&w, strconv.write_uint(number[:], call.from, 10))
			google.put(&w, "-")
			google.put(&w, strconv.write_uint(number[:], call.from + u64(len(body)) - 1, 10))
			google.put(&w, "/")
		}
		google.put(&w, strconv.write_uint(number[:], call.total, 10))
		fields[1] = {"Content-Range", string(buf[:w.n])}
	}
	return {method = method, url = call.url, headers = fields[:n], body = body}
}

@(private)
send_once :: proc(s: ^Session, call: Call) -> (sent: Sent) {
	c := &COMMANDS[s.r.op]
	media := call.kind == .Read && .Media in c.traits
	limits := transport.default_limits()
	limits.body = media ? s.r.max_bytes : JSON_LIMIT
	switch call.kind {
	case .Read:        limits.total = media ? 120 * time.Second : 30 * time.Second
	case .Write:       limits.total, limits.head = 120 * time.Second, 120 * time.Second
	case .Start:       limits.total, limits.head = 30 * time.Second, 30 * time.Second
	case .Part, .Last, .Probe: limits.total, limits.head = 300 * time.Second, 300 * time.Second
	}
	fields: [4]http.Field
	buffer: [80]u8
	request := wire_request(c, call, media, &fields, buffer[:])
	request.credential = transport.Credential{
		host = call.host, header = "Authorization", prefix = "Bearer ",
		value = s.lease.access, // lifetime: the session outlives the call
	}
	request.limits, request.cancel = limits, s.env.cancel
	if s.saved != nil {
		if !saved_lease_live(s, &s.lease) {return {failure = {code = .Cancelled}}}
		left := time.tick_diff(time.tick_now(), s.saved.guard.deadline)
		if left <= 0 {return {failure = {code = .Cancelled}}}
		request.limits.total = min(left, limits.total)
		request.cancel = s.saved.guard.cancel
		request.whole = media
		request.foreground_admission = true
		request.admission = {s, saved_transport_live}
		request.before_send = {s, saved_before_send}
	}
	if call.path != "" {
		replace := .Overwrite in s.r.seen
		when MUTANT == "always_replace" {replace = true}
		sent.bytes, sent.status, sent.failure = transport.download(s.env.client, request, call.path, replace, s.env.save_probe)
	} else {
		sent.response, sent.failure = transport.perform(s.env.client, request)
	}
	if sent.failure.code != .None {
		sent.status = sent.failure.status
	} else if call.path == "" {
		sent.status = sent.response.status
	}
	return
}

@(private)
accepts :: proc(kind: Kind, status: int) -> bool {
	switch kind {
	case .Read:          return status == 200
	case .Write, .Start: return status >= 200 && status < 300
	case .Part, .Last, .Probe: return (status >= 200 && status < 300) || status == 308
	}
	return false
}

// What one exchange means. For a request that may change something, only a
// refusal or a request that never left rules out the change.
@(private)
outcome_of :: proc(kind: Kind, sent: ^Sent) -> Outcome {
	f := sent.failure
	changes := kind == .Write || kind == .Last
	when MUTANT == "unknown_as_failed" {
		if kind == .Write {changes = false}
	}
	when MUTANT == "last_as_part" {
		if kind == .Last {changes = false}
	}
	if changes {
		if f.code == .None && accepts(kind, sent.status) {return {status = .Ok}}
		if sent.status >= 200 && sent.status < 300 {return {status = .Outcome_Unknown, effect = .Accepted_Unread}}
		if sent.status >= 400 && sent.status < 500 {
			body := f.code == .None ? sent.response.body : nil
			return {status = status_of_http(sent.status, body), http = sent.status, effect = .Rejected}
		}
		if f.code == .None || f.delivery != .Not_Sent {return {status = .Outcome_Unknown, effect = .Unknown}}
	}
	#partial switch f.code {
	case .None:
		if accepts(kind, sent.status) {return {status = .Ok}}
		return {status = status_of_http(sent.status, sent.response.body), http = sent.status}
	case .Cancelled, .Stopped:
		return {status = .Cancelled}
	case .Too_Large:
		// An error body over its limit still has its status.
		if sent.status >= 300 {return {status = status_of_http(sent.status, nil), http = sent.status}}
		return {status = .Response_Limit}
	case .Protocol:
		// A download reports another 2xx in this way.
		if sent.status > 200 && sent.status < 300 {return {status = .Provider_Error, http = sent.status}}
		return {status = .Response_Invalid}
	case .Encoding:
		return {status = .Response_Invalid}
	case .Rate_Limited:
		return {status = .Rate_Limited}
	case .File:
		return {status = .Output_Failed, detail = f.published ? UNSYNCED_TEXT : ""}
	case .Memory:
		return {status = .Memory}
	case .Unsupported:
		return {status = .Unsupported}
	}
	return {status = .Transport_Failure, code = f.code}
}

// Checks lease freshness before a continuation and repeats a send once after
// a 401. The caller destroys the response on success; a failure returns none.
@(private)
fetch :: proc(s: ^Session, call: Call) -> (Sent, Outcome) {
	if s.fetched {
		expires := s.lease.expires_at
		g := s.env.google
		if expires != 0 && expires - auth.EXPIRY_MARGIN <= g.now(g.ctx) {
			if o := session_lease(s, 0); o.status != .Ok {return {}, o}
		}
	}
	s.fetched = true
	renewed := 0
	current := call
	for {
		sent := send_once(s, current)
		if s.saved != nil && current.kind == .Part && sent.failure.delivery == .Unknown &&
		   sent.status == 0 && saved_transport_live(s) {
			transport.response_destroy(&sent.response)
			// A nonfinal part cannot create a file. Probe that same
			// session and advance only on a validated 308 prefix.
			current = Call{kind = .Probe, url = call.url, host = call.host, total = call.total}
			sent = send_once(s, current)
		}
		if s.saved != nil && s.saved.claim_denied {
			transport.response_destroy(&sent.response)
			return {}, {status = .Admission_Denied}
		}
		if sent.status == 401 && renewed < RENEWALS {
			renewed += 1
			transport.response_destroy(&sent.response)
			if o := session_lease(s, s.lease.generation); o.status != .Ok {
				if call.kind == .Write || call.kind == .Last {
					failure := o
					failure.effect = .Rejected
					return {}, failure
				}
				return {}, o
			}
			continue
		}
		when MUTANT == "retry_write" {
			if call.kind == .Write && sent.status == 503 && renewed < RENEWALS {
				renewed += 1
				transport.response_destroy(&sent.response)
				continue
			}
		}
		o := outcome_of(call.kind, &sent)
		if o.status != .Ok {
			transport.response_destroy(&sent.response)
			return {}, o
		}
		return sent, o
	}
}

// A continuation from Google is followed or returned only when the command line
// would accept it as --page-token and the request with it still fits a URL.
// lifetime: url borrows buffer.
@(private)
usable_cursor :: proc(r: ^Request, cursor: string, buffer: []u8) -> (url: string, usable: bool) {
	if !accept_value(r, .Page_Token, cursor) {return "", false}
	return build_url(r, cursor, buffer)
}

// The most bytes that stand around the pages. The cursor is shorter than
// URL_LIMIT, as its URL fits, and no byte takes more than 6 when quoted.
@(private)
ENVELOPE_ROOM :: len(`{"nextPageToken":`) + 2 + 6 * URL_LIMIT + len(`,"pages":[`) + len("]}\n")

// {"nextPageToken":...,"pages":[...]} is built in the caller's builder, so the
// pages are held once. The cursor is known only after the last page: room for it
// is left before them. False, with out as it was, when out could not grow.
@(private)
envelope_open :: proc(out: ^strings.Builder) -> (start: int, ok: bool) {
	start = len(out.buf)
	return start, resize(&out.buf, start + ENVELOPE_ROOM) == nil
}

// Writes what goes before the pages into the room, moves the pages up to it once
// and ends the object. Nothing grows: the room holds the end too.
@(private)
envelope_close :: proc(out: ^strings.Builder, start: int, cursor: string) -> bool {
	head := strings.builder_from_bytes(out.buf[start:][:ENVELOPE_ROOM])
	ok := emit(&head, `{"nextPageToken":`)
	if ok {ok = cursor == "" ? emit(&head, "null") : emit_string(&head, cursor)}
	if !ok || !emit(&head, `,"pages":[`) {return false}
	n := len(head.buf)
	moved := copy(out.buf[start + n:], out.buf[start + ENVELOPE_ROOM:])
	resize(&out.buf, start + n + moved)
	return emit(out, "]}\n")
}

// False when the builder could not grow.
@(private)
emit :: proc(b: ^strings.Builder, text: string) -> bool {
	return strings.write_string(b, text) == len(text)
}

@(private)
trimmed :: proc(body: []u8) -> string {
	return strings.trim_right(string(body), " \t\r\n")
}

// The checks of a JSON reply, in the order of the design.
@(private)
check_reply :: proc(page: Reply) -> Status {
	if !page.valid || !page.object {return .Response_Invalid}
	if page.leak || page.hidden {return .Redaction_Failure}
	return .Ok
}

@(private)
read_one :: proc(s: ^Session, url: string, input: []u8, out: ^strings.Builder) -> Outcome {
	sent, o := fetch(s, {kind = .Read, url = url, host = COMMANDS[s.r.op].host, body = input})
	if o.status != .Ok {return o}
	defer transport.response_destroy(&sent.response)
	body := sent.response.body
	page, err := scan(body, secret.expose(s.lease.access), paged = false)
	if err != nil {return {status = .Memory}}
	if st := check_reply(page); st != .Ok {return {status = st}}
	if !emit(out, trimmed(body)) || !emit(out, "\n") {return {status = .Memory}}
	return {status = .Ok}
}

// How read_pages asks for one page: fetch, or a fixture of it.
@(private)
Page_Fetch :: #type proc(s: ^Session, call: Call) -> (Sent, Outcome)

// Writes {"nextPageToken":...,"pages":[...]}. A page or byte limit is not an
// error: the cursor of the next page stays in the output. url is the first
// request, built into buffer, and each later one is built there once, after the
// answer that names it. A failure leaves nothing of the answer in out.
@(private)
read_pages :: proc(s: ^Session, url: string, buffer: []u8, out: ^strings.Builder, get: Page_Fetch = fetch) -> Outcome {
	url := url // lifetime: buffer
	pager: transport.Pager
	transport.pager_open(&pager, s.r.max_pages, MAX_PAGE_BYTES)
	defer transport.pager_close(&pager)
	cursor: string // owned; the one that is left after a limit
	defer release_decoded(cursor)
	if !transport.pager_seed(&pager, s.r.values[.Page_Token]) {return {status = .Memory}}
	start, opened := envelope_open(out)
	if !opened {return {status = .Memory}}
	published := false
	defer if !published {
		if s.saved != nil {mem.zero_explicit(raw_data(out.buf[start:]), len(out.buf)-start)}
		resize(&out.buf, start)
	}
	first := true
	loop: for {
		sent, o := get(s, {kind = .Read, url = url, host = COMMANDS[s.r.op].host})
		if o.status != .Ok {return o}
		defer transport.response_destroy(&sent.response)
		body := sent.response.body
		page, err := scan(body, secret.expose(s.lease.access))
		defer release_decoded(page.next)
		if err != nil {return {status = .Memory}}
		if st := check_reply(page); st != .Ok {return {status = st}}
		if page.bad_next {return {status = .Response_Invalid}}
		if !first && !emit(out, ",") {return {status = .Memory}}
		first = false
		if !emit(out, trimmed(body)) {return {status = .Memory}}
		next: string // lifetime: buffer, which the request above no longer reads
		if page.next != "" {
			usable: bool
			next, usable = usable_cursor(s.r, page.next, buffer)
			if !usable {return {status = .Response_Invalid}}
		}
		switch transport.pager_advance(&pager, page.next, u64(len(body))) {
		case .More:
			url = next
		case .Done:
			break loop
		case .Limit:
			cursor, page.next = page.next, {}
			when MUTANT == "cursor_lost" {
				release_decoded(cursor)
				cursor = {}
			}
			break loop
		case .Cycle:
			return {status = .Response_Invalid}
		case .Memory:
			return {status = .Memory}
		}
	}
	if !envelope_close(out, start, cursor) {return {status = .Memory}}
	published = true
	return {status = .Ok}
}

// The longest {"bytes":N} line: a u64 has at most 20 digits.
@(private)
RECEIPT_ROOM :: len(`{"bytes":`) + 20 + len("}\n")

// A file: into --output, or onto standard output when it is text. The room for
// the line of a saved file is made first: once the file has replaced the target,
// nothing is left that could fail for lack of memory. get is fetch or a fixture.
@(private)
read_media :: proc(s: ^Session, url: string, out: ^strings.Builder, get: Page_Fetch = fetch) -> Outcome {
	path := s.r.values[.Output]
	saved_sink := s.saved != nil && path != ""
	if path != "" {
		if len(out.buf) > max(int) - RECEIPT_ROOM || reserve(&out.buf, len(out.buf) + RECEIPT_ROOM) != nil {
			return {status = .Memory}
		}
	}
	sent, o := get(s, {kind = .Read, url = url, host = COMMANDS[s.r.op].host, path = "" if saved_sink else path})
	if o.status != .Ok {return o}
	defer transport.response_destroy(&sent.response)
	if path != "" {
		if saved_sink {
			g := s.saved.guard
			sink := s.saved.plan.sink
			token := secret.expose(s.lease.access)
			if token != "" && strings.contains(string(sent.response.body), token) {
				return {status = .Redaction_Failure}
			}
			found, err := scan(sent.response.body, token, paged = false)
			if err != nil {return {status = .Memory}}
			if found.leak {return {status = .Redaction_Failure}}
			if !saved_transport_live(s) || !g.sink_live(g.ctx, sink) {return {status = .Cancelled}}
			switch g.sink_commit(g.ctx, sink, sent.response.body) {
			case .Failed: return {status = .Output_Failed}
			case .Exists: return {status = .Output_Exists}
			case .Unsynced: return {status = .Outcome_Unknown, effect = .Unknown}
			case .Ok: sent.bytes = u64(len(sent.response.body))
			}
			s.saved.sink_published = true
		}
		number: [24]u8
		if !emit(out, `{"bytes":`) || !emit(out, strconv.write_uint(number[:], sent.bytes, 10)) || !emit(out, "}\n") {
			return {status = .Memory}
		}
		return {status = .Ok}
	}
	text := string(sent.response.body)
	shown := utf8.valid_string(text)
	when MUTANT == "binary_shown" {
		shown = true
	}
	if !shown {return {status = .Output_Required}}
	token := secret.expose(s.lease.access)
	if token != "" && strings.contains(text, token) {return {status = .Redaction_Failure}}
	// An export can be JSON, where the token may be written with escapes.
	found, err := scan(sent.response.body, token, paged = false)
	if err != nil {return {status = .Memory}}
	if found.leak {return {status = .Redaction_Failure}}
	if !emit(out, text) {return {status = .Memory}}
	return {status = .Ok}
}

// The input file of a POST, owned by the caller.
@(private)
load_input :: proc(path: string) -> ([]u8, Outcome) {
	bad := Outcome{status = .Invalid_Argument, detail = "The --input-file must be a regular file of at most 8 MiB that holds a JSON object."}
	data, st := read_input(path, INPUT_LIMIT)
	if st != .Ok {return nil, st == .Invalid_Argument ? bad : Outcome{status = st}}
	found, err := scan(data, "", paged = false)
	if err != nil {
		delete(data)
		return nil, {status = .Memory}
	}
	if !found.valid || !found.object || found.nodes > MAX_NODES {
		delete(data)
		return nil, bad
	}
	return data, {status = .Ok}
}

// The answer to an accepted change. Once here the change happened, so no
// failure says that nothing did. An answer that holds one of hidden is not
// printed.
@(private)
finish_change :: proc(s: ^Session, sent: ^Sent, out: ^strings.Builder, hidden: []string = nil) -> Outcome {
	body := sent.response.body
	unusable := Outcome{status = .Outcome_Unknown, effect = .Accepted_Unread, detail = UNUSABLE_TEXT}
	if len(trimmed(body)) == 0 {
		return emit(out, "{}\n") ? Outcome{status = .Ok, effect = .Applied} : unusable
	}
	// No cursor: nothing of the answer is kept, so no copy of it outlives the scan.
	reply, err := scan(body, secret.expose(s.lease.access), hidden = hidden, paged = false)
	if err != nil {return unusable}
	#partial switch check_reply(reply) {
	case .Ok:
	case .Redaction_Failure:
		return {status = .Redaction_Failure, effect = .Accepted_Unread, detail = reply.leak ? LEAKED_TEXT : ADDRESS_TEXT}
	case:
		return unusable
	}
	if !emit(out, trimmed(body)) || !emit(out, "\n") {return unusable}
	return {status = .Ok, effect = .Applied}
}

@(private)
run_change :: proc(s: ^Session, url: string, body: []u8, out: ^strings.Builder) -> Outcome {
	sent, o := fetch(s, {kind = .Write, url = url, host = COMMANDS[s.r.op].host, body = body})
	if o.status != .Ok {return o}
	defer transport.response_destroy(&sent.response)
	return finish_change(s, &sent, out)
}

// The file of an upload, owned by the caller.
@(private)
load_upload :: proc(r: ^Request) -> ([]u8, Outcome) {
	bad := Outcome{status = .Invalid_Argument, detail = "The --input must be a regular file of at least one byte."}
	data, st := read_input(r.values[.Input], r.max_bytes)
	if st != .Ok {return nil, st == .Invalid_Argument ? bad : Outcome{status = st}}
	if len(data) == 0 {
		delete(data)
		return nil, bad
	}
	return data, {status = .Ok}
}

@(private)
execute :: proc(env: ^Env, r: ^Request, out: ^strings.Builder) -> Outcome {
	c := &COMMANDS[r.op]
	body: strings.Builder
	defer strings.builder_destroy(&body)
	file: []u8
	defer delete(file)
	if c.change != .None {
		if problem := write_problem(r); problem != "" {return {status = .Invalid_Argument, detail = problem}}
		if r.seen & {.Expected_Modified, .Expected_Role} != {} {
			return {status = .Command_Unavailable, detail = EXPECTED_TEXT}
		}
		if o := build_body(r, &body); o.status != .Ok {return o}
	}
	if .Upload in c.traits {
		data, o := load_upload(r)
		if o.status != .Ok {return o}
		file = data
	}
	input: []u8
	defer delete(input)
	if .Post in c.traits {
		data, o := load_input(r.values[.Input_File])
		if o.status != .Ok {return o}
		input = data
	}
	buffer, berr := make([]u8, URL_LIMIT)
	if berr != nil {return {status = .Memory}}
	defer delete(buffer)
	url, fits := build_url(r, "", buffer)
	if !fits {return {status = .Input_Too_Large}}

	if .Dry_Run in r.seen {
		if !emit(out, `{"command":"`) || !emit(out, c.group) || !emit(out, " ") || !emit(out, c.verb) ||
		   !emit(out, `","dryRun":true}` + "\n") {
			return {status = .Memory}
		}
		return {status = .Ok}
	}
	if env == nil {return {status = .Unset}}

	if .Output in r.seen {
		replace := .Overwrite in r.seen
		when MUTANT == "always_replace" {
			replace = true
		}
		switch target_state(r.values[.Output]) {
		case .Absent:
		case .Regular:
			if !replace {return {status = .Output_Exists}}
		case .Other:
			return {status = .Invalid_Argument, detail = "The --output target must be a new path or a regular file."}
		}
	}

	s := Session{env = env, r = r} // lifetime: env and r belong to the caller of run
	defer session_destroy(&s)
	if o := session_lease(&s, 0); o.status != .Ok {return o}
	if .Upload in c.traits {return run_upload(&s, url, body.buf[:], file, out)}
	if c.change != .None {return run_change(&s, url, body.buf[:], out)}
	if .Media in c.traits {return read_media(&s, url, out)}
	if .Page_All in r.seen {return read_pages(&s, url, buffer, out)}
	return read_one(&s, url, input, out)
}

// The whole command except help. Fills out on success and err on failure;
// returns the exit code. env may be nil with --dry-run only.
run :: proc(env: ^Env, r: ^Request, out, err: ^strings.Builder) -> int {
	o := execute(env, r, out)
	if o.status == .Ok {return 0}
	strings.builder_reset(out)
	return write_failure(err, o, r)
}
