package connector_thread

import "core:crypto/hash"
import "core:encoding/base64"
import "core:mem"
import "core:strings"
import "core:time"
import accounts "../socialauth"
import effects "../soceffects"
import secret "../secret"
import spec "spec"
import transport "../transport"

// Borrowed from the protected host channel. No field is read from argv,
// ambient credentials, or a saved definition.
Private_Input :: struct {
	redirect, role: string,
	verifier, code, client_secret, input_token, presented: secret.Secret,
}

Token_Result :: struct {
	access: secret.Secret,
	subject: string,
	expires_in: u64,
}

Token_Sink :: proc(rawptr, Token_Result) -> bool

@(private)
verifier_valid :: proc(s: string) -> bool {
	if len(s) < 43 || len(s) > 128 {return false}
	for b in transmute([]u8)s {
		if !(b >= 'a' && b <= 'z' || b >= 'A' && b <= 'Z' || b >= '0' && b <= '9' ||
		   b == '-' || b == '.' || b == '_' || b == '~') {return false}
	}
	return true
}

authorization_url :: proc(operands: spec.Operands, input: Private_Input, out: []u8) -> (int, bool) {
	v := operands.values
	verifier := secret.expose(input.verifier)
	if !spec.valid(.Auth_Url, operands) || !redirect_valid(input.redirect) || v[.Redirect_Uri] != input.redirect ||
		!verifier_valid(verifier) {return 0, false}
	scopes := ""
	switch input.role {
	case "reader":
		scopes = "threads_basic,threads_profile_discovery,threads_read_replies,threads_manage_insights,threads_keyword_search,threads_manage_mentions,threads_manage_replies,threads_location_tagging"
	case "writer":
		scopes = "threads_basic,threads_content_publish,threads_manage_replies,threads_delete,threads_location_tagging,threads_share_to_instagram"
	case: return 0, false
	}
	digest: [32]u8
	defer mem.zero_explicit(&digest, size_of(digest))
	hash.hash_string_to_buffer(.SHA256, verifier, digest[:])
	challenge: [43]u8
	length, err := base64.encode_into_buf(challenge[:], digest[:], base64.ENC_URL_TABLE, {.No_Padding})
	if err != nil || len(length) != len(challenge) {return 0, false}
	b := Buffer{data = out}
	put(&b, "https://threads.com/oauth/authorize")
	next := u8('?')
	pair(&b, &next, "client_id", v[.Client_Id])
	pair(&b, &next, "redirect_uri", input.redirect)
	pair(&b, &next, "scope", scopes)
	pair(&b, &next, "response_type", "code")
	pair(&b, &next, "state", v[.State])
	pair(&b, &next, "code_challenge", string(challenge[:]))
	pair(&b, &next, "code_challenge_method", "S256")
	put_byte(&b, '\n')
	return (0 if b.failed else b.used), !b.failed
}

@(private)
private_call :: proc(w: ^Work, wire: effects.Wire, client: ^transport.Client, a: mem.Allocator) -> (effects.Response, transport.Failure) {
	wire := wire
	digest, valid := effects.wire_digest(&wire)
	if !valid {return {}, {code = .Invalid_Request}}
	gate := Private_Gate{w, {point = .Before_Send, purpose = .Read, access = w.access,
		http_authority = wire.authority, http_target = wire.target, method = wire.method, wire = digest}}
	w.primary_wire = wire
	if !private_allowed(&gate) {return {}, {code = .Cancelled}}
	if err := transport.client_open(client, {hosts = private_hosts[:], test = w.ctx.test_transport}, a); err != .None {
		return {}, {code = err}
	}
	url: [len("https://") + len(spec.HOST) + spec.WIRE_BYTES]u8
	n := copy(url[:], "https://" + spec.HOST)
	n += copy(url[n:], "/" if wire.sealed_target != nil else wire.target)
	left := time.tick_diff(time.tick_now(), w.ctx.deadline)
	if left <= 0 {return {}, {code = .Timeout}}
	req := transport.Request{
		url = string(url[:n]), method = wire.method, body = wire.body, headers = wire.headers,
		limits = {body = 64 * 1024, total = left, attempts = 1}, cancel = w.ctx.cancel,
		admission = {&gate, private_allowed}, before_send = {&gate, private_allowed},
		foreground_admission = true,
	}
	if wire.sealed_target != nil {return transport.perform_sealed(client, req, wire.sealed_target)}
	return transport.perform(client, req)
}

@(private)
Private_Gate :: struct {work: ^Work, auth: effects.Authorization}

@(private)
private_allowed :: proc(user: rawptr) -> bool {
	gate := (^Private_Gate)(user)
	return work_live(gate.work) && work_authorize(gate.work, gate.auth)
}

// Token results are delivered only to the host's private sink. The sink
// must persist them under the explicitly selected login or return false.
credentials :: proc(host: ^Host, call: spec.Invocation, input: Private_Input, sink: Token_Sink,
                    sink_ctx: rawptr, out: []u8, allocator: mem.Allocator) -> (int, effects.Category) {
	if call.id == .Auth_Url {
		n, ok := authorization_url(call.operands, input, out)
		return n, .Complete if ok else .Invalid
	}
	if call.id != .Token_Debug && call.id != .Token_Refresh && sink == nil {return 0, .Denied}
	w: Work
	defer destroy(&w)
	if !prepare(&w, host, call, allocator) {return 0, .Denied}
	if call.id == .Token_Refresh {
		// This path owns rotation under the shared bound-account lock.
		if !work_live(&w) || !work_authorize(&w, {point = .Read, access = w.access}) {return 0, .Denied}
		result := accounts.refresh(host.accounts, .Threads_Writer, call.account, accounts.binding_snapshot(&w.bindings[0]))
		if result == .Ok {return 0, .Complete}
		return 0, .Unknown if result == .Refresh_Failed || result == .Ambiguous || result == .Conflict else .Denied
	}
	identity := accounts.binding_identity(&w.bindings[0])
	v := call.operands.values
	if v[.Client_Id] != "" && v[.Client_Id] != identity.client {return 0, .Denied}
	buffer: [spec.WIRE_BYTES]u8
	defer mem.zero_explicit(&buffer, size_of(buffer))
	b := Buffer{data = buffer[:]}
	wire := effects.Wire{method = .GET, authority = spec.HOST, target = spec.row(call.id).path}
	next := u8('?')
	lease: accounts.Lease
	defer accounts.lease_destroy(&lease)
	if call.id == .Token_Debug {
		got, status := accounts.lease(host.accounts, &w.bindings[0])
		if status != .Ok {return 0, .Denied}
		lease = got
	}
	if call.id != .Oauth_Exchange {put(&b, wire.target)}
	#partial switch call.id {
	case .Oauth_Exchange:
		client_secret, code, verifier := secret.expose(input.client_secret), secret.expose(input.code), secret.expose(input.verifier)
		if !redirect_valid(input.redirect) || input.redirect != v[.Redirect_Uri] || client_secret == "" ||
		   code == "" || !verifier_valid(verifier) {return 0, .Invalid}
		next = 0
		pair(&b, &next, "client_id", identity.client)
		pair(&b, &next, "client_secret", client_secret)
		pair(&b, &next, "redirect_uri", input.redirect)
		pair(&b, &next, "code", code)
		pair(&b, &next, "code_verifier", verifier)
		pair(&b, &next, "grant_type", "authorization_code")
		wire.method, wire.headers, wire.body = .POST, content_type[:], buffer[:b.used]
	case .Token_Long_Lived:
		if input.client_secret == nil || input.input_token == nil {return 0, .Invalid}
		pair(&b, &next, "grant_type", "th_exchange_token")
		pair(&b, &next, "client_secret", secret.expose(input.client_secret))
		pair(&b, &next, "access_token", secret.expose(input.input_token))
	case .App_Token:
		if input.client_secret == nil {return 0, .Invalid}
		pair(&b, &next, "grant_type", "client_credentials")
		pair(&b, &next, "client_id", identity.client)
		pair(&b, &next, "client_secret", secret.expose(input.client_secret))
	case .Token_Debug:
		if input.input_token == nil {return 0, .Invalid}
		wire.target = "/v1.0/debug_token"
		b.used = 0
		put(&b, wire.target)
		pair(&b, &next, "input_token", secret.expose(input.input_token))
		pair(&b, &next, "access_token", secret.expose(accounts.lease_secret(&lease)))
	case: return 0, .Invalid
	}
	if b.failed {return 0, .Invalid}
	if wire.method == .GET {
		signed_target, valid := secret.make_secret(string(buffer[:b.used]), allocator)
		if !valid {return 0, .Invalid}
		wire.sealed_target = signed_target
	}
	defer secret.destroy(&wire.sealed_target)
	client: transport.Client
	defer transport.client_close(&client)
	reply, failure := private_call(&w, wire, &client, allocator)
	defer transport.response_destroy(&reply)
	if failure.code != .None || reply.status != 200 {
		return 0, .Unsent if failure.delivery == .Not_Sent else .Unknown
	}
	scratch, err := make([]u8, 512*1024, allocator)
	if err != nil {return 0, .Unknown}
	defer delete(scratch, allocator)
	defer mem.zero_explicit(raw_data(scratch), len(scratch))
	arena: mem.Arena
	mem.arena_init(&arena, scratch)
	root, parsed := decode_object(&reply, mem.arena_allocator(&arena))
	if !parsed || !work_authorize(&w, {point = .Publish, access = w.access}) {return 0, .Unknown}
	if call.id == .Token_Debug {
		data, ok := effects.json_member(root, "data")
		if !ok || data.kind != .Object {return 0, .Unknown}
		projected := Buffer{data = out}
		if !project_entry(&projected, data, "app_id,type,expires_at,data_access_expires_at,is_valid,scopes", secret.expose(input.input_token)) {
			return 0, .Unknown
		}
		put_byte(&projected, '\n')
		return (0 if projected.failed else projected.used), (.Unknown if projected.failed else .Complete)
	}
	access, copied := secret.make_secret(member_text(root, "access_token"), allocator)
	if !copied {return 0, .Unknown}
	defer secret.destroy(&access)
	subject, _ := effects.json_member(root, "user_id")
	expires, _ := effects.json_member(root, "expires_in")
	seconds: u64
	if expires.kind != .Null {
		valid_seconds: bool
		seconds, valid_seconds = spec.decimal(expires.text, u64(max(i64)))
		if expires.kind != .Number || !valid_seconds || seconds == 0 {return 0, .Unknown}
	}
	if provided := provider_id(subject); provided != "" && provided != identity.subject {return 0, .Unknown}
	if !sink(sink_ctx, {access, provider_id(subject), seconds}) {return 0, .Unknown}
	return 0, .Complete
}

webhook :: proc(call: spec.Invocation, body: []u8, key, presented: secret.Secret,
                untrusted: bool, output: []u8, allocator: mem.Allocator) -> (int, bool) {
	if call.id == .Webhook_Verify && !untrusted && spec.valid(call.id, call.operands) {
		challenge, ok := effects.webhook_challenge(call.operands.values[.Mode], call.operands.values[.Challenge], key, presented)
		if !ok || len(challenge) > len(output) {return 0, false}
		return copy(output, challenge), true
	}
	if call.id != .Webhook_Parse || len(body) > spec.WEBHOOK_BYTES ||
		(!untrusted && (!spec.valid(call.id, call.operands) ||
			!effects.verify_webhook_body(body, call.operands.values[.Signature], key))) {return 0, false}
	if effects.preflight_json(string(body), effects.json_bounds(spec.WEBHOOK_BYTES), allocator) != .Valid {
		return 0, false
	}
	if untrusted {
		message :: "untrusted local inspection; payload is valid JSON\n"
		if len(output) < len(message) {return 0, false}
		return copy(output, message), true
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator, allocator)
	defer mem.dynamic_arena_destroy(&arena)
	root, parsed := effects.decode_json(string(body), effects.json_bounds(spec.WEBHOOK_BYTES), mem.dynamic_arena_allocator(&arena))
	if parsed != .Valid || root.kind != .Object {return 0, false}
	entries, has_entries := effects.json_member(root, "entry")
	if !has_entries || entries.kind != .Array {return 0, false}
	b := Buffer{data = output}
	render_selected(&b, root, "", secret.expose(key), false)
	put_byte(&b, '\n')
	return (0 if b.failed else b.used), !b.failed
}

@(private, rodata)
private_hosts := [1]string{spec.HOST}

redirect_valid :: proc(uri: string) -> bool {
	if len(uri) > 4096 || strings.contains(uri, "#") || strings.contains(uri, "\\") {return false}
	origin := ""
	if strings.has_prefix(uri, "https://") {
		origin = "https://"
	} else if strings.has_prefix(uri, "http://127.0.0.1:") || strings.has_prefix(uri, "http://[::1]:") {
		origin = "http://"
	} else {return false}
	authority, suffix, found := spec.split_once(uri[len(origin):], "/")
	if !found || authority == "" || suffix == "" || strings.contains(authority, "@") ||
		strings.contains(authority, "?") {return false}
	for byte in transmute([]u8)uri {
		if byte <= 32 || byte >= 127 {return false}
	}
	return true
}
