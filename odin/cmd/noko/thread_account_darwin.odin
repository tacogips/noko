package main

import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:time"
import auth "../../connectors/auth"
import journal "../../connectors/intentstore"
import secret "../../connectors/secret"
import accounts "../../connectors/socialauth"
import effects "../../connectors/soceffects"
import threads "../../connectors/thread"
import spec "../../connectors/thread/spec"

@(private)
Thread_Private_Bytes :: 96 * 1024

// Input is received on an explicitly redirected stdin. The raw bytes and the
// decoded strings live in caller-owned buffers which are wiped after use.
@(private)
thread_private_read :: proc(deadline: time.Tick, raw, decoded: []u8) -> (effects.JSON_Node, bool) {
	if posix.isatty(0) {return {}, false}
	n := 0
	for n < len(raw) {
		left := time.tick_diff(time.tick_now(), deadline)
		if left <= 0 {return {}, false}
		fd := posix.pollfd{fd = 0, events = {.IN}}
		polled := posix.poll(&fd, 1, i32(min(i64(left/time.Millisecond + 1), 1000)))
		if polled == 0 || polled < 0 && posix.errno() == .EINTR {continue}
		if polled != 1 || (.IN not_in fd.revents && .HUP not_in fd.revents) {return {}, false}
		rest := raw[n:]
		got := posix.read(0, raw_data(rest), uint(len(rest)))
		if got < 0 && posix.errno() == .EINTR {continue}
		if got < 0 || got > len(rest) {return {}, false}
		if got == 0 {
			arena: mem.Arena
			mem.arena_init(&arena, decoded)
			node, status := effects.decode_json(string(raw[:n]), effects.json_bounds(Thread_Private_Bytes), mem.arena_allocator(&arena))
			return node, status == .Valid && node.kind == .Object
		}
		n += int(got)
	}
	return {}, false
}

@(private)
thread_shape :: proc(node: effects.JSON_Node, fields: string) -> bool {
	for field, i in node.keys {
		if !spec.contains(fields, field) || node.items[i].kind != .String {return false}
	}
	return true
}

@(private)
thread_private_text :: proc(node: effects.JSON_Node, key: string) -> string {
	item, ok := effects.json_member(node, key)
	return item.text if ok && item.kind == .String else ""
}

@(private)
thread_secret_field :: proc(node: effects.JSON_Node, key: string, out: ^secret.Secret) -> bool {
	value := thread_private_text(node, key)
	if value == "" {return true}
	token, copied := secret.make_secret(value)
	if !copied {return false}
	out^ = token
	return true
}

@(private)
thread_approved_app :: proc(state: ^Thread_Host, alias: string, binding: ^accounts.Binding,
                            lease: ^accounts.Lease) -> bool {
	if !spec.alias(alias) {return false}
	right := accounts.Right{accounts.Operation(spec.ID.Token_Debug), "token-debug"}
	approved, status := accounts.bind(&state.env, {
		.Threads_App, .Threads, .Application, alias, right, right, "", "", {spec.WIRE_BYTES, 64*1024, 0, 1, 120},
	})
	if status != .Ok {return false}
	binding^ = approved
	got, acquired := accounts.lease(&state.env, binding)
	if acquired != .Ok {return false}
	lease^ = got
	return true
}

@(private)
thread_auth :: proc(args: []string) -> int {
	command, valid := accounts.parse_auth(.Threads, args)
	if !valid {return 2}
	output: [1024]u8
	if command.verb == .Help {return help_write(accounts.Auth_Help)}
	state: Thread_Host
	if !thread_open(&state, command.verb == .Login, false, false, nil, context.allocator) {
		_ = thread_close(&state)
		return service_error("noko: Threads private credential store unavailable\n", 3)
	}
	code, n := thread_auth_at(&state, args, command, output[:])
	if !thread_close(&state) {return 1}
	if n != 0 && help_write(string(output[:n])) != 0 {return 1}
	return code
}

@(private)
thread_auth_at :: proc(state: ^Thread_Host, args: []string, command: accounts.Auth_Command, out: []u8) -> (int, int) {
	if command.verb != .Login && command.verb != .Refresh {
		return accounts.run_auth(&state.env, .Threads, args, out)
	}
	raw: [Thread_Private_Bytes+1]u8
	allocator := context.allocator
	decoded, err := make([]u8, 8*Thread_Private_Bytes, allocator)
	if err != nil {return 1, 0}
	defer delete(decoded, allocator)
	defer mem.zero_explicit(&raw, size_of(raw))
	defer mem.zero_explicit(raw_data(decoded), len(decoded))
	packet, valid := thread_private_read(state.effect.deadline, raw[:], decoded)
	fields := "app-account"
	if command.verb == .Login {fields = "policy,access-token,expires-at,app-account,hook-body,hook-signature"}
	if !valid || !thread_shape(packet, fields) {return 2, 0}
	env := &state.env
	previous_provider := env.provider
	defer env.provider = previous_provider
	provider := threads.Provider_Context{gate = env.gate}
	app: accounts.Binding
	defer accounts.binding_destroy(&app)
	app_lease: accounts.Lease
	defer accounts.lease_destroy(&app_lease)
	if command.profile == .Threads_Reader || command.profile == .Threads_Writer {
		if !thread_approved_app(state, thread_private_text(packet, "app-account"), &app, &app_lease) {return 3, 0}
		provider.app, provider.client = accounts.lease_secret(&app_lease), accounts.binding_identity(&app).client
	} else if thread_private_text(packet, "app-account") != "" {return 2, 0}
	if command.profile == .Threads_Webhook {
		provider.hook_body = transmute([]u8)thread_private_text(packet, "hook-body")
		provider.hook_signature = thread_private_text(packet, "hook-signature")
	} else if thread_private_text(packet, "hook-body") != "" || thread_private_text(packet, "hook-signature") != "" {
		return 2, 0
	}
	env.provider = {&provider, threads.provider_verify, threads.provider_refresh}
	if command.verb == .Refresh {return accounts.run_auth(env, .Threads, args, out)}
	login := Thread_Login{env, packet}
	return accounts.run_auth(env, .Threads, args, out, thread_login, &login)
}

@(private)
Thread_Login :: struct {env: ^accounts.Env, packet: effects.JSON_Node}

@(private)
thread_login :: proc(ctx: rawptr, p: accounts.Profile, alias: string) -> auth.Status {
	login := (^Thread_Login)(ctx)
	env := login.env
	policy, decoded := accounts.policy_decode(thread_private_text(login.packet, "policy"), env.owner, threads.catalog)
	defer accounts.policy_destroy(&policy)
	if decoded != .Ok {return decoded}
	if policy.profile != p || policy.account != alias {return .Conflict}
	var: secret.Secret
	defer secret.destroy(&var)
	if !thread_secret_field(login.packet, "access-token", &var) || var == nil {return .Invalid}
	expires, valid := spec.decimal(thread_private_text(login.packet, "expires-at"), u64(max(i64)))
	if !valid {return .Invalid}
	prior, status := accounts.observe(env, p, alias)
	defer auth.summary_destroy(&prior)
	if status != .Ok && status != .Absent {return status}
	_, saved := accounts.login(env, policy,
		{subject = policy.subject, scopes = policy.scopes, client_id = policy.client, access = var, expires_at = i64(expires)},
		{prior.state, prior.generation, prior.login})
	return saved
}

@(private)
Thread_Token_Sink :: struct {
	state: ^Thread_Host,
	policy: ^accounts.Policy,
	provider: ^threads.Provider_Context,
	observed: auth.Observed,
}

@(private)
thread_store_token :: proc(ctx: rawptr, token: threads.Token_Result) -> bool {
	save := (^Thread_Token_Sink)(ctx)
	policy := save.policy
	expiry: i64
	if policy.credential == .Bearer {
		proven: bool
		expiry, proven = threads.verified_expiry(save.provider,
			{policy.issuer, policy.subject, policy.client, policy.scopes}, token.access)
		if !proven {return false}
	}
	_, status := accounts.login(&save.state.env, policy^, {subject = policy.subject, scopes = policy.scopes,
		client_id = policy.client, access = token.access, expires_at = expiry}, save.observed)
	return status == .Ok
}

@(private)
thread_private_command :: proc(state: ^Thread_Host, call: spec.Invocation, out: []u8,
                                a: mem.Allocator) -> (int, effects.Category) {
	if call.id == .Webhook_Parse {
		path, err := strings.concatenate({string(state.private_root[:state.private_root_n]), "/thread-input"}, a)
		if err != nil {return 0, .Unsent}
		defer delete(path, a)
		root := thread_private_dir(state.root, "thread-input", false)
		if root < 0 {return 0, .Denied}
		n, ok := threads.verify_file(&state.host, call, root, path, out, a)
		closed := posix.close(root) == .OK
		return (n if closed && ok else 0), (.Complete if closed && ok else .Denied)
	}
	raw: [Thread_Private_Bytes+1]u8
	decoded, alloc_err := make([]u8, 8*Thread_Private_Bytes, a)
	if alloc_err != nil {return 0, .Unsent}
	defer delete(decoded, a)
	defer mem.zero_explicit(&raw, size_of(raw))
	defer mem.zero_explicit(raw_data(decoded), len(decoded))
	deadline := time.tick_add(time.tick_now(), 120*time.Second)
	if state != nil {deadline = state.effect.deadline}
	packet, valid := thread_private_read(deadline, raw[:], decoded)
	if !valid {return 0, .Invalid}
	fields: string
	#partial switch call.id {
	case .Auth_Url: fields = "role,code-verifier"
	case .Webhook_Verify: fields = "verify-token"
	case .Token_Debug: fields = "input-token"
	case .Oauth_Exchange: fields = "code-verifier,code,client-secret,app-account"
	case .Token_Long_Lived: fields = "short-lived-token,client-secret,app-account"
	case .Token_Refresh: fields = "app-account"
	case .App_Token: fields = "client-secret"
	case: return 0, .Invalid
	}
	if !thread_shape(packet, fields) {return 0, .Invalid}
	input := threads.Private_Input{role = thread_private_text(packet, "role")}
	pin: [4096]u8
	if call.id == .Auth_Url || call.id == .Oauth_Exchange {
		pinned, read := thread_redirect_pin(state.root, call.account, call.operands.values[.Client_Id], pin[:])
		if !read {return 0, .Denied}
		input.redirect = pinned
	}
	defer secret.destroy(&input.code)
	defer secret.destroy(&input.verifier)
	defer secret.destroy(&input.client_secret)
	defer secret.destroy(&input.input_token)
	defer secret.destroy(&input.presented)
	if !thread_secret_field(packet, "code", &input.code) ||
	   !thread_secret_field(packet, "code-verifier", &input.verifier) ||
	   !thread_secret_field(packet, "client-secret", &input.client_secret) ||
	   !thread_secret_field(packet, "verify-token", &input.presented) ||
	   !thread_secret_field(packet, "short-lived-token" if call.id == .Token_Long_Lived else "input-token", &input.input_token) {
		return 0, .Invalid
	}
	if call.id == .Auth_Url || call.id == .Token_Debug {
		host: ^threads.Host
		if state != nil {host = &state.host}
		return threads.credentials(host, call, input, nil, nil, out, a)
	}
	if call.id == .Webhook_Verify {
		n, ok := threads.verify_challenge(&state.host, call, input.presented, out, a)
		return n, (.Complete if ok else .Denied)
	}
	role := .Threads_App if call.id == .App_Token else accounts.Profile.Threads_Writer
	summary, status := accounts.observe(&state.env, role, call.account)
	defer auth.summary_destroy(&summary)
	if status != .Ok {return 0, .Denied}
	policy, parsed := accounts.policy_decode(summary.policy, state.env.owner, threads.catalog, a)
	defer accounts.policy_destroy(&policy, a)
	if parsed != .Ok {return 0, .Denied}
	provider := threads.Provider_Context{gate = state.env.gate}
	app: accounts.Binding
	defer accounts.binding_destroy(&app)
	app_lease: accounts.Lease
	defer accounts.lease_destroy(&app_lease)
	if role == .Threads_Writer {
		if !thread_approved_app(state, thread_private_text(packet, "app-account"), &app, &app_lease) {return 0, .Denied}
		provider.app, provider.client = accounts.lease_secret(&app_lease), accounts.binding_identity(&app).client
		if provider.client != policy.client {return 0, .Denied}
	}
	state.env.provider = {&provider, threads.provider_verify, threads.provider_refresh}
	defer state.env.provider = {}
	sink := Thread_Token_Sink{state, &policy, &provider, {summary.state, summary.generation, summary.login}}
	n, category := threads.credentials(&state.host, call, input, thread_store_token, &sink, out, a)
	if category == .Complete {return copy(out, "Threads credential stored privately\n"), category}
	return n, category
}

@(private)
thread_inspect :: proc(args: []string) -> int {
	if len(args) != 4 {return 2}
	input, granted: string
	for i := 0; i < len(args); i += 2 {
		switch args[i] {
		case "--input": if input != "" {return 2}; input = args[i+1]
		case "--read-grant": if granted != "" {return 2}; granted = args[i+1]
		case: return 2
		}
	}
	// The untrusted local path is deliberately confined to one private leaf.
	if input != granted || !spec.identifier(input) {return 2}
	state: Thread_Host
	if !thread_open(&state, false, false, false, nil, context.allocator) {
		_ = thread_close(&state)
		return 3
	}
	result := thread_inspect_at(state.root, input)
	if !thread_close(&state) {return 1}
	return result
}

@(private)
thread_inspect_at :: proc(parent: posix.FD, input: string) -> int {
	dir := thread_private_dir(parent, "thread-input", false)
	if dir < 0 {return 3}
	defer posix.close(dir)
	filename: [spec.ID_BYTES+1]u8
	copy(filename[:], input)
	fd := posix.openat(dir, cstring(&filename[0]), {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return 3}
	info: posix.stat_t
	if !journal.private_input_stat(fd, &info) || info.st_size <= 0 || info.st_size > spec.WEBHOOK_BYTES {
		_ = posix.close(fd)
		return 3
	}
	bytes, err := make([]u8, int(info.st_size))
	if err != nil {_ = posix.close(fd); return 1}
	defer delete(bytes)
	read := journal.read_open(fd, bytes)
	closed := posix.close(fd) == .OK
	if !read || !closed {return 1}
	out: [128]u8
	n, ok := threads.webhook({id = .Webhook_Parse}, bytes, nil, nil, true, out[:], context.allocator)
	if !ok {return 2}
	return help_write(string(out[:n]))
}

// Pin files are provisioned independently of the credential request. Their
// exact contents are two lines: the application client and redirect URI.
@(private)
thread_redirect_pin :: proc(root: posix.FD, alias, wanted_client: string, out: []u8) -> (string, bool) {
	if !spec.alias(alias) {return "", false}
	dir := thread_private_dir(root, "thread-input", false)
	if dir < 0 {return "", false}
	leaf: [80]u8
	n := copy(leaf[:], alias)
	copy(leaf[n:], ".redirect")
	fd := posix.openat(dir, cstring(&leaf[0]), {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {_ = posix.close(dir); return "", false}
	info: posix.stat_t
	size: int
	read := false
	if journal.private_input_stat(fd, &info) && info.st_size > 0 && i64(info.st_size) <= i64(len(out)) {
		size = int(info.st_size)
		read = journal.read_open(fd, out[:size])
	}
	closed := posix.close(fd) == .OK
	parent_closed := posix.close(dir) == .OK
	if !read || !closed || !parent_closed {return "", false}
	client, rest, found := spec.split_once(string(out[:size]), "\n")
	redirect, tail, ended := spec.split_once(rest, "\n")
	if !found || !ended || tail != "" || client != wanted_client || !threads.redirect_valid(redirect) {
		return "", false
	}
	return redirect, true
}
