package connector_thread

import "core:mem"
import "core:time"
import auth "../auth"
import effects "../soceffects"
import secret "../secret"
import accounts "../socialauth"
import spec "spec"
import transport "../transport"

// Constructed only by an account-management host. App access borrows a
// separately approved token-debug alias on the same client. Its gate is
// nonrecursive because refresh runs while the selected account is locked.
Provider_Context :: struct {
	gate: accounts.Gate,
	app: secret.Secret,
	client: string,
	hook_body: []u8,
	hook_signature: string,
	opener: ^Provider_Opener,
	verified_expiry: i64,
}

// Trusted initializer for the supplied hosts and allocator. It only opens the
// client in place. The caller closes it even on failure and keeps the binding
// and its borrowed options alive through close.
Provider_Opener :: struct {
	ctx: rawptr,
	open: proc(ctx: rawptr, client: ^transport.Client, hosts: []string,
	           allocator: mem.Allocator) -> transport.Code,
}

@(private)
provider_client_open :: proc(opener: ^Provider_Opener, client: ^transport.Client,
                             allocator: mem.Allocator) -> transport.Code {
	hosts := private_hosts[:]
	if opener == nil {
		return transport.client_open(client, {hosts = hosts}, allocator)
	}
	if opener.open == nil || opener.ctx == nil {return .Invalid_Request}
	return opener.open(opener.ctx, client, hosts, allocator)
}

@(private)
provider_active :: proc(user: rawptr) -> bool {
	p := (^Provider_Context)(user)
	return p.gate.active != nil && p.gate.active(p.gate.ctx) &&
	       time.tick_diff(time.tick_now(), p.gate.deadline) > 0
}

@(private)
provider_get :: proc(p: ^Provider_Context, client: ^transport.Client, target, value: string) -> (effects.Response, transport.Failure) {
	if !provider_active(p) {return {}, {code = .Cancelled}}
	sealed, ok := secret.make_secret(value)
	if !ok || !transport.signed_origin_form(value) {
		secret.destroy(&sealed)
		return {}, {code = .Invalid_Request}
	}
	defer secret.destroy(&sealed)
	if !starts_with_path(value, target) {return {}, {code = .Invalid_Request}}
	if err := provider_client_open(p.opener, client, context.allocator); err != .None {
		return {}, {code = err}
	}
	left := time.tick_diff(time.tick_now(), p.gate.deadline)
	if left <= 0 {return {}, {code = .Timeout}}
	gate := transport.Live_Admission{p, provider_active}
	return transport.perform_sealed(client, {
		url = "https://" + spec.HOST + "/", method = .GET,
		limits = {body = 64 * 1024, total = left, attempts = 1},
		admission = gate, before_send = gate, foreground_admission = true,
	}, sealed)
}

@(private)
starts_with_path :: proc(value, path: string) -> bool {
	return len(value) > len(path) && value[:len(path)] == path && value[len(path)] == '?'
}

provider_verify :: proc(user: rawptr, expected: accounts.Identity, kind: accounts.Credential_Kind,
                        value: secret.Secret, expires_at: i64) -> bool {
	if user == nil || expected.issuer != "https://" + spec.HOST || value == nil {return false}
	p := (^Provider_Context)(user)
	if !provider_active(p) {return false}
	if kind == .Webhook_Secret {
		return expected.scopes == "" && effects.verify_webhook_body(p.hook_body, p.hook_signature, value)
	}
	if kind != .Bearer && kind != .Application {return false}
	app := value if kind == .Application else p.app
	if app == nil || (kind == .Bearer && expected.client != p.client) {return false}
	data: [spec.WIRE_BYTES]u8
	defer mem.zero_explicit(&data, size_of(data))
	b := Buffer{data = data[:]}
	path :: "/v1.0/debug_token"
	put(&b, path)
	next := u8('?')
	pair(&b, &next, "input_token", secret.expose(value))
	pair(&b, &next, "access_token", secret.expose(app))
	if b.failed {return false}
	client: transport.Client
	defer transport.client_close(&client)
	reply, failure := provider_get(p, &client, path, string(data[:b.used]))
	defer transport.response_destroy(&reply)
	if failure.code != .None || reply.status != 200 {return false}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	root, valid := decode_object(&reply, mem.dynamic_arena_allocator(&arena))
	if !valid {return false}
	info, present := effects.json_member(root, "data")
	if !present || info.kind != .Object {return false}
	active, _ := effects.json_member(info, "is_valid")
	client_id, _ := effects.json_member(info, "app_id")
	if active.kind != .Bool || !active.flag || provider_id(client_id) != expected.client {return false}
	if kind == .Application {
		return expected.subject == expected.client && member_text(info, "type") == "APP" && expires_at == 0
	}
	subject, _ := effects.json_member(info, "user_id")
	expiry, _ := effects.json_member(info, "expires_at")
	seconds, exact := spec.decimal(expiry.text, u64(max(i64)))
	scopes, have_scopes := effects.json_member(info, "scopes")
	if provider_id(subject) != expected.subject || expiry.kind != .Number || !exact ||
		(expires_at >= 0 && i64(seconds) != expires_at) || !have_scopes || scopes.kind != .Array {return false}
	rest := expected.scopes
	count := 0
	for rest != "" {
		scope, tail, _ := spec.split_once(rest, " ")
		found := false
		for item in scopes.items {
			if item.kind == .String && item.text == scope {found = true; break}
		}
		if !found {return false}
		rest = tail
		count += 1
	}
	if len(scopes.items) != count || !provider_active(p) {return false}
	p.verified_expiry = i64(seconds)
	return true
}

// Used by the private token sink before saving an exchanged credential, whose
// response may omit expiry. The proof comes from the pinned debug endpoint.
verified_expiry :: proc(p: ^Provider_Context, identity: accounts.Identity, value: secret.Secret) -> (i64, bool) {
	if p == nil {return 0, false}
	p.verified_expiry = 0
	if !provider_verify(p, identity, .Bearer, value, -1) {return 0, false}
	return p.verified_expiry, p.verified_expiry > time.time_to_unix(time.now())
}

provider_refresh :: proc(user: rawptr, grant: ^auth.Grant, result: ^auth.Refreshed) -> auth.Refresh_Result {
	if user == nil || grant == nil || result == nil || grant.access == nil {return .Failed}
	p := (^Provider_Context)(user)
	if p.app == nil || p.client != grant.client_id {return .Failed}
	data: [spec.WIRE_BYTES]u8
	defer mem.zero_explicit(&data, size_of(data))
	b := Buffer{data = data[:]}
	path :: "/refresh_access_token"
	put(&b, path)
	next := u8('?')
	pair(&b, &next, "grant_type", "th_refresh_token")
	pair(&b, &next, "access_token", secret.expose(grant.access))
	if b.failed {return .Failed}
	client: transport.Client
	defer transport.client_close(&client)
	reply, failure := provider_get(p, &client, path, string(data[:b.used]))
	defer transport.response_destroy(&reply)
	if failure.code != .None {
		return .Failed if failure.delivery == .Not_Sent else .Rejected
	}
	switch reply.status {
	case 401: return .Rejected
	case 200:
	case: return .Failed
	}
	// This scratch owns decoded token bytes and is wiped even on invalid JSON.
	scratch, alloc_err := make([]u8, 512 * 1024)
	if alloc_err != nil {return .Rejected}
	defer delete(scratch)
	defer mem.zero_explicit(raw_data(scratch), len(scratch))
	arena: mem.Arena
	mem.arena_init(&arena, scratch)
	root, valid := decode_object(&reply, mem.arena_allocator(&arena))
	if !valid {return .Rejected}
	expiry, _ := effects.json_member(root, "expires_in")
	now := time.time_to_unix(time.now())
	seconds, exact := spec.decimal(expiry.text, u64(max(i64)))
	if expiry.kind != .Number || !exact || seconds == 0 || now <= 0 || seconds > u64(max(i64)-now) {
		return .Rejected
	}
	access, copied := secret.make_secret(member_text(root, "access_token"))
	if !copied {return .Rejected}
	result^ = {access = access, expires_at = now + i64(seconds)}
	return .Ok
}
