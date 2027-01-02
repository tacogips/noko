package webhost

// HTTP representation of the passkey account routes. Bodies are parsed
// strictly here. Every decision and stored change belongs to odin/webauth.

import "core:mem"
import "core:strings"
import lw "../localweb"
import au "../authusers"
import json "../authusers/strictjson"
import wa "../webauth"
import wl "../webauth/local"

// The explicit opt-in. An empty root leaves every auth route unavailable.
Auth_Config :: struct {
	root, origin: string, // borrowed for the whole serve call
}

@(private)
AUTH_SCRATCH_BYTES :: 16 * 1024 * 1024
@(private)
AUTH_COOKIE_BYTES :: 256
@(private)
RELYING_PARTY_NAME :: "Noko"
@(private)
NS_PER_MILLISECOND :: i64(1_000_000)

@(private)
auth_error_body :: proc(b: ^strings.Builder, code: string) {
	strings.write_string(b, `{"error":{"code":`)
	au.write_json_string(b, code)
	strings.write_string(b, `,"message":`)
	au.write_json_string(b, code)
	strings.write_string(b, "}}")
}

@(private)
respond_auth_error :: proc(c: ^Connection, status: int, code: string) {
	buffer: [256]u8
	b := strings.builder_from_bytes(buffer[:])
	auth_error_body(&b, code)
	respond(c, gate_reply(status, strings.to_string(b)))
}

@(private)
write_base64 :: proc(b: ^strings.Builder, data: []u8, allocator: mem.Allocator) -> bool {
	buffer, err := make([]u8, wa.base64url_length(len(data)), allocator)
	if err != nil {return false}
	text, ok := wa.base64url_encode(buffer, data)
	if !ok {return false}
	au.write_json_string(b, text)
	return true
}

@(private)
request_object :: proc(body: []u8, allowed: []string, scratch: mem.Allocator) -> (json.Node, bool) {
	root, ok := json.parse(string(body), scratch)
	if !ok || !json.only(root, allowed) {return {}, false}
	return root, true
}

@(private)
bytes_member :: proc(node: json.Node, key: string, scratch: mem.Allocator) -> ([]u8, bool) {
	text, found := json.text_member(node, key)
	if !found {return nil, false}
	buffer, err := make([]u8, len(text) * 3 / 4 + 1, scratch)
	if err != nil {return nil, false}
	n, ok := wa.base64url_decode(buffer, text)
	if !ok {return nil, false}
	return buffer[:n], true
}

@(private)
Finish_Request :: struct {
	ceremony_id, type, id: string,
	raw_id:                []u8,
	response:              json.Node,
}

// The envelope shared by both finish routes. The browser credential may carry
// only the standard members.
@(private)
finish_request :: proc(body: []u8, response_keys: []string, scratch: mem.Allocator) -> (out: Finish_Request, ok: bool) {
	root := request_object(body, {"ceremonyID", "credential"}, scratch) or_return
	out.ceremony_id = json.text_member(root, "ceremonyID") or_return
	credential := json.member(root, "credential") or_return
	if !json.only(credential, {"id", "rawId", "type", "response", "authenticatorAttachment", "clientExtensionResults", "extensions"}) {
		return {}, false
	}
	out.id = json.text_member(credential, "id") or_return
	out.type = json.text_member(credential, "type") or_return
	out.raw_id = bytes_member(credential, "rawId", scratch) or_return
	out.response = json.member(credential, "response") or_return
	if !json.only(out.response, response_keys) {return {}, false}
	return out, true
}

@(private)
status_route :: proc(service: ^wl.Service, devices: wl.Device_Check, token: string, b: ^strings.Builder, allocator: mem.Allocator) -> wa.Error {
	name := wl.status(service, token, 0, allocator, devices) or_return
	defer delete(name, allocator)
	strings.write_string(b, `{"method":"passkey","origin":`)
	au.write_json_string(b, wl.origin_of(service))
	if name == "" {
		strings.write_string(b, `,"status":"signed-out","user":null}`)
	} else {
		strings.write_string(b, `,"status":"signed-in","user":`)
		au.write_json_string(b, name)
		strings.write_byte(b, '}')
	}
	return .None
}

@(private)
register_options_route :: proc(
	service: ^wl.Service,
	body: []u8,
	b: ^strings.Builder,
	scratch, allocator: mem.Allocator,
) -> wa.Error {
	root, ok := request_object(body, {"invitation"}, scratch)
	if !ok {return .Invalid_Request}
	invitation, found := json.text_member(root, "invitation")
	if !found {return .Invalid_Request}
	options := wl.register_options(service, invitation, 0, allocator) or_return
	defer wl.release_options(&options, allocator)
	invited := options.invited

	excluded := strings.builder_make(scratch)
	descriptors := strings.builder_make(scratch)
	for id, i in invited.credentials {
		if i > 0 {
			strings.write_byte(&excluded, ',')
			strings.write_byte(&descriptors, ',')
		}
		au.write_json_string(&excluded, id)
		strings.write_string(&descriptors, `{"id":`)
		au.write_json_string(&descriptors, id)
		strings.write_string(&descriptors, `,"type":"public-key"}`)
	}

	strings.write_string(b, `{"ceremonyID":`)
	ceremony := options.ceremony_id
	au.write_json_string(b, string(ceremony[:]))
	strings.write_string(b, `,"excludeCredentials":[`)
	strings.write_string(b, strings.to_string(excluded))
	strings.write_string(b, `],"publicKey":{"attestation":"none","authenticatorSelection":{"requireResidentKey":true,"residentKey":"required","userVerification":"required"},"challenge":`)
	challenge := options.challenge
	if !write_base64(b, challenge[:], scratch) {return .Unavailable}
	strings.write_string(b, `,"excludeCredentials":[`)
	strings.write_string(b, strings.to_string(descriptors))
	strings.write_string(b, `],"pubKeyCredParams":[{"alg":`)
	strings.write_int(b, int(au.Key_Algorithm.Es256))
	strings.write_string(b, `,"type":"public-key"},{"alg":`)
	strings.write_int(b, int(au.Key_Algorithm.Ed25519))
	strings.write_string(b, `,"type":"public-key"}],"rp":{"id":`)
	au.write_json_string(b, wa.rp_id_of(wl.origin_of(service)))
	strings.write_string(b, `,"name":`)
	au.write_json_string(b, RELYING_PARTY_NAME)
	strings.write_string(b, `},"timeout":`)
	strings.write_i64(b, service.runtime.policy.ceremony_ttl_ns / NS_PER_MILLISECOND)
	strings.write_string(b, `,"user":{"displayName":`)
	au.write_json_string(b, invited.name)
	strings.write_string(b, `,"id":`)
	user := invited.user
	if !write_base64(b, user[:], scratch) {return .Unavailable}
	strings.write_string(b, `,"name":`)
	au.write_json_string(b, invited.name)
	strings.write_string(b, "}}}")
	return .None
}

@(private)
login_options_route :: proc(service: ^wl.Service, body: []u8, b: ^strings.Builder, scratch: mem.Allocator) -> wa.Error {
	root, ok := request_object(body, {"deviceID"}, scratch)
	if !ok {return .Invalid_Request}
	device, has_device := json.member(root, "deviceID")
	if has_device && device.kind != .Null && device.kind != .String {return .Invalid_Request}
	options := wl.login_options(service, has_device && device.kind == .String) or_return
	strings.write_string(b, `{"ceremonyID":`)
	ceremony := options.ceremony_id
	au.write_json_string(b, string(ceremony[:]))
	strings.write_string(b, `,"publicKey":{"allowCredentials":[],"challenge":`)
	challenge := options.challenge
	if !write_base64(b, challenge[:], scratch) {return .Unavailable}
	strings.write_string(b, `,"rpId":`)
	au.write_json_string(b, wa.rp_id_of(wl.origin_of(service)))
	strings.write_string(b, `,"timeout":`)
	strings.write_i64(b, service.runtime.policy.ceremony_ttl_ns / NS_PER_MILLISECOND)
	strings.write_string(b, `,"userVerification":"required"}}`)
	return .None
}

@(private)
register_finish_route :: proc(
	service: ^wl.Service,
	body: []u8,
	scratch, allocator: mem.Allocator,
) -> (
	issue: wl.Session_Issue,
	err: wa.Error,
) {
	request, ok := finish_request(
		body,
		{"clientDataJSON", "attestationObject", "transports", "publicKey", "publicKeyAlgorithm", "authenticatorData"},
		scratch,
	)
	if !ok {return {}, .Invalid_Request}
	client, has_client := bytes_member(request.response, "clientDataJSON", scratch)
	attestation, has_attestation := bytes_member(request.response, "attestationObject", scratch)
	if !has_client || !has_attestation {return {}, .Invalid_Request}
	input := wa.Registration_Input {
		type               = request.type,
		id                 = request.id,
		raw_id             = request.raw_id,
		client_data_json   = client,
		attestation_object = attestation,
	}
	return wl.register_finish(service, request.ceremony_id, input, scratch, 0, allocator)
}

@(private)
login_finish_route :: proc(
	service: ^wl.Service,
	body: []u8,
	scratch, allocator: mem.Allocator,
) -> (
	issue: wl.Session_Issue,
	err: wa.Error,
) {
	request, ok := finish_request(body, {"clientDataJSON", "authenticatorData", "signature", "userHandle"}, scratch)
	if !ok {return {}, .Invalid_Request}
	client, has_client := bytes_member(request.response, "clientDataJSON", scratch)
	data, has_data := bytes_member(request.response, "authenticatorData", scratch)
	signature, has_signature := bytes_member(request.response, "signature", scratch)
	handle, has_handle := bytes_member(request.response, "userHandle", scratch)
	if !has_client || !has_data || !has_signature || !has_handle {return {}, .Invalid_Request}
	input := wa.Assertion_Input {
		type               = request.type,
		id                 = request.id,
		raw_id             = request.raw_id,
		client_data_json   = client,
		authenticator_data = data,
		signature          = signature,
		user_handle        = handle,
	}
	return wl.login_finish(service, request.ceremony_id, input, scratch, 0, allocator)
}

// One completely framed account request. `set_cookie` borrows cookie_out and is
// empty unless the response issues or clears the session.
@(private)
auth_handle :: proc(
	service: ^wl.Service,
	devices: wl.Device_Check,
	route: lw.Auth_Route,
	token: string,
	body: []u8,
	reply: ^strings.Builder,
	cookie_out: []u8,
	allocator: mem.Allocator,
) -> (
	status: int,
	set_cookie: string,
) {
	// status_route receives only the ordinary allocator.
	buffer, buffer_err := make([]u8, 4096 if route == .Status else AUTH_SCRATCH_BYTES, allocator)
	if buffer_err != nil {
		auth_error_body(reply, wa.auth_error_code(.Unavailable))
		return wa.auth_error_status(.Unavailable), ""
	}
	defer {
		mem.zero_explicit(raw_data(buffer), len(buffer))
		delete(buffer, allocator)
	}
	arena: mem.Arena
	mem.arena_init(&arena, buffer)
	scratch := mem.arena_allocator(&arena)

	err: wa.Error
	issue: wl.Session_Issue
	defer wl.release_session(&issue, allocator)
	cookie_ok := true
	switch route {
	case .Status:
		err = status_route(service, devices, token, reply, allocator)
	case .Register_Options:
		err = register_options_route(service, body, reply, scratch, allocator)
	case .Login_Options:
		err = login_options_route(service, body, reply, scratch)
	case .Register_Finish:
		issue, err = register_finish_route(service, body, scratch, allocator)
	case .Login_Finish:
		issue, err = login_finish_route(service, body, scratch, allocator)
	case .Logout:
		if _, ok := request_object(body, {}, scratch); !ok {
			err = .Invalid_Request
		} else {
			err = wl.logout(service, token)
		}
		if err == .None {
			strings.write_string(reply, `{"status":"signed-out"}`)
			set_cookie, cookie_ok = lw.format_set_cookie(cookie_out, "", wl.origin_of(service), true)
		}
	case .None:
		err = .Unavailable
	}
	if err == .None && (route == .Register_Finish || route == .Login_Finish) {
		strings.write_string(reply, `{"user":`)
		au.write_json_string(reply, issue.name)
		strings.write_byte(reply, '}')
		session := issue.token
		set_cookie, cookie_ok = lw.format_set_cookie(cookie_out, string(session[:]), wl.origin_of(service), false)
		mem.zero_explicit(raw_data(session[:]), len(session))
	}
	if !cookie_ok {err = .Unavailable}
	if err != .None {
		strings.builder_reset(reply)
		auth_error_body(reply, wa.auth_error_code(err))
		return wa.auth_error_status(err), ""
	}
	return 200, set_cookie
}

// Run one admitted account request and stage its reply.
@(private)
auth_reply :: proc(host: ^Host, c: ^Connection) -> bool {
	reply := strings.builder_make(host.allocator)
	defer strings.builder_destroy(&reply)
	cookie: [AUTH_COOKIE_BYTES]u8
	defer mem.zero_explicit(raw_data(cookie[:]), len(cookie))
	token := c.session
	defer mem.zero_explicit(raw_data(token[:]), len(token))
	text := string(token[:]) if c.has_session else ""
	status, set_cookie := auth_handle(host.auth, device_check(host.device), c.auth_route, text, c.body[:], &reply, cookie[:], host.allocator)
	size := strings.builder_len(reply) + len(set_cookie) + RESPONSE_HEAD_MAX
	return stage_reply(c, gate_reply(status, strings.to_string(reply)), size, UNAVAILABLE, host.allocator, set_cookie)
}

// Settle an auth path before any body byte is read. True when finished.
@(private)
admit_auth :: proc(host: ^Host, c: ^Connection, head: ^Head, decision: lw.Auth_Admitted, end: int) -> bool {
	if decision.status != 0 {
		respond_auth_error(c, decision.status, decision.code)
		return true
	}
	announced: u64 = head.length if head.has_length else 0
	c.phase = .Body
	c.auth_route = decision.route
	c.cap = lw.AUTH_BODY_MAX
	c.chunked = head.chunked
	c.remaining = announced
	c.announced = announced
	if token, ok := lw.extract_session_cookie(head.headers[:head.count]); ok {
		copy(c.session[:], token)
		c.has_session = true
	}
	if !reserve_body(c, c.cap if c.chunked else c.remaining, host.allocator) {return true}
	if !send_continue(c, head, end) {return true}
	return consume_body(host, c, c.buf[end:c.used])
}
