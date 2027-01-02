package wrike

import "core:crypto"
import "core:crypto/hash"
import "core:encoding/base64"
import "core:encoding/json"
import "core:mem"
import "core:net"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import auth "../auth"
import secret "../secret"
import transport "../transport"
import "spec"
import "wire"

OAuth_Config :: struct {host, client, client_secret: string, callback_port: u16}
Login_Request :: struct {
	policy: ^Policy,
	oauth: OAuth_Config,
	token, token_record: string,
	open_url: proc(rawptr, string) -> bool,
	open_ctx: rawptr,
}

Login_Result :: enum u8 {Invalid, Ok, Denied, Callback, Exchange, Conflict, Store, Stopped}

login :: proc(env: ^Env, r: Login_Request) -> (u64, Login_Result) {
	if !active(env) || r.policy == nil || r.policy.owner != env.owner {return 0, .Invalid}
	p := r.policy
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	context.temp_allocator = a
	// The public policy value may have been assembled directly by a consumer.
	approved, decoded := decode_policy(p.canonical, env.owner, a)
	if !decoded || approved.canonical != p.canonical {return 0, .Invalid}
	p = &approved
	seen, status := auth.inspect(env.store, spec.FAMILY, p.account, include_policy = true)
	defer auth.summary_destroy(&seen)
	if status != .Absent && status != .Ok {return 0, .Store}
	observed := auth.Observed{}
	if status == .Ok {
		old, same_family := binding_from(p.account, p.host, seen, env.owner, a)
		if !same_family || old.policy.kind != p.kind || old.policy.role != p.role ||
		   old.policy.subject != p.subject || old.policy.client != p.client {return 0, .Conflict}
		observed = {seen.state, seen.generation, seen.login}
	}

	g := auth.Grant{subject = p.subject, scopes = p.scope, client_id = p.client, policy = p.canonical}
	defer secret.destroy(&g.access)
	defer secret.destroy(&g.refresh_key)
	defer secret.destroy(&g.client_private)
	if p.kind == .Token {
		if (r.token == "") == (r.token_record == "") {return 0, .Invalid}
		if r.token_record != "" {
			if !token_facts(r.token_record, p, unix_now(env), false, &g) {return 0, .Invalid}
		} else {
			if !secret.visible(r.token) {return 0, .Invalid}
			access, made := secret.make_secret(r.token)
			if !made {return 0, .Invalid}
			g.access = access
		}
	} else {
		if r.oauth.host != p.host || r.oauth.client != p.client || r.open_url == nil ||
		   r.token != "" || r.token_record != "" ||
		   len(r.oauth.client_secret) > secret.MAX_BYTES || !secret.visible(r.oauth.client_secret) {
			return 0, .Invalid
		}
		if r.oauth.client_secret != "" {
			value, made := secret.make_secret(r.oauth.client_secret)
			if !made {return 0, .Invalid}
			g.client_private = value
		}
		if result := authorize(env, r, &g); result != .Ok {return 0, result}
	}
	if !active(env) {return 0, .Stopped}
	generation, stored := auth.put(env.store, spec.FAMILY, p.account, g, observed = observed)
	if stored == .Conflict {return 0, .Conflict}
	if stored != .Ok {return 0, .Store}
	return generation, .Ok
}

@(private)
token_facts :: proc(raw: string, p: ^Policy, now: i64, refreshing: bool, grant: ^auth.Grant) -> bool {
	if len(raw) > spec.MAX_TOKEN_RECORD {return false}
	scratch, allocated := make([]u8, max(4096, 16 * len(raw)))
	if allocated != nil {return false}
	defer {
		mem.zero_explicit(raw_data(scratch), len(scratch))
		delete(scratch)
	}
	arena: mem.Arena
	mem.arena_init(&arena, scratch)
	value, ok := wire.parse(raw, spec.MAX_TOKEN_RECORD, mem.arena_allocator(&arena))
	obj, object := value.(json.Object)
	if !ok || !object || wire.member(obj, "host") != p.host ||
	   wire.member(obj, "account_id") != p.subject || wire.member(obj, "scope") != p.scope {
		return false
	}
	if _, present := obj["token_type"]; present && wire.member(obj, "token_type") != "Bearer" && wire.member(obj, "token_type") != "bearer" {
		return false
	}
	if _, present := obj["client_id"]; present && wire.member(obj, "client_id") != p.client {return false}
	access := wire.member(obj, "access_token")
	refresh := wire.member(obj, "refresh_token")
	expires: i64
	if lifetime_value, found := obj["expires_in"]; found {
		lifetime, integer := lifetime_value.(json.Integer)
		if !integer || lifetime <= 0 || lifetime > 31_536_000 || now < 0 || now > max(i64) - i64(lifetime) {
			return false
		}
		expires = now + i64(lifetime)
	}
	if !secret.visible(access) || !secret.visible(refresh) ||
	   p.kind == .OAuth && (expires == 0 || !refreshing && refresh == "") ||
	   p.kind == .Token && (refresh != "" || expires != 0) {return false}
	token, made := secret.make_secret(access)
	if !made {return false}
	key: secret.Secret
	if refresh != "" {
		key, made = secret.make_secret(refresh)
		if !made {secret.destroy(&token); return false}
	}
	grant.access, grant.refresh_key, grant.expires_at = token, key, expires
	return true
}

@(private)
wait_input :: proc(env: ^Env, fd: posix.FD, until: time.Tick) -> bool {
	for active(env) && time.tick_diff(time.tick_now(), until) > 0 {
		poll := [1]posix.pollfd{{fd = fd, events = {.IN}}}
		n := posix.poll(raw_data(poll[:]), 1, 50)
		if n > 0 {return .IN in poll[0].revents}
		if n < 0 && posix.errno() != .EINTR {return false}
	}
	return false
}

@(private)
url_decode :: proc(s: string, into: []u8) -> (string, bool) {
	if len(s) > len(into) {return "", false}
	at, n := 0, 0
	for at < len(s) {
		c := s[at]
		at += 1
		if c == '%' {
			if at + 2 > len(s) {return "", false}
			v, ok := strconv.parse_uint(s[at:at+2], 16)
			if !ok || v > 255 {return "", false}
			c, at = u8(v), at + 2
		} else if c == '+' {c = ' '}
		if c < 32 || c > 126 {return "", false}
		into[n] = c
		n += 1
	}
	return string(into[:n]), true
}

@(private)
callback :: proc(head, want: string, code: []u8) -> (string, Login_Result) {
	line, split, _ := strings.partition(head, "\r\n")
	if split == "" || !strings.has_prefix(line, "GET /callback?") {return "", .Callback}
	query, space, version := strings.partition(line[len("GET /callback?"):], " ")
	if space == "" || version != "HTTP/1.1" && version != "HTTP/1.0" ||
	   strings.index_byte(query, '#') >= 0 {return "", .Callback}
	got_state, got_code, got_error := false, false, false
	denied := false
	result := ""
	for query != "" {
		pair, _, rest := strings.partition(query, "&")
		query = rest
		key, eq, data := strings.partition(pair, "=")
		key_buf, data_buf: [8192]u8
		decoded, ok := url_decode(key, key_buf[:])
		v, valid := url_decode(data, data_buf[:])
		if !ok || !valid || eq == "" {return "", .Callback}
		switch decoded {
		case "state":
			if got_state || len(v) != len(want) ||
			   crypto.compare_constant_time(transmute([]u8)v, transmute([]u8)want) != 1 {return "", .Callback}
			got_state = true
		case "code":
			if got_code || v == "" || len(v) > len(code) || !secret.visible(v) {return "", .Callback}
			got_code = true
			result = string(code[:copy(code, v)])
		case "error":
			if got_error {return "", .Callback}
			got_error, denied = true, v == "access_denied"
		}
	}
	if !got_state || got_code == got_error {return "", .Callback}
	if got_code {return result, .Ok}
	return "", .Denied if denied else .Callback
}

@(private)
form_post :: proc(env: ^Env, host: string, form: ^wire.Buffer, allowed: type_of(transport.Request{}.admission)) ->
	(transport.Response, transport.Failure) {
	bad := transport.Failure{code = .Invalid_Request}
	if form.failed || allowed.allowed == nil || !allowed.allowed(allowed.ctx) || !spec.host_valid(host) {return {}, bad}
	url, err := strings.concatenate({"https://", host, "/oauth2/token"}, context.temp_allocator)
	if err != nil {return {}, bad}
	hosts := [1]string{host}
	client: transport.Client
	if transport.client_open(&client, {hosts = hosts[:], test = env.test}) != .None {return {}, bad}
	// The response allocator refers into the Client, so detach the bounded
	// body before closing it. Header values are not used on this endpoint.
	defer transport.client_close(&client)
	r, f := transport.perform(&client, {
		url = url, method = .POST, body = form.data[:],
		headers = {{"Content-Type", "application/x-www-form-urlencoded"}},
		cancel = env.cancel, admission = allowed,
		limits = {body = spec.MAX_TOKEN_RECORD, total = time.tick_diff(time.tick_now(), env.deadline), attempts = 1},
	})
	defer transport.response_destroy(&r)
	if f.code != .None {return {}, f}
	body, alloc := make([]u8, len(r.body), context.temp_allocator)
	if alloc != nil {return {}, bad}
	copy(body, r.body)
	return {body = body, status = r.status}, f
}

@(private)
authorize :: proc(env: ^Env, r: Login_Request, g: ^auth.Grant) -> Login_Result {
	verifier_seed, state_seed, challenge_seed: [32]u8
	crypto.rand_bytes(verifier_seed[:])
	crypto.rand_bytes(state_seed[:])
	defer mem.zero_explicit(&verifier_seed, size_of(verifier_seed))
	a := context.temp_allocator
	verifier, ve := base64.encode(verifier_seed[:], base64.ENC_URL_TABLE, a, {.No_Padding})
	state, se := base64.encode(state_seed[:], base64.ENC_URL_TABLE, a, {.No_Padding})
	if ve != nil || se != nil || verifier_seed == {} || state_seed == {} {return .Invalid}
	defer mem.zero_explicit(raw_data(verifier), len(verifier))
	hash.hash_string_to_buffer(.SHA256, verifier, challenge_seed[:])
	challenge, ce := base64.encode(challenge_seed[:], base64.ENC_URL_TABLE, a, {.No_Padding})
	if ce != nil {return .Invalid}
	listener, le := net.listen_tcp({address = net.IP4_Loopback, port = int(r.oauth.callback_port)}, 1)
	if le != nil {return .Callback}
	listening := true
	defer if listening {posix.close(posix.FD(listener))}
	bound, be := net.bound_endpoint(listener)
	if be != nil || net.set_blocking(listener, false) != nil ||
	   posix.fcntl(posix.FD(listener), .SETFD, i32(posix.FD_CLOEXEC)) < 0 {return .Callback}
	port: [10]u8
	redirect, re := strings.concatenate({"http://127.0.0.1:", strconv.write_uint(port[:], u64(bound.port), 10), "/callback"}, a)
	if re != nil {return .Invalid}
	query := wire.Buffer{}
	query.data.allocator = a
	wire.pair(&query, "client_id", r.oauth.client)
	wire.pair(&query, "response_type", "code")
	wire.pair(&query, "redirect_uri", redirect)
	wire.pair(&query, "state", state)
	wire.pair(&query, "code_challenge", challenge)
	wire.pair(&query, "code_challenge_method", "S256")
	wire.pair(&query, "scope", g.scopes)
	url, ue := strings.concatenate({"https://", r.oauth.host, "/oauth2/authorize/v4?", string(query.data[:])}, a)
	if query.failed || ue != nil || !r.open_url(r.open_ctx, url) {return .Callback}
	if !wait_input(env, posix.FD(listener), time.tick_add(time.tick_now(), 120 * time.Second)) {return .Callback}
	peer, _, pe := net.accept_tcp(listener)
	if pe != nil {return .Callback}
	defer posix.close(posix.FD(peer))
	closed := posix.close(posix.FD(listener))
	listening = false
	if closed != .OK || net.set_blocking(peer, false) != nil ||
	   posix.fcntl(posix.FD(peer), .SETFD, i32(posix.FD_CLOEXEC)) < 0 {return .Callback}
	head, code_buf: [8192]u8
	defer mem.zero_explicit(&head, size_of(head))
	defer mem.zero_explicit(&code_buf, size_of(code_buf))
	until := time.tick_add(time.tick_now(), 10 * time.Second)
	used := 0
	for used < len(head) && wait_input(env, posix.FD(peer), until) {
		n := posix.recv(posix.FD(peer), raw_data(head[used:]), uint(len(head) - used), {})
		if n < 0 && (posix.errno() == .EINTR || posix.errno() == .EAGAIN) {continue}
		if n <= 0 {return .Callback}
		used += int(n)
		if strings.index(string(head[:used]), "\r\n\r\n") < 0 {continue}
		code, result := callback(string(head[:used]), state, code_buf[:])
		reply := "HTTP/1.1 400 Bad Request\r\nCache-Control: no-store\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
		if result == .Ok {reply = "HTTP/1.1 200 OK\r\nCache-Control: no-store\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"}
		_ = posix.send(posix.FD(peer), raw_data(reply), uint(len(reply)), {.NOSIGNAL})
		if result != .Ok {return result}
		form: wire.Buffer
		form.data.allocator = a
		if reserve(&form.data, 6 * secret.MAX_BYTES) != nil {return .Exchange}
		defer if len(form.data) != 0 {mem.zero_explicit(raw_data(form.data), len(form.data))}
		wire.pair(&form, "grant_type", "authorization_code")
		wire.pair(&form, "client_id", r.oauth.client)
		wire.pair(&form, "code", code)
		wire.pair(&form, "redirect_uri", redirect)
		wire.pair(&form, "code_verifier", verifier)
		if r.oauth.client_secret != "" {wire.pair(&form, "client_secret", r.oauth.client_secret)}
		response, fault := form_post(env, r.oauth.host, &form, {env, oauth_active})
		defer if len(response.body) != 0 {mem.zero_explicit(raw_data(response.body), len(response.body))}
		p := Policy{host = r.oauth.host, scope = g.scopes, subject = g.subject, client = g.client_id, kind = .OAuth}
		if fault.code != .None || response.status != 200 ||
		   !active(env) || !token_facts(string(response.body), &p, unix_now(env), false, g) {return .Exchange}
		return .Ok
	}
	return .Callback
}

@(private)
oauth_active :: proc(ctx: rawptr) -> bool {return active((^Env)(ctx))}

@(private)
Refresh_Context :: struct {env: ^Env, binding: ^Binding}

@(private)
refresh_active :: proc(ctx: rawptr) -> bool {
	r := (^Refresh_Context)(ctx)
	return locked_active(r.env)
}

@(private)
refresh_now :: proc(ctx: rawptr) -> i64 {return unix_now((^Refresh_Context)(ctx).env)}

@(private)
refresh_stopped :: proc(ctx: rawptr) -> bool {return !refresh_active(ctx)}

@(private)
refresh_allows :: proc(ctx: rawptr, scopes: string) -> bool {
	r := (^Refresh_Context)(ctx)
	return scopes == r.binding.policy.scope && spec.scope_allowed(r.binding.policy.role, scopes)
}

@(private)
refresh_token :: proc(ctx: rawptr, old: ^auth.Grant, out: ^auth.Refreshed) -> auth.Refresh_Result {
	r := (^Refresh_Context)(ctx)
	p := &r.binding.policy
	if !refresh_active(ctx) {return .Cancelled}
	if p.kind != .OAuth || old.client_id != p.client || old.subject != p.subject ||
	   old.policy != p.canonical || old.scopes != p.scope || old.refresh_key == nil {return .Failed}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.temp_allocator = mem.dynamic_arena_allocator(&arena)
	form: wire.Buffer
	form.data.allocator = context.temp_allocator
	if reserve(&form.data, 7 * secret.MAX_BYTES) != nil {return .Failed}
	defer if len(form.data) != 0 {mem.zero_explicit(raw_data(form.data), len(form.data))}
	wire.pair(&form, "grant_type", "refresh_token")
	wire.pair(&form, "client_id", p.client)
	wire.pair(&form, "refresh_token", secret.expose(old.refresh_key))
	if old.client_private != nil {wire.pair(&form, "client_secret", secret.expose(old.client_private))}
	reply, fault := form_post(r.env, p.host, &form, {ctx, refresh_active})
	defer if len(reply.body) != 0 {mem.zero_explicit(raw_data(reply.body), len(reply.body))}
	if !refresh_active(ctx) {return .Cancelled}
	if fault.code != .None {return .Failed}
	if reply.status == 401 || reply.status == 403 {return .Rejected}
	g: auth.Grant
	if reply.status != 200 || !token_facts(string(reply.body), p, unix_now(r.env), true, &g) {
		return .Failed
	}
	out^ = {g.access, g.refresh_key, g.expires_at}
	return .Ok
}

// An operation deliberately refuses the new generation after any refresh.
@(private)
acquire :: proc(env: ^Env, b: ^Binding, force: bool, rejected: u64 = 0) -> (auth.Lease, bool) {
	if !live(env, b, false) || force && b.auth.generation == max(u64) {return {}, false}
	refresh := Refresh_Context{env, b}
	lease, snap, st := auth.acquire_with_summary(env.store, {
		service = spec.FAMILY, account = b.policy.account, policy_binding = b.auth,
		now = refresh_now, cancelled = refresh_stopped, ctx = &refresh,
		allows = refresh_allows, allows_ctx = &refresh, force = force, rejected = rejected,
		refresh = refresh_token if b.policy.kind == .OAuth else nil,
	})
	defer auth.summary_destroy(&snap)
	expected := b.auth
	if force {expected.generation += 1}
	if st != .Ok || !active(env) || !auth.matches_policy_binding(expected, snap) ||
	   snap.scopes != b.policy.scope || lease.login != snap.login ||
	   lease.generation != snap.generation || lease.expires_at != snap.expires_at {
		auth.lease_destroy(&lease)
		return {}, false
	}
	return lease, true
}

refresh_profile :: proc(env: ^Env, b: ^Binding) -> (u64, bool) {
	if b == nil {return 0, false}
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch)
	defer mem.dynamic_arena_destroy(&scratch)
	current, state, checked := inspect(env, b.policy.account, b.policy.host, mem.dynamic_arena_allocator(&scratch))
	if checked != .Ok || state != .Active || current.auth != b.auth {return 0, false}
	lease, ok := acquire(env, &current, true)
	defer auth.lease_destroy(&lease)
	return lease.generation, ok
}

logout :: proc(env: ^Env, account, host: string, allocator: mem.Allocator) -> auth.Status {
	b, state, st := inspect(env, account, host, allocator)
	if st != .Ok {return st}
	if !active(env) {return .Cancelled}
	return auth.revoke(env.store, spec.FAMILY, account, nil, nil, keep_on_failure = true,
	                   observed = auth.Observed{state, b.auth.generation, b.auth.login}, policy_binding = b.auth)
}
