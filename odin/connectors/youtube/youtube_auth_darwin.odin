package youtube

import "core:math"
import "core:mem"
import "core:strconv"
import "core:strings"
import "core:time"
import dates "../../cachepolicy"
import auth "../auth"
import google "../google"
import secret "../secret"
import sa "../socialauth"
import fx "../soceffects"
import "spec"

// Inputs borrow a private host channel through the synchronous call. Direct
// access takes precedence over store JSON, then the explicitly saved file.
import_login :: proc(accounts: ^sa.Env, approved: sa.Policy, direct, stored, saved: string,
                     direct_expiry: i64, client_private: secret.Secret,
                     allocator: mem.Allocator) -> auth.Status {
	if accounts == nil || accounts.now == nil || approved.origin != .YouTube || approved.credential != .Bearer ||
	   (approved.profile != .YouTube_Reader && approved.profile != .YouTube_Writer) {return .Invalid}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator, allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	access := direct
	refresh: string
	expiry := direct_expiry
	defer if direct == "" {
		if access != "" {mem.zero_explicit(raw_data(access), len(access))}
		if refresh != "" {mem.zero_explicit(raw_data(refresh), len(refresh))}
	}
	if access == "" {
		text := stored if stored != "" else saved
		root, valid := fx.decode_json(text, fx.json_bounds(1024*1024), a)
		if valid != .Valid || root.kind != .Object {return .Invalid}
		access, refresh = text_member(root, "access_token"), text_member(root, "refresh_token")
		if scope, present := fx.json_member(root, "scope"); present && scope.kind != .Null &&
		   (scope.kind != .String || scope.text != approved.scopes) {return .Invalid}
		date := member_node(root, "expires_at")
		switch date.kind {
		case .String:
			ms, ok := dates.parse_rfc3339(date.text)
			if !ok {return .Invalid}
			expiry = ms / 1000
		case .Number:
			number, ok := strconv.parse_f64(date.text)
			if !ok || math.is_nan(number) || math.is_inf(number, 0) ||
			   number < -978307200 || number >= f64(1<<53) {return .Invalid}
			expiry = i64(math.floor(number+978307200))
		case .Null:
		case .Bool, .Array, .Object: return .Invalid
		}
	}
	if !secret.visible(access) || expiry <= accounts.now(accounts.clock_ctx) {return .Invalid}
	token, created := secret.make_secret(access, allocator)
	if !created {return .Memory}
	defer secret.destroy(&token)
	refresh_key: secret.Secret
	defer secret.destroy(&refresh_key)
	if refresh != "" {
		if !secret.visible(refresh) {return .Invalid}
		refresh_key, created = secret.make_secret(refresh, allocator)
		if !created {return .Memory}
	}
	observation, observed := sa.observe(accounts, approved.profile, approved.account)
	defer auth.summary_destroy(&observation)
	if observed != .Ok && observed != .Absent {return observed}
	_, st := sa.login(accounts, approved, {subject = approved.subject, client_id = approved.client,
		client_private = client_private, access = token, refresh_key = refresh_key,
		scopes = approved.scopes, expires_at = expiry}, {observation.state, observation.generation, observation.login})
	return st
}

Auth_Request :: struct {
	args: [5]string,
	count: int,
	policy, access_file, json_file, saved_file, oauth_file: string,
	expires: i64,
	timeout: time.Duration,
}

parse_auth :: proc(args: []string) -> (Auth_Request, bool) {
	request := Auth_Request{timeout = google.DEFAULT_TIMEOUT}
	if len(args) == 0 || len(args) == 1 && args[0] == "--help" {
		if len(args) != 0 {request.args[0], request.count = "--help", 1}
		return request, true
	}
	request.args[0], request.count = args[0], 1
	login := args[0] == "login"
	scope: string
	seen: [12]string
	count := 0
	for i := 1; i < len(args); {
		flag := args[i]
		i += 1
		if count == len(seen) {return {}, false}
		for previous in seen[:count] {if flag == previous {return {}, false}}
		seen[count] = flag
		count += 1
		if flag == "--no-open" {
			if !login {return {}, false}
			continue
		}
		if i == len(args) {return {}, false}
		value := args[i]
		i += 1
		if value == "" || strings.has_prefix(value, "--") {return {}, false}
		switch flag {
		case "--account", "--role":
			if request.count+2 > len(request.args) {return {}, false}
			request.args[request.count], request.args[request.count+1] = flag, value
			request.count += 2
		case "--scope": scope = value
		case "--policy": request.policy = value
		case "--access-token-file": request.access_file = value
		case "--token-json-file": request.json_file = value
		case "--saved-token-file": request.saved_file = value
		case "--oauth-client-file": request.oauth_file = value
		case "--expires-at":
			value, valid := strconv.parse_i64(value)
			if !valid || value <= 0 {return {}, false}
			request.expires = value
		case "--timeout":
			seconds, valid := spec.bounded_decimal(value, 600)
			if !valid {return {}, false}
			request.timeout = time.Duration(seconds)*time.Second
		case: return {}, false
		}
		if !login && flag != "--account" && flag != "--role" && flag != "--scope" {return {}, false}
	}
	cmd, parsed := sa.parse_auth(.YouTube, request.args[:request.count])
	if !parsed {return {}, false}
	if scope != "" && (cmd.profile == .YouTube_Reader && scope != "readonly" ||
	                   cmd.profile == .YouTube_Writer && scope != "force-ssl") {return {}, false}
	if login && (request.policy == "" || scope == "" ||
	   request.oauth_file == "" && request.access_file == "" && request.json_file == "" && request.saved_file == "" ||
	   request.access_file != "" && request.expires == 0) {return {}, false}
	return request, true
}
