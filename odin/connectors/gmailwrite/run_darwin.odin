#+build darwin
// Drafts and sending: the files of the request, the one procedure that writes
// to Gmail, the upload, and the run of one command. The host supplies the
// transport, the bearer and its renewal through gmail.Env. No thread is
// started here.
package connector_gmailwrite

import "core:crypto"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"
import gmail "../gmail"
import secret "../secret"
import transport "../transport"

// Both must be true before anything is sent.
Permit :: struct {
	asked, granted: bool, // --allow-send, and the stored gmail.send scope
}

// Filled in place and not moved: the allocator of the arena points into it.
Prepared :: struct {
	req:   Request,
	mail:  Mail, // lifetime: points into arena
	arena: virtual.Arena, // owned; released by prepared_destroy
	open:  bool,
}

Result :: struct {
	st:      gmail.Status,
	unknown: bool, // a write may have happened
	trouble: Trouble,
}

@(private)
PREFIX :: "https://gmail.googleapis.com/gmail/v1/users/me/"
@(private)
UPLOAD_PREFIX :: "https://gmail.googleapis.com/upload/gmail/v1/users/me/"
@(private)
LOCATION_PREFIX :: "https://gmail.googleapis.com/"
@(private)
MAX_LOCATION :: 4096

@(private)
has_mail :: proc(op: Operation) -> bool {
	#partial switch op {
	case .Draft_Create, .Draft_Update, .Draft_Reply, .Draft_Forward, .Send_Message, .Send_Reply, .Send_Forward:
		return true
	}
	return false
}

@(private)
is_reply :: proc(op: Operation) -> bool {
	return op == .Draft_Reply || op == .Send_Reply
}

@(private)
is_forward :: proc(op: Operation) -> bool {
	return op == .Draft_Forward || op == .Send_Forward
}

prepared_destroy :: proc(p: ^Prepared) {
	if p.open {virtual.arena_destroy(&p.arena)}
	p^ = {}
}

@(private)
Read_Problem :: enum u8 {
	None,
	Failed, // cannot be opened or read, or is not a regular file
	Too_Large,
	Memory,
}

// One read that rides out EINTR and a descriptor that is not ready.
@(private)
read_some :: proc(fd: posix.FD, buf: []u8) -> (n: int, ok: bool) {
	for {
		got := posix.read(fd, raw_data(buf), uint(len(buf)))
		if got >= 0 {return int(got), true}
		#partial switch posix.errno() {
		case .EINTR:
		case .EAGAIN:
			time.sleep(10 * time.Millisecond)
		case:
			return 0, false
		}
	}
}

// Standard input, at most limit bytes, copied into a.
@(private)
read_stdin :: proc(limit: int, a: mem.Allocator) -> (data: []u8, problem: Read_Problem) {
	gathered, gerr := make([dynamic]u8, 0, 4096, context.allocator)
	if gerr != nil {return nil, .Memory}
	defer delete(gathered)
	chunk: [64 * 1024]u8
	for {
		n, ok := read_some(posix.FD(0), chunk[:])
		if !ok {return nil, .Failed}
		if n == 0 {break}
		if len(gathered) + n > limit {return nil, .Too_Large}
		if _, err := append(&gathered, ..chunk[:n]); err != nil {return nil, .Memory}
	}
	out, err := make([]u8, len(gathered), a)
	if err != nil {return nil, .Memory}
	copy(out, gathered[:])
	return out, .None
}

// A regular file of at most limit bytes, read whole into a. A file that
// shrank or grew since its size was read is refused. With stdin, "-" reads
// descriptor 0 instead and needs no file. source is for tests.
@(private)
read_input :: proc(path: string, limit: int, stdin: bool, a: mem.Allocator, source: transport.Source = {}) -> (data: []u8, problem: Read_Problem) {
	if stdin && path == "-" {return read_stdin(limit, a)}
	cpath, cerr := strings.clone_to_cstring(path, context.temp_allocator)
	if cerr != nil {return nil, .Memory}
	fd := posix.open(cpath, {.CLOEXEC, .NONBLOCK})
	if fd < 0 {return nil, .Failed}
	info: posix.stat_t
	problem = .Failed
	if posix.fstat(fd, &info) == .OK && posix.S_ISREG(info.st_mode) && info.st_size >= 0 {
		if i64(info.st_size) > i64(limit) {
			problem = .Too_Large
		} else if buf, err := make([]u8, int(info.st_size), a); err != nil {
			problem = .Memory
		} else if transport.read_exact(i32(fd), buf, source) == .Ok {
			data, problem = buf, .None
		}
	}
	// A failed close leaves the read in doubt.
	if posix.close(fd) != .OK && problem == .None {return nil, .Failed}
	return
}

@(private)
content_type_of :: proc(name: string) -> string {
	at := strings.last_index_byte(name, '.')
	if at < 0 {return "application/octet-stream"}
	ending := name[at + 1:]
	table := [?][2]string {
		{"pdf", "application/pdf"},
		{"txt", "text/plain"},
		{"csv", "text/csv"},
		{"html", "text/html"},
		{"json", "application/json"},
		{"png", "image/png"},
		{"jpg", "image/jpeg"},
		{"jpeg", "image/jpeg"},
		{"gif", "image/gif"},
		{"zip", "application/zip"},
		{"ics", "text/calendar"},
		{"docx", "application/vnd.openxmlformats-officedocument.wordprocessingml.document"},
		{"xlsx", "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"},
		{"pptx", "application/vnd.openxmlformats-officedocument.presentationml.presentation"},
	}
	for row in table {
		if strings.equal_fold(ending, row[0]) {return row[1]}
	}
	return "application/octet-stream"
}

@(private)
status_of_trouble :: proc(t: Trouble) -> gmail.Status {
	#partial switch t.problem {
	case .None:         return .Ok
	case .Memory:       return .Storage
	case .Original_Raw: return .Bad_Response
	}
	return .Invalid
}

// The files of --attach, added to the mail.
@(private)
add_files :: proc(p: ^Prepared, a: mem.Allocator) -> Trouble {
	req := &p.req
	total := len(p.mail.text)
	for part in p.mail.attachments {total += len(part.bytes)}
	if total > MAX_MESSAGE {return {.Too_Large, ""}}
	if len(p.mail.attachments) + req.attach_n > MAX_ATTACHMENTS {return {.Mail_Field, "attachments"}}
	if req.attach_n == 0 {return {}}
	parts, err := make([]Attachment, len(p.mail.attachments) + req.attach_n, a)
	if err != nil {return out_of_memory()}
	n := copy(parts, p.mail.attachments)
	for path in req.attach[:req.attach_n] {
		name := path[strings.last_index_byte(path, '/') + 1:]
		if !valid_file_name(name) {return {.Attachment_Name, name}}
		data, problem := read_input(path, MAX_MESSAGE - total, false, a)
		switch problem {
		case .None:
		case .Failed:    return {.Attachment_File, path}
		case .Too_Large: return {.Too_Large, ""}
		case .Memory:    return out_of_memory()
		}
		total += len(data)
		parts[n] = {name, content_type_of(name), data}
		n += 1
	}
	p.mail.attachments = parts[:n]
	return {}
}

// Checks the permission flag, the mail file, the attachments and the size of
// the message. It opens no credential store and sends nothing. p starts zeroed.
// req borrows from the arguments, which must outlive p.
prepare :: proc(req: Request, p: ^Prepared) -> (gmail.Status, Trouble) {
	p.req = req
	if sends(req.op) && !req.allow_send && MUTANT != "flag_ignored" {
		return .Denied, {.No_Permission, ""}
	}
	if !has_mail(req.op) {return .Ok, {}}
	if virtual.arena_init_growing(&p.arena) != nil {return .Storage, out_of_memory()}
	p.open = true
	a := virtual.arena_allocator(&p.arena)
	data, problem := read_input(req.mail, MAX_MAIL_FILE, true, a)
	switch problem {
	case .None:
	case .Failed, .Too_Large: return .Invalid, {.Mail_File, req.mail}
	case .Memory:             return .Storage, out_of_memory()
	}
	needs_subject := req.op == .Draft_Create || req.op == .Draft_Update || req.op == .Send_Message
	trouble: Trouble
	p.mail, trouble = mail_parse(data, needs_subject, a)
	if trouble.problem != .None {return status_of_trouble(trouble), trouble}
	trouble = add_files(p, a)
	if trouble.problem != .None {return status_of_trouble(trouble), trouble}
	// Refused now, before an original is fetched. A reply or forward replaces
	// the subject, so it is left out here.
	trial := p.mail
	if is_reply(req.op) || is_forward(req.op) {trial.subject = ""}
	boundary: [37]u8
	for &c in boundary {c = 'x'}
	_, trouble = mime_measure(&trial, string(boundary[:]))
	if trouble.problem != .None {return status_of_trouble(trouble), trouble}
	return .Ok, {}
}

// ---------------------------------------------------------------------------
// The one write.

@(private)
Verb :: enum u8 {
	Post,
	Put,
	Delete,
}

@(private)
Field :: transport.Field

@(private)
Call :: struct {
	verb:    Verb,
	url:     string, // complete; never a secret of ours, but an upload address is private
	body:    []u8,
	headers: []Field,
	sending: bool, // part of a send
	upload:  bool, // part of an upload session, which the upload machine repeats
	// The budget of that session, charged before each dispatch; nil otherwise.
	// lifetime: upload_run, which outlives the call.
	budget:  ^Upload_Budget,
	mime:    int, // bytes of the message in body, which the budget counts
	review:  ^Reviewed_Send, // lifetime: the caller through transport.perform
}

// Whether the budget of an upload still allows this call. A call of no session
// has no budget.
@(private)
affordable :: proc(c: Call) -> bool {
	if c.budget == nil {return true}
	_, fits := budget_admit(c.budget^, c.mime)
	return fits
}

@(private)
is_cancelled :: proc(env: ^gmail.Env) -> bool {
	return env.cancel != nil && sync.atomic_load(&env.cancel.flag) != 0
}

@(private)
refusal_status :: proc(env: ^gmail.Env, code: transport.Code, status: int) -> gmail.Status {
	switch {
	case status == 401:
		return .Auth
	case status == 403:
		return .Http if env.reason == .Rate else .Auth
	case status != 0:
		return .Http
	case code == .Cancelled:
		return .Cancelled
	case code == .Timeout:
		return .Timeout
	}
	return .Transport
}

// The only procedure that writes to Gmail. A request whose path ends in /send,
// and every request of a send, leaves only with a complete permit. It is
// repeated once after a 401, when Gmail did nothing, with a renewed token. A
// call of an upload is charged to its budget before each dispatch; with the
// budget spent nothing is renewed or sent.
// resp is owned by the caller (transport.response_destroy). unsent: nothing
// left this process.
@(private)
mutate :: proc(env: ^gmail.Env, permit: Permit, c: Call) -> (resp: transport.Response, o: Outcome, st: gmail.Status, unsent: bool) {
	path := c.url
	if at := strings.index_byte(path, '?'); at >= 0 {path = path[:at]}
	if (c.sending || strings.has_suffix(path, "/send")) && MUTANT != "update_sends" {
		if !permit.asked || !permit.granted {return {}, .Refused, .Denied, true}
	}
	if env.client == nil {return {}, .Refused, .Unimplemented, true}
	if c.review != nil && (c.verb != .Post || c.url != REVIEWED_TARGET || c.sending || c.upload ||
	   c.budget != nil || permit != {} || env.renew != nil || c.review.admission.allowed == nil) {
		return {}, .Refused, .Denied, true
	}
	attempts := 1 if c.review != nil else 2
	rejected := false
	for attempt in 0 ..< attempts {
		env.http, env.reason = 0, .None
		if !affordable(c) {return {}, .Refused, .Transport, true}
		if env.renew != nil {
			if rst := env.renew(env, rejected); rst != .Ok {return {}, .Refused, rst, true}
		}
		if is_cancelled(env) {return {}, .Refused, .Cancelled, true}
		write, found := gmail.endpoint(env, .Write)
		if !found {return {}, .Refused, .Unimplemented, true}
		// A minute, and a second for each started 64 KiB of the body.
		limit := 60 * time.Second + time.Duration((len(c.body) + 65535) / 65536) * time.Second
		limits := transport.default_limits()
		limits.body = MAX_ANSWER
		limits.error_body = gmail.MAX_ERROR_BODY
		limits.connect, limits.idle = 30 * time.Second, 30 * time.Second
		limits.head, limits.total = limit, limit
		limits.redirects, limits.attempts = 0, 1
		if c.review != nil {
			left := time.tick_diff(time.tick_now(), c.review.deadline)
			if left <= 0 {return {}, .Refused, .Timeout, true}
			limits.head, limits.total = min(left, 30 * time.Second), min(left, 30 * time.Second)
		}
		req := transport.Request {
			url        = c.url,
			headers    = c.headers,
			limits     = limits,
			cancel     = env.cancel,
			credential = transport.Credential{host = write.authority, header = "Authorization", prefix = "Bearer ", value = env.bearer},
		}
		if c.review != nil {req.admission = c.review.admission}
		switch c.verb {
		case .Post:   req.method = .POST
		case .Put:    req.method = .PUT
		case .Delete: req.method = .DELETE
		}
		if len(c.body) > 0 {req.body = c.body}
		if c.budget != nil {
			charged, fits := budget_admit(c.budget^, c.mime)
			if !fits {return {}, .Refused, .Transport, true}
			c.budget^ = charged
		}
		answer, failure := transport.perform(env.client, req)
		status := failure.status
		if failure.code == .None {status = answer.status}
		env.http = status
		if status >= 400 {env.reason = gmail.reason_of_body(status, answer.body)}
		if failure.code == .Rate_Limited {env.reason = .Rate}
		o = outcome_of(failure.code, status, failure.delivery)
		not_sent := failure.code != .None && failure.delivery == .Not_Sent
		if status == 401 && c.review == nil && attempt == 0 && env.renew != nil && affordable(c) {
			transport.response_destroy(&answer)
			rejected = true
			continue
		}
		when MUTANT == "repeat_unknown" {
			if o == .Unknown && c.review == nil && attempt == 0 && !c.upload && !is_cancelled(env) {
				transport.response_destroy(&answer)
				continue
			}
		}
		switch o {
		case .Accepted: st = .Ok
		case .Refused:  st = refusal_status(env, failure.code, status)
		case .Unknown:
			st = failure.code == .Cancelled ? .Cancelled : failure.code == .Timeout ? .Timeout : status != 0 ? .Http : .Transport
		}
		return answer, o, st, not_sent
	}
	// The second attempt always returns above.
	return {}, .Refused, .Auth, false
}

// ---------------------------------------------------------------------------
// The upload.

// "bytes=0-K" of a 308: the K+1 bytes that Gmail holds.
@(private)
range_held :: proc(value: string) -> (int, bool) {
	if !strings.has_prefix(value, "bytes=0-") {return 0, false}
	digits := value[len("bytes=0-"):]
	if len(digits) < 1 || len(digits) > 12 {return 0, false}
	n := 0
	for c in transmute([]u8)digits {
		if c < '0' || c > '9' {return 0, false}
		n = n * 10 + int(c - '0')
	}
	return n + 1, true
}

@(private)
valid_location :: proc(s: string) -> bool {
	if len(s) > MAX_LOCATION || !strings.has_prefix(s, LOCATION_PREFIX) {return false}
	for c in transmute([]u8)s {
		if c < 0x21 || c > 0x7e || c == '#' {return false}
	}
	return true
}

// One second before a question, watching for a cancel.
@(private)
wait_before_ask :: proc(env: ^gmail.Env) {
	for _ in 0 ..< 20 {
		if is_cancelled(env) {return}
		time.sleep(50 * time.Millisecond)
	}
}

// Opens a session and sends the message in one piece, asking after a lost
// answer. resp is the accepted answer, owned by the caller.
@(private)
upload_run :: proc(env: ^gmail.Env, permit: Permit, verb: Verb, url: string, metadata, mime: []u8, sending: bool) -> (resp: transport.Response, st: gmail.Status, unknown: bool) {
	length_text: [20]u8
	opening := [?]Field {
		{"Content-Type", "application/json; charset=UTF-8"},
		{"X-Upload-Content-Type", "message/rfc822"},
		{"X-Upload-Content-Length", fmt.bprintf(length_text[:], "%d", len(mime))},
	}
	// Every request to Gmail for this message, the opening one included.
	budget := Upload_Budget{total = len(mime)}
	answer, o, ost, _ := mutate(env, permit, {verb = verb, url = url, body = metadata, headers = opening[:], sending = sending, upload = true, budget = &budget})
	// Opening a session sends no mail, so nothing here is uncertain.
	if o != .Accepted {
		transport.response_destroy(&answer)
		return {}, ost == .Ok ? .Transport : ost, false
	}
	// Of two addresses neither is the session.
	location, locations := transport.header_counted(&answer, "location")
	if locations != 1 || !valid_location(location) {
		transport.response_destroy(&answer)
		return {}, .Bad_Response, false
	}
	return upload_session(env, permit, &answer, location, mime, sending, &budget, mutate, context.allocator)
}

// How one piece or question of an upload leaves: mutate, or a fixture of it.
@(private)
Piece_Send :: #type proc(env: ^gmail.Env, permit: Permit, c: Call) -> (resp: transport.Response, o: Outcome, st: gmail.Status, unsent: bool)

// The pieces of one open session. opened is the answer that named it, which
// location points into and which is released here.
@(private)
upload_session :: proc(env: ^gmail.Env, permit: Permit, opened: ^transport.Response, location: string, mime: []u8, sending: bool, budget: ^Upload_Budget, send: Piece_Send, allocator: mem.Allocator) -> (resp: transport.Response, st: gmail.Status, unknown: bool) {
	// The address alone continues the upload, so the copy is zeroed when it is
	// released. lifetime: owned here and borrowed by send only while it runs.
	address, kept := secret.make_secret(location, allocator)
	transport.response_destroy(opened)
	if !kept {return {}, .Storage, false}
	defer secret.destroy(&address)

	u := Upload{total = len(mime), requests = 1}
	step := Upload_Step.Send
	last_status := gmail.Status.Transport
	last_unknown := false
	range_text: [64]u8
	for {
		body: []u8
		content_range: string
		#partial switch step {
		case .Send:
			body = mime[u.offset:]
			content_range = fmt.bprintf(range_text[:], "bytes %d-%d/%d", u.offset, u.total - 1, u.total)
		case .Ask:
			content_range = fmt.bprintf(range_text[:], "bytes */%d", u.total)
		case .Refused:
			return {}, last_status, false
		case .Unknown:
			return {}, last_status, true
		}
		// Spent: the upload stops before it waits, renews or sends again.
		if _, fits := budget_admit(budget^, len(body)); !fits {
			return {}, last_status, u.unsure
		}
		if step == .Ask {wait_before_ask(env)}
		if is_cancelled(env) {
			return {}, .Cancelled, u.unsure || last_unknown
		}
		headers := [?]Field{{"Content-Type", "message/rfc822"}, {"Content-Range", content_range}}
		piece, outcome, pst, unsent := send(env, permit, {verb = .Put, url = secret.expose(address), body = body, headers = headers[:], sending = sending, upload = true, budget = budget, mime = len(body)})
		event := Upload_Event{kind = .Refused}
		switch {
		case outcome == .Accepted:
			event.kind = .Done
		case env.http == 308:
			// A 308 that was not read to its end says nothing about what Gmail
			// holds, and neither do two ranges.
			event.kind = .Lost
			if piece.status == 308 {
				value, ranges := transport.header_counted(&piece, "range")
				if ranges == 0 {
					event = {kind = .Incomplete}
				} else if held, ok := range_held(value); ok && ranges == 1 {
					event = {kind = .Incomplete, have = held}
				}
			}
		case unsent:
			// A token or permit that is gone will not come back within this run.
			if pst != .Transport && pst != .Timeout && pst != .Cancelled {
				transport.response_destroy(&piece)
				return {}, pst, u.unsure
			}
			event.kind = .Unsent
		case outcome == .Unknown:
			event.kind = .Lost
		}
		last_unknown = outcome == .Unknown
		next, following := upload_next(u, event)
		u, step = next, following
		// A cancel ends an upload that would go on. A finished one keeps its
		// verdict, so an answer that leaves the mail in doubt is not hidden.
		if cancels, doubt := upload_cancel(u, step, last_unknown); cancels && is_cancelled(env) {
			transport.response_destroy(&piece)
			return {}, .Cancelled, doubt
		}
		// A limit of requests has no answer to report.
		if event.kind == .Refused {
			last_status = pst
		} else {
			last_status = .Transport
		}
		if step == .Accepted {return piece, .Ok, false}
		transport.response_destroy(&piece)
	}
}

// ---------------------------------------------------------------------------
// The run of one command.

@(private)
result_of :: proc(t: Trouble) -> Result {
	return {st = status_of_trouble(t), trouble = t}
}

// The mask of draft get, "id,message(id,threadId,labelIds,snippet,payload(headers))",
// written out as a query so that building the target cannot lose a part of it.
@(private)
DRAFT_GET_QUERY :: "?format=metadata&fields=id%2Cmessage%28id%2CthreadId%2ClabelIds%2Csnippet%2Cpayload%28headers%29%29"

// The parts as one string of one allocation. false, with no string, without
// memory: an address or a body is whole or it is not used.
@(private)
assembled :: proc(parts: []string) -> (string, bool) {
	made, err := strings.concatenate(parts, context.temp_allocator)
	if err != nil {return "", false}
	return made, true
}

// drafts list and draft get.
@(private)
run_read :: proc(env: ^gmail.Env, req: Request, out: ^strings.Builder) -> Result {
	target: string
	if req.op == .Drafts_List {
		tst: gmail.Status
		target, tst = drafts_target(req, context.temp_allocator)
		if tst != .Ok {return {st = tst}}
	} else {
		ok: bool
		if target, ok = assembled({gmail.API_PREFIX, "drafts/", req.id, DRAFT_GET_QUERY}); !ok {return {st = .Storage}}
	}
	body, st := gmail.fetch(env, target, MAX_ANSWER, context.temp_allocator)
	if st != .Ok {return {st = st}}
	return read_answer(env, req, body, out)
}

// The answer of a draft read, whole or not at all. A read changes nothing, so
// its loss is a failure of this machine alone.
@(private)
read_answer :: proc(env: ^gmail.Env, req: Request, body: []u8, out: ^strings.Builder) -> Result {
	data: gmail.Output
	if !gmail.output_init(&data, gmail.answer_allocator(env)) {return {st = .Storage}}
	defer gmail.output_destroy(&data)
	strings.write_string(&data.text, "{\"ok\":true,\"data\":")
	pst := project_drafts(body, req.first, &data.text) if req.op == .Drafts_List else project_draft(body, req.id, &data.text)
	if pst != .Ok {return {st = pst}}
	strings.write_byte(&data.text, '}')
	if !gmail.output_commit(&data, out) {return {st = .Storage}}
	return {st = .Ok}
}

// The parsed object owns the borrowed ID for the duration of this comparison.
@(private)
original_id_matches :: proc(o: json.Object, requested: string) -> bool {
	id, has := gmail.string_field(o, "id")
	return has && gmail.valid_id(id) && id == requested
}

// The original of a reply: its headers. Sets the mail and returns the thread.
@(private)
apply_original_headers :: proc(env: ^gmail.Env, p: ^Prepared, a: mem.Allocator) -> (thread: string, r: Result) {
	target, err := strings.concatenate(
		{
			gmail.API_PREFIX, "messages/", p.req.message,
			"?format=metadata&metadataHeaders=Message-ID&metadataHeaders=References&metadataHeaders=Subject&fields=id%2CthreadId%2Cpayload%28headers%29",
		},
		context.temp_allocator,
	)
	if err != nil {return "", result_of(out_of_memory())}
	// fetch refuses an answer that holds the token, so no header carries it on.
	body, st := gmail.fetch(env, target, MAX_HEADERS, a)
	if st != .Ok {return "", {st = st}}
	_, o, ok := gmail.parse_object(body, MAX_HEADERS, a)
	if !ok || !original_id_matches(o, p.req.message) {return "", {st = .Bad_Response}}
	id, has_thread := gmail.string_field(o, "threadId")
	if !has_thread || !gmail.valid_id(id) {return "", {st = .Bad_Response}}
	values: [3]string // Message-ID, References, Subject
	found: [3]bool
	if payload_value, has := o["payload"]; has {
		payload, is_object := payload_value.(json.Object)
		if !is_object {return "", {st = .Bad_Response}}
		if list_value, has_list := payload["headers"]; has_list {
			list, is_array := list_value.(json.Array)
			if !is_array {return "", {st = .Bad_Response}}
			for item in list {
				h, is_header := item.(json.Object)
				if !is_header {return "", {st = .Bad_Response}}
				name, has_name := gmail.string_field(h, "name")
				value, has_value := gmail.string_field(h, "value")
				if !has_name || !has_value {return "", {st = .Bad_Response}}
				// The first header of a name counts.
				for wanted, i in ([3]string{"Message-ID", "References", "Subject"}) {
					if !found[i] && strings.equal_fold(name, wanted) {
						values[i], found[i] = value, true
					}
				}
			}
		}
	}
	trouble := reply_apply(&p.mail, values[2], values[0], values[1], a)
	if trouble.problem != .None {return "", result_of(trouble)}
	return id, {st = .Ok}
}

// The original of a forward, as Gmail holds it. The answer can be 32 MiB, so
// it is projected while the response holds it: nothing copies it.
@(private)
apply_original_raw :: proc(env: ^gmail.Env, p: ^Prepared, a: mem.Allocator) -> Result {
	target, err := strings.concatenate({gmail.API_PREFIX, "messages/", p.req.message, "?format=raw&fields=id%2Craw"}, context.temp_allocator)
	if err != nil {return result_of(out_of_memory())}
	// lifetime: of this call, which fetch_with does not outlive.
	Original :: struct {
		p:      ^Prepared,
		a:      mem.Allocator,
		result: Result,
	}
	original := Original{p = p, a = a}
	take :: proc(env: ^gmail.Env, data: rawptr, body: []u8) -> gmail.Status {
		o := (^Original)(data)
		o.result = project_original(env, o.p, body, o.a)
		return .Ok
	}
	if st := gmail.fetch_with(env, target, MAX_RAW_ANSWER, &original, take); st != .Ok {return {st = st}}
	return original.result
}

// Puts the forward of the answer body into p.mail, only when all of it passed.
// Only what the mail keeps is made in a; body is borrowed for the call. What a
// refused forward made is zeroed before it is released.
@(private)
project_original :: proc(env: ^gmail.Env, p: ^Prepared, body: []u8, a: mem.Allocator) -> Result {
	raw, r := original_raw(env, p.req.message, body, a)
	if r.st != .Ok {return r}
	work := Scrub{backing = env.scratch.procedure != nil ? env.scratch : context.allocator}
	defer scrub_destroy(&work)
	staged := p.mail
	r = stage_original(env, &staged, raw, p.req.as_attachment, a, scrub_allocator(&work))
	if r.st != .Ok {
		mem.zero_explicit(raw_data(raw), len(raw))
		// A part that differs was made for this forward, in a.
		if raw_data(staged.subject) != raw_data(p.mail.subject) {mem.zero_explicit(raw_data(staged.subject), len(staged.subject))}
		if raw_data(staged.text) != raw_data(p.mail.text) {mem.zero_explicit(raw_data(staged.text), len(staged.text))}
		return r
	}
	p.mail = staged
	return r
}

@(private)
stage_original :: proc(env: ^gmail.Env, staged: ^Mail, raw: []u8, as_attachment: bool, a, work: mem.Allocator) -> Result {
	// The raw mail goes out again, so the token must not be inside it.
	if est := gmail.refuse_echo(env, raw); est != .Ok {return {st = est}}
	trouble := forward_apply(staged, raw, as_attachment, a, work)
	if trouble.problem != .None {return result_of(trouble)}
	// A quote is decoded once more, out of its transfer encoding and encoded
	// words, so the token can appear only here. Nothing was sent since the read.
	if !as_attachment {
		if est := gmail.refuse_echo(env, transmute([]u8)staged.text); est != .Ok {return {st = est}}
	}
	return {st = .Ok}
}

// The decoded mail of the answer, in a. The parsed answer and the key sets of
// its preflight live in an arena of their own and are gone at the return.
@(private)
original_raw :: proc(env: ^gmail.Env, message: string, body: []u8, a: mem.Allocator) -> (raw: []u8, r: Result) {
	scratch: mem.Dynamic_Arena
	backing := env.scratch if env.scratch.procedure != nil else context.allocator
	mem.dynamic_arena_init(&scratch, backing, backing)
	defer mem.dynamic_arena_destroy(&scratch)
	// parse_object records the keys in the temporary allocator, so the caller's
	// is replaced for this scope and keeps nothing of the answer.
	context.temp_allocator = mem.dynamic_arena_allocator(&scratch)
	_, o, ok := gmail.parse_object(body, MAX_RAW_ANSWER, context.temp_allocator)
	if !ok {return nil, result_of({.Original_Raw, ""})}
	if !original_id_matches(o, message) {return nil, {st = .Bad_Response}}
	encoded, has_raw := gmail.string_field(o, "raw")
	if !has_raw {return nil, result_of({.Original_Raw, ""})}
	memory := false
	decoded, fine := decode_base64(encoded, false, a, &memory)
	if !fine {return nil, result_of(memory ? out_of_memory() : Trouble{.Original_Raw, ""})}
	return decoded, {st = .Ok}
}

// Writes the answer of an accepted write, whole or not at all. A failure here
// does not undo the write, so each one says Accepted_Unread. changed is the
// draft that an update named, "" for every other write.
@(private)
finish_write :: proc(env: ^gmail.Env, op: Operation, changed: string, resp: ^transport.Response, out: ^strings.Builder) -> Result {
	unread := Result{st = .Bad_Response, trouble = {.Accepted_Unread, ""}}
	if op == .Draft_Delete {
		if !gmail.write_whole(out, "{\"ok\":true,\"data\":null}") {return unread}
		return {st = .Ok}
	}
	// No request followed the one that was answered, so env.bearer is its token.
	if gmail.refuse_echo(env, resp.body) != .Ok {return unread}
	data: gmail.Output
	if !gmail.output_init(&data, gmail.answer_allocator(env)) {return unread}
	defer gmail.output_destroy(&data)
	strings.write_string(&data.text, "{\"ok\":true,\"data\":")
	if project_change(resp.body, !sends(op), &data.text, changed) != .Ok {return unread}
	strings.write_byte(&data.text, '}')
	if !gmail.output_commit(&data, out) {return unread}
	return {st = .Ok}
}

// A write that carries no message: delete and send draft.
@(private)
plain_write :: proc(env: ^gmail.Env, permit: Permit, op: Operation, call: Call, out: ^strings.Builder, changed := "") -> Result {
	resp, o, st, _ := mutate(env, permit, call)
	defer transport.response_destroy(&resp)
	switch o {
	case .Accepted:
		return finish_write(env, op, changed, &resp, out)
	case .Refused:
		return {st = st}
	case .Unknown:
		return {st = st, unknown = true}
	}
	return {st = st, unknown = true}
}

// Builds the message and writes it, as JSON or through an upload.
@(private)
write_message_call :: proc(env: ^gmail.Env, p: ^Prepared, permit: Permit, thread: string, out: ^strings.Builder) -> Result {
	req := p.req
	random: [16]u8
	crypto.rand_bytes(random[:])
	boundary: [37]u8
	copy(boundary[:], "noko-")
	hex := "0123456789abcdef"
	for c, i in random {
		boundary[5 + 2 * i] = hex[c >> 4]
		boundary[6 + 2 * i] = hex[c & 15]
	}
	mime, trouble := mime_build(&p.mail, string(boundary[:]), context.allocator)
	if trouble.problem != .None {return result_of(trouble)}
	mime_owned := true
	defer if mime_owned {delete(mime, context.allocator)}

	draft := !sends(req.op)
	// An update is answered for the draft that it named; a create gets a new id.
	changed := req.id if req.op == .Draft_Update else ""
	verb := Verb.Post
	// The path is tail and then id, which only an update has.
	tail, id: string
	switch req.op {
	case .Draft_Create, .Draft_Reply, .Draft_Forward:
		tail = "drafts"
	case .Draft_Update:
		verb = .Put
		tail, id = "drafts/", req.id
		when MUTANT == "update_sends" {
			verb = .Post
			tail, id = "drafts/send", ""
		}
	case .Send_Message, .Send_Reply, .Send_Forward:
		tail = "messages/send"
	case .None, .Drafts_List, .Draft_Get, .Draft_Delete, .Send_Draft:
		return {st = .Missing}
	}

	if len(mime) > MAX_JSON_MIME {
		metadata, merr := metadata_build(thread, draft, context.allocator)
		if merr.problem != .None {return result_of(merr)}
		defer delete(metadata, context.allocator)
		url, ok := assembled({UPLOAD_PREFIX, tail, id, "?uploadType=resumable"})
		if !ok {return {st = .Storage}}
		resp, st, unknown := upload_run(env, permit, verb, url, metadata, mime, sends(req.op))
		defer transport.response_destroy(&resp)
		if st != .Ok || unknown {return {st = st, unknown = unknown}}
		return finish_write(env, req.op, changed, &resp, out)
	}
	payload, perr := payload_build(mime, thread, draft, context.allocator)
	if perr.problem != .None {return result_of(perr)}
	defer delete(payload, context.allocator)
	delete(mime, context.allocator)
	mime_owned = false
	url, ok := assembled({PREFIX, tail, id})
	if !ok {return {st = .Storage}}
	headers := [?]Field{{"Content-Type", "application/json; charset=UTF-8"}}
	return plain_write(env, permit, req.op, {verb = verb, url = url, body = payload, headers = headers[:], sending = sends(req.op)}, out, changed)
}

// Runs one prepared command. out receives the JSON line, without its newline,
// only for a success.
execute :: proc(env: ^gmail.Env, p: ^Prepared, permit: Permit, out: ^strings.Builder) -> Result {
	req := p.req
	switch req.op {
	case .Drafts_List, .Draft_Get:
		return run_read(env, req, out)
	case .Draft_Delete:
		url, ok := assembled({PREFIX, "drafts/", req.id})
		if !ok {return {st = .Storage}}
		return plain_write(env, permit, req.op, {verb = .Delete, url = url}, out)
	case .Send_Draft:
		// The id is checked and needs no escape.
		body, ok := assembled({"{\"id\":\"", req.id, "\"}"})
		if !ok {return {st = .Storage}}
		headers := [?]Field{{"Content-Type", "application/json; charset=UTF-8"}}
		return plain_write(env, permit, req.op, {verb = .Post, url = PREFIX + "drafts/send", body = transmute([]u8)body, headers = headers[:], sending = true}, out)
	case .Draft_Create, .Draft_Update, .Draft_Reply, .Draft_Forward, .Send_Message, .Send_Reply, .Send_Forward:
		// Refused before an original is read.
		if sends(req.op) && (!permit.asked || !permit.granted) {return {st = .Denied}}
		if !p.open {return {st = .Invalid}}
		a := virtual.arena_allocator(&p.arena)
		thread := req.thread
		if is_reply(req.op) {
			found, r := apply_original_headers(env, p, a)
			if r.st != .Ok {return r}
			thread = found
		} else if is_forward(req.op) {
			if r := apply_original_raw(env, p, a); r.st != .Ok {return r}
		}
		return write_message_call(env, p, permit, thread, out)
	case .None:
	}
	return {st = .Missing}
}
