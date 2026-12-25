// One command: check the input, lease a token, send, check the reply, write.
// One thread; nothing is kept between two calls.
package connector_googledocs

import "core:strconv"
import "core:strings"
import "core:time"
import "core:unicode/utf8"
import auth "../auth"
import google "../google"
import secret "../secret"
import transport "../transport"

Env :: struct { // borrowed pointers only; one thread
	google: ^google.Env, // store, token client, clock
	client: ^transport.Client, // opened with the hosts of registry.find("googledocs")
	cancel: ^transport.Cancel, // may be nil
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
}

@(private)
session_destroy :: proc(s: ^Session) {
	auth.lease_destroy(&s.lease)
}

// Takes a token, or a renewed one when rejected is the generation of the token
// that Google refused. The old lease ends first; only .Ok publishes a new one.
@(private)
session_lease :: proc(s: ^Session, rejected: u64) -> Outcome {
	auth.lease_destroy(&s.lease)
	lease, st := google.lease(s.env.google, s.r.values[.Account], COMMANDS[s.r.op].need, rejected)
	if st != .Ok {
		auth.lease_destroy(&lease)
		if st == .Cancelled {return {status = .Cancelled}}
		return {status = .Sign_In, sign_in = st}
	}
	s.lease = lease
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

// input is the body of a POST; path selects a download into that file.
@(private)
send_once :: proc(s: ^Session, url: string, input: []u8, path: string) -> (sent: Sent) {
	c := &COMMANDS[s.r.op]
	media := .Media in c.traits
	limits := transport.default_limits()
	limits.body = media ? s.r.max_bytes : JSON_LIMIT
	limits.total = media ? 120 * time.Second : 30 * time.Second
	credential := transport.Credential {
		host   = c.host,
		header = "Authorization",
		prefix = "Bearer ",
		value  = s.lease.access, // lifetime: the session, which outlives the call
	}
	if .Post in c.traits {
		sent.response, sent.failure = transport.perform(
			s.env.client,
			{
				method = .POST,
				url = url,
				headers = {{"Accept", "application/json"}, {"Content-Type", "application/json"}},
				body = input,
				credential = credential,
				limits = limits,
				cancel = s.env.cancel,
			},
		)
	} else if path != "" {
		replace := .Overwrite in s.r.seen
		when MUTANT == "always_replace" {
			replace = true
		}
		sent.bytes, sent.status, sent.failure = transport.download(
			s.env.client,
			{method = .GET, url = url, headers = {{"Accept", "*/*"}}, credential = credential, limits = limits, cancel = s.env.cancel},
			path,
			replace,
		)
	} else {
		accept := media ? "*/*" : "application/json"
		sent.response, sent.failure = transport.perform(
			s.env.client,
			{method = .GET, url = url, headers = {{"Accept", accept}}, credential = credential, limits = limits, cancel = s.env.cancel},
		)
	}
	if sent.failure.code != .None {
		sent.status = sent.failure.status
	} else if path == "" {
		sent.status = sent.response.status
	}
	return
}

@(private)
outcome_of :: proc(sent: ^Sent) -> Outcome {
	f := sent.failure
	#partial switch f.code {
	case .None:
		if sent.status == 200 {return {status = .Ok}}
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
		return {status = .Output_Failed}
	case .Memory:
		return {status = .Memory}
	case .Unsupported:
		return {status = .Unsupported}
	}
	return {status = .Transport_Failure, code = f.code}
}

// Sends, and once more with a renewed token after a 401. The caller destroys
// the response of a successful result; a failure returns none.
@(private)
fetch :: proc(s: ^Session, url: string, input: []u8, path: string) -> (Sent, Outcome) {
	renewed := 0
	for {
		sent := send_once(s, url, input, path)
		if sent.status == 401 && renewed < RENEWALS {
			renewed += 1
			transport.response_destroy(&sent.response)
			if o := session_lease(s, s.lease.generation); o.status != .Ok {return {}, o}
			continue
		}
		o := outcome_of(&sent)
		if o.status != .Ok {
			transport.response_destroy(&sent.response)
			return {}, o
		}
		return sent, o
	}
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
	if page.leak {return .Redaction_Failure}
	return .Ok
}

@(private)
read_one :: proc(s: ^Session, url: string, input: []u8, out: ^strings.Builder) -> Outcome {
	sent, o := fetch(s, url, input, "")
	if o.status != .Ok {return o}
	defer transport.response_destroy(&sent.response)
	body := sent.response.body
	page, err := scan(body, secret.expose(s.lease.access))
	defer delete(page.next)
	if err != nil {return {status = .Memory}}
	if st := check_reply(page); st != .Ok {return {status = st}}
	if !emit(out, trimmed(body)) || !emit(out, "\n") {return {status = .Memory}}
	return {status = .Ok}
}

// Writes {"nextPageToken":...,"pages":[...]}. A page or byte limit is not an
// error: the cursor of the next page stays in the output.
@(private)
read_pages :: proc(s: ^Session, buffer: []u8, out: ^strings.Builder) -> Outcome {
	pager: transport.Pager
	transport.pager_open(&pager, s.r.max_pages, MAX_PAGE_BYTES)
	defer transport.pager_close(&pager)
	pages: strings.Builder
	defer strings.builder_destroy(&pages)
	cursor: string // owned; the one to send, or after the loop the one that is left
	defer delete(cursor)
	first := true
	loop: for {
		url, fits := build_url(s.r, cursor, buffer)
		if !fits {return {status = .Input_Too_Large}}
		sent, o := fetch(s, url, nil, "")
		if o.status != .Ok {return o}
		defer transport.response_destroy(&sent.response)
		body := sent.response.body
		page, err := scan(body, secret.expose(s.lease.access))
		defer delete(page.next)
		if err != nil {return {status = .Memory}}
		if st := check_reply(page); st != .Ok {return {status = st}}
		if page.bad_next {return {status = .Response_Invalid}}
		if !first && !emit(&pages, ",") {return {status = .Memory}}
		first = false
		if !emit(&pages, trimmed(body)) {return {status = .Memory}}
		switch transport.pager_advance(&pager, page.next, u64(len(body))) {
		case .More:
			delete(cursor)
			cursor, page.next = page.next, {}
		case .Done:
			delete(cursor)
			cursor = {}
			break loop
		case .Limit:
			delete(cursor)
			cursor, page.next = page.next, {}
			when MUTANT == "cursor_lost" {
				delete(cursor)
				cursor = {}
			}
			break loop
		case .Cycle:
			return {status = .Response_Invalid}
		case .Memory:
			return {status = .Memory}
		}
	}
	if !emit(out, `{"nextPageToken":`) {return {status = .Memory}}
	if cursor == "" {
		if !emit(out, "null") {return {status = .Memory}}
	} else {
		before := strings.builder_len(out^)
		google.write_json_string(out, cursor)
		// The quoted form is at least two bytes longer than the text.
		if strings.builder_len(out^) - before < len(cursor) + 2 {return {status = .Memory}}
	}
	if !emit(out, `,"pages":[`) || !emit(out, strings.to_string(pages)) || !emit(out, "]}\n") {
		return {status = .Memory}
	}
	return {status = .Ok}
}

// A file: into --output, or onto standard output when it is text.
@(private)
read_media :: proc(s: ^Session, url: string, out: ^strings.Builder) -> Outcome {
	path := s.r.values[.Output]
	sent, o := fetch(s, url, nil, path)
	if o.status != .Ok {return o}
	defer transport.response_destroy(&sent.response)
	if path != "" {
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
	found, err := scan(sent.response.body, token)
	defer delete(found.next)
	if err != nil {return {status = .Memory}}
	if found.leak {return {status = .Redaction_Failure}}
	if !emit(out, text) {return {status = .Memory}}
	return {status = .Ok}
}

// The input file of a POST, owned by the caller.
@(private)
load_input :: proc(path: string) -> ([]u8, Outcome) {
	bad := Outcome{status = .Invalid_Argument, detail = "The --input-file must be a regular file of at most 8 MiB that holds a JSON object."}
	data, st := read_input(path)
	if st != .Ok {return nil, st == .Invalid_Argument ? bad : Outcome{status = st}}
	found, err := scan(data, "")
	delete(found.next)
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

@(private)
execute :: proc(env: ^Env, r: ^Request, out: ^strings.Builder) -> Outcome {
	c := &COMMANDS[r.op]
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
	if .Media in c.traits {return read_media(&s, url, out)}
	if .Page_All in r.seen {return read_pages(&s, buffer, out)}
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
