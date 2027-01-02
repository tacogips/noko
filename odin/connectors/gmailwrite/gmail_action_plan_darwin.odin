#+build darwin
package connector_gmailwrite

import "core:crypto"
import "core:crypto/sha2"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:strings"
import gmail "../gmail"
import ga "../gmail/spec"
import review "../productivityreview"
import intent "intent"
import registry "../registry"
import transport "../transport"

Saved_Request :: struct {
	operation: ga.ID,
	account: string,
	selection: ga.Selection,
	target: string,
}

Saved_Plan :: struct {
	body, upload: []u8,
	original: review.Digest,
	allocator: mem.Allocator,
}

saved_plan_destroy :: proc(p: ^Saved_Plan) {
	for bytes in ([2][]u8{p.body, p.upload}) {
		if len(bytes) == 0 {continue}
		mem.zero_explicit(raw_data(bytes), len(bytes))
		delete(bytes, p.allocator)
	}
	p^ = {}
}

saved_registry_valid :: proc(id: ga.ID) -> bool {
	row := ga.get(id)
	effect: registry.Effect
	switch row.effect {
	case .Read: effect = .Read
	case .Write: effect = .Write
	case .Delete: effect = .Delete
	case .Send: effect = .Send
	case .Invalid: return false
	}
	f, ok := registry.find(row.registry_family)
	if !ok || f.local || f.any_host || f.configured_host || len(f.hosts) != 1 || f.hosts[0] != MAILBOX_HOST ||
	   len(f.credential_hosts) != 1 || f.credential_hosts[0] != MAILBOX_HOST ||
	   f.credential_header != "Authorization" || f.credential_prefix != "Bearer " {return false}
	for op in f.operations {
		if op.id == row.registry_id {return op.effect == effect && op.scope == row.scope}
	}
	return false
}

@(private)
saved_write_op :: proc(id: ga.ID) -> Operation {
	#partial switch id {
	case .Drafts_List: return .Drafts_List
	case .Draft_Get: return .Draft_Get
	case .Draft_Create_Mail: return .Draft_Create
	case .Draft_Update: return .Draft_Update
	case .Draft_Delete: return .Draft_Delete
	case .Draft_Reply: return .Draft_Reply
	case .Draft_Forward: return .Draft_Forward
	case .Send_Message: return .Send_Message
	case .Send_Reply: return .Send_Reply
	case .Send_Forward: return .Send_Forward
	case .Send_Draft: return .Send_Draft
	}
	return .None
}

@(private)
saved_request :: proc(r: Saved_Request) -> Request {
	v := r.selection.values
	return {
		op = saved_write_op(r.operation), account = r.account, id = v[.Id], message = v[.Message],
		thread = v[.Thread], as_attachment = v[.As_Attachment] == "true", q = v[.Q], after = v[.After],
		has_q = v[.Q] != "",
		first = r.selection.first if r.selection.first != 0 else gmail.DEFAULT_FIRST,
		allow_send = ga.get(r.operation).allowance == .Send,
	}
}

saved_draft_read :: proc(env: ^gmail.Env, r: Saved_Request, out: ^strings.Builder) -> Result {
	if (r.operation != .Drafts_List && r.operation != .Draft_Get) ||
	   !saved_registry_valid(r.operation) || !saved_valid(r) {return {st = .Denied}}
	return run_read(env, saved_request(r), out)
}

@(private)
saved_valid :: proc(r: Saved_Request) -> bool {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	return ga.account_name(r.account) && ga.selection_valid(r.operation, r.selection, a) &&
	       ga.target_matches(r.operation, r.selection, r.target, a)
}

@(private)
saved_mailbox :: proc(r: Saved_Request, p: ^Mailbox_Prepared) -> gmail.Status {
	row := ga.get(r.operation)
	for definition, op in MAILBOX_ROWS {
		if op == .Invalid || definition.registry_id != row.registry_id {continue}
		args: [16]string
		copy(args[:], []string{"mailbox", definition.word, MAILBOX_GRANTS[definition.grant], "--confirm", r.target})
		n := 5
		for opt in ([5]ga.Option{.Id, .Ids, .Add, .Remove, .Label}) {
			value := r.selection.values[opt]
			if value == "" {continue}
			flag, err := strings.concatenate({"--", ga.NAMES[opt]}, context.temp_allocator)
			if err != nil {return .Storage}
			args[n], args[n + 1] = flag, value
			n += 2
		}
		return mailbox_prepare(args[:n], r.account, saved_account, p, context.allocator)
	}
	return .Invalid
}

@(private)
saved_account :: proc "contextless" (s: string) -> bool {
	// mailbox_prepare validates the account synchronously. This is the same
	// alias alphabet as google's pure account_name.
	if len(s) == 0 || len(s) > 64 {return false}
	for c, i in transmute([]u8)s {
		if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || i > 0 && (c == '-' || c == '_')) {return false}
	}
	return true
}

Saved_Wire :: struct {
	method: type_of(transport.Request{}.method),
	url, content_type: string,
}

@(private)
saved_wire :: proc(r: Saved_Request, upload: bool) -> (Saved_Wire, bool) {
	row := ga.get(r.operation)
	if row.id == .Invalid || row.effect == .Read || r.operation == .Send_Draft {return {}, false}
	if row.registry_family == MAILBOX_FAMILY {
		if upload {return {}, false}
		p: Mailbox_Prepared
		defer mailbox_destroy(&p)
		if saved_mailbox(r, &p) != .Ok || !mailbox_registry_ok(&p) {return {}, false}
		url, err := strings.clone(p.plan.url, context.temp_allocator)
		if err != nil {return {}, false}
		method: type_of(transport.Request{}.method)
		switch MAILBOX_ROWS[p.plan.op].verb {
		case .Post: method = .POST
		case .Patch: method = .PATCH
		case .Delete: method = .DELETE
		}
		return {method, url, "application/json" if p.plan.body != "" else ""}, true
	}
	if row.registry_family == "gmail-ingest" {return saved_ingest_wire(r, upload)}
	path, id: string
	method := type_of(transport.Request{}.method).POST
	switch saved_write_op(r.operation) {
	case .Draft_Create, .Draft_Reply, .Draft_Forward: path = "drafts"
	case .Draft_Update, .Draft_Delete:
		path, id = "drafts/", r.selection.values[.Id]
		method = .PUT if r.operation == .Draft_Update else .DELETE
	case .Send_Message, .Send_Reply, .Send_Forward: path = "messages/send"
	case .None, .Drafts_List, .Draft_Get, .Send_Draft: return {}, false
	}
	if method == .DELETE && upload {return {}, false}
	url, ok := assembled({UPLOAD_PREFIX if upload else PREFIX, path, id, "?uploadType=resumable" if upload else ""})
	if !ok {return {}, false}
	return {method, url, "" if method == .DELETE else "application/json; charset=UTF-8"}, true
}

@(private)
saved_ingest_wire :: proc(r: Saved_Request, upload: bool) -> (Saved_Wire, bool) {
	opts := r.selection.values
	resource := "messages/import" if r.operation == .Import_Message else "messages/insert"
	b, err := strings.builder_make(context.temp_allocator)
	if err != nil {return {}, false}
	for opt in ([4]ga.Option{.Internal_Date_Source, .Deleted, .Never_Mark_Spam, .Process_For_Calendar}) {
		if opts[opt] == "" {continue}
		if !gmail.write_whole(&b, "?" if len(b.buf) == 0 else "&", ga.NAMES[opt], "=", opts[opt]) {return {}, false}
	}
	if upload {
		if !gmail.write_whole(&b, "?" if len(b.buf) == 0 else "&", "uploadType=resumable") {return {}, false}
	}
	url, ok := assembled({UPLOAD_PREFIX if upload else PREFIX, resource, strings.to_string(b)})
	if !ok {return {}, false}
	return {.POST, url, "application/json; charset=UTF-8"}, true
}

saved_hash :: proc(bytes: []u8) -> (d: review.Digest) {
	h: sha2.Context_256
	sha2.init_256(&h)
	sha2.update(&h, bytes)
	sha2.final(&h, d[:])
	return
}

saved_request_digest :: proc(r: Saved_Request, original: review.Digest, body, upload: []u8) -> (review.Digest, bool) {
	if !saved_valid(r) || !saved_registry_valid(r.operation) {return {}, false}
	wire, ok := saved_wire(r, len(upload) != 0)
	if !ok || (ga.get(r.operation).reader == "") != (original == {}) {return {}, false}
	if wire.method == .DELETE && (len(body) != 0 || len(upload) != 0) {return {}, false}
	row := ga.get(r.operation)
	if row.registry_family == MAILBOX_FAMILY {
		p: Mailbox_Prepared
		defer mailbox_destroy(&p)
		if saved_mailbox(r, &p) != .Ok || len(upload) != 0 || string(body) != p.plan.body {return {}, false}
	}
	if len(body) > SAVED_MAX_BODY || len(upload) > MAX_MESSAGE {return {}, false}
	observed := original
	body_hash, upload_hash := saved_hash(body), saved_hash(upload)
	numbers := [3]u64be{u64be(wire.method), u64be(len(body)), u64be(len(upload))}
	h: sha2.Context_256
	sha2.init_256(&h)
	for part in ([8]string{"noko-gmail-saved-request-1", row.name, r.account, wire.url, wire.content_type,
	                       transmute(string)observed[:], transmute(string)body_hash[:], transmute(string)upload_hash[:]}) {
		width := len(part)
		frame := u64be(width)
		sha2.update(&h, (cast(^[8]u8)&frame)[:])
		sha2.update(&h, transmute([]u8)part)
	}
	sha2.update(&h, (cast(^[24]u8)&numbers)[:])
	d: review.Digest
	sha2.final(&h, d[:])
	return d, true
}

SAVED_MAX_BODY :: 8 * 1024 * 1024
SAVED_MAX_RAW_INPUT :: (MAX_MESSAGE + 2) / 3 * 4

saved_prepare :: proc(r: Saved_Request, input: []u8, env: ^gmail.Env, summary: ^strings.Builder, allocator: mem.Allocator) -> (Saved_Plan, Result) {
	if !saved_valid(r) || !saved_registry_valid(r.operation) || r.operation == .Send_Draft {
		return {}, {st = .Denied}
	}
	row := ga.get(r.operation)
	if row.effect == .Read {return {}, {st = .Denied}}
	scratch := Scrub{backing = allocator}
	defer scrub_destroy(&scratch)
	a := scrub_allocator(&scratch)
	context.temp_allocator = a
	plan := Saved_Plan{allocator = allocator}
	published := false
	defer if !published {saved_plan_destroy(&plan)}
	if row.registry_family == MAILBOX_FAMILY {
		p: Mailbox_Prepared
		defer mailbox_destroy(&p)
		if len(input) != 0 {return {}, {st = .Invalid}}
		if st := saved_mailbox(r, &p); st != .Ok {return {}, {st = st}}
		if p.plan.body != "" {
			body, err := slice_copy_bytes(p.plan.body, allocator)
			if err != nil {return {}, {st = .Storage}}
			plan.body = body
		}
		if !gmail.write_whole(summary, "{\"target\":") ||
		   !saved_json_string(summary, r.target, a) ||
		   !gmail.write_whole(summary, ",\"body\":", p.plan.body if p.plan.body != "" else "null", "}") {return {}, {st = .Storage}}
	} else if row.registry_family == "gmail-ingest" {
		if st := saved_ingest_prepare(r, input, &plan, summary, a); st != .Ok {return {}, {st = st}}
	} else if r.operation == .Draft_Delete {
		if len(input) != 0 || !gmail.write_whole(summary, "{\"draftId\":\"", r.selection.values[.Id], "\"}") {
			return {}, {st = .Invalid}
		}
	} else {
		if result := saved_prepare_mail(r, input, env, &plan, summary, a); result.st != .Ok {return {}, result}
	}
	if _, ok := saved_request_digest(r, plan.original, plan.body, plan.upload); !ok {return {}, {st = .Invalid}}
	published = true
	return plan, {st = .Ok}
}

@(private)
slice_copy_bytes :: proc(s: string, a: mem.Allocator) -> ([]u8, mem.Allocator_Error) {
	dst, err := make([]u8, len(s), a)
	if err != nil {return nil, err}
	copy(dst, s)
	return dst, nil
}

@(private)
saved_json_string :: proc(out: ^strings.Builder, s: string, a: mem.Allocator) -> bool {
	bytes, err := json.marshal(s, allocator = a)
	return err == nil && gmail.write_whole(out, string(bytes))
}

@(private)
saved_hash_is :: proc(bytes: []u8, expected: string) -> bool {
	digest := saved_hash(bytes)
	hex: [64]u8
	return intent.hex_encode(digest[:], hex[:]) == expected
}

@(private)
saved_prepare_mail :: proc(r: Saved_Request, input: []u8, env: ^gmail.Env, plan: ^Saved_Plan, summary: ^strings.Builder, a: mem.Allocator) -> Result {
	req := saved_request(r)
	if !has_mail(req.op) || len(input) > MAX_MAIL_FILE || !saved_hash_is(input, r.selection.values[.Mail_Hash]) {
		return {st = .Invalid}
	}
	needs_subject := !is_reply(req.op) && !is_forward(req.op)
	mail, trouble := mail_parse(input, needs_subject, a)
	if trouble.problem != .None {return result_of(trouble)}
	thread := req.thread
	trial_mail := mail
	if !needs_subject {trial_mail.subject = ""}
	if _, trial := mime_measure(&trial_mail, "noko-00000000000000000000000000000000"); trial.problem != .None {
		return result_of(trial)
	}
	if !needs_subject {
		if env == nil {return {st = .Denied}}
		body, st := saved_original(env, req, a)
		if st != .Ok {return {st = st}}
		plan.original = saved_hash(body)
		if is_reply(req.op) {
			thread, st = saved_reply(&mail, req.message, body, a)
			if st != .Ok {return {st = st}}
		} else {
			p := Prepared{req = req, mail = mail}
			if result := project_original(env, &p, body, a); result.st != .Ok {return result}
			mail = p.mail
		}
	}
	random: [16]u8
	crypto.rand_bytes(random[:])
	boundary: [37]u8
	copy(boundary[:5], "noko-")
	_ = intent.hex_encode(random[:], boundary[5:])
	mime, problem := mime_build(&mail, string(boundary[:]), a)
	if problem.problem != .None {return result_of(problem)}
	if env != nil && env.bearer != nil && gmail.refuse_echo(env, mime) != .Ok {return {st = .Bad_Response}}
	if !saved_mail_summary(&mail, req, thread, mime, summary, a) {return {st = .Storage}}
	draft := !sends(req.op)
	if len(mime) <= MAX_JSON_MIME {
		plan.body, trouble = payload_build(mime, thread, draft, plan.allocator)
	} else {
		plan.body, trouble = metadata_build(thread, draft, plan.allocator)
		if trouble.problem == .None {
			upload, err := slice_copy_bytes(string(mime), plan.allocator)
			if err != nil {return {st = .Storage}}
			plan.upload = upload
		}
	}
	return result_of(trouble)
}

@(private)
saved_mail_summary :: proc(mail: ^Mail, req: Request, thread: string, mime: []u8, out: ^strings.Builder, a: mem.Allocator) -> bool {
	if !gmail.write_whole(out, "{\"draftId\":\"", req.id, "\",\"originalId\":\"", req.message, "\",\"from\":") || !saved_json_string(out, mail.from, a) {return false}
	for group, i in ([2][]string{mail.to, mail.cc}) {
		if !gmail.write_whole(out, ",\"to\":[" if i == 0 else ",\"cc\":[") {return false}
		for recipient, n in group {
			if (n != 0 && !gmail.write_whole(out, ",")) || !saved_json_string(out, recipient, a) {return false}
		}
		if !gmail.write_whole(out, "]") {return false}
	}
	if !gmail.write_whole(out, ",\"subject\":") || !saved_json_string(out, mail.subject, a) ||
	   !gmail.write_whole(out, ",\"threadId\":\"", thread, "\",\"attachments\":[") {return false}
	for part, i in mail.attachments {
		if (i != 0 && !gmail.write_whole(out, ",")) || !gmail.write_whole(out, "{\"filename\":") ||
		   !saved_json_string(out, part.name, a) {return false}
		d := saved_hash(part.bytes)
		hex: [64]u8
		if !gmail.write_whole(out, ",\"bytes\":", fmt.tprintf("%d", len(part.bytes)), ",\"sha256\":\"", intent.hex_encode(d[:], hex[:]), "\"}") {return false}
	}
	text := saved_hash(transmute([]u8)mail.text)
	d := saved_hash(mime)
	text_hex, mime_hex: [64]u8
	return gmail.write_whole(out, "],\"textBytes\":", fmt.tprintf("%d", len(mail.text)),
		",\"textSha256\":\"", intent.hex_encode(text[:], text_hex[:]), "\",\"mimeBytes\":", fmt.tprintf("%d", len(mime)),
		",\"mimeSha256\":\"", intent.hex_encode(d[:], mime_hex[:]), "\"}")
}

@(private)
saved_original :: proc(env: ^gmail.Env, req: Request, a: mem.Allocator) -> ([]u8, gmail.Status) {
	query := "?format=raw&fields=id%2Craw"
	cap := MAX_RAW_ANSWER
	if is_reply(req.op) {
		query = "?format=metadata&metadataHeaders=Message-ID&metadataHeaders=References&metadataHeaders=Subject&fields=id%2CthreadId%2Cpayload%28headers%29"
		cap = MAX_HEADERS
	}
	target, ok := assembled({gmail.API_PREFIX, "messages/", req.message, query})
	if !ok {return nil, .Storage}
	return gmail.fetch(env, target, cap, a)
}

saved_original_matches :: proc(env: ^gmail.Env, r: Saved_Request, expected: review.Digest) -> gmail.Status {
	if ga.get(r.operation).reader == "" {return .Ok if expected == {} else .Denied}
	if r.operation == .Send_Draft || expected == {} {return .Denied}
	scratch := Scrub{backing = context.allocator}
	defer scrub_destroy(&scratch)
	context.temp_allocator = scrub_allocator(&scratch)
	body, st := saved_original(env, saved_request(r), context.temp_allocator)
	if st != .Ok {return st}
	return .Ok if saved_hash(body) == expected else .Stale
}

@(private)
saved_reply :: proc(m: ^Mail, message: string, body: []u8, a: mem.Allocator) -> (string, gmail.Status) {
	_, o, ok := gmail.parse_object(body, MAX_HEADERS, a)
	if !ok || !original_id_matches(o, message) {return "", .Bad_Response}
	thread, has := gmail.string_field(o, "threadId")
	if !has || !gmail.valid_id(thread) {return "", .Bad_Response}
	payload, object := o["payload"].(json.Object)
	if !object {return "", .Bad_Response}
	headers, array := payload["headers"].(json.Array)
	if !array {return "", .Bad_Response}
	fields: [3]string
	seen: [3]bool
	for item in headers {
		header, is_object := item.(json.Object)
		if !is_object {return "", .Bad_Response}
		key, has_key := gmail.string_field(header, "name")
		value, has_value := gmail.string_field(header, "value")
		if !has_key || !has_value {return "", .Bad_Response}
		for name, i in ([3]string{"Subject", "Message-ID", "References"}) {
			if !strings.equal_fold(name, key) {continue}
			if seen[i] {return "", .Bad_Response}
			seen[i], fields[i] = true, value
		}
	}
	if !seen[1] || !valid_message_id(fields[1]) {return "", .Bad_Response}
	return thread, status_of_trouble(reply_apply(m, fields[0], fields[1], fields[2], a))
}
