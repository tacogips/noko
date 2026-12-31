package wrike

import "core:mem"
import "core:strings"
import "core:time"
import "core:sys/posix"
import auth "../auth"
import transport "../transport"
import "spec"

// One synchronous invocation. The host keeps these borrows live until the
// request and publication complete. Test routing is an explicit host seam.
Env :: struct {
	store: ^auth.Store,
	root: posix.FD,
	owner: Root_Identity,
	cancel: ^transport.Cancel,
	deadline: time.Tick,
	test: ^transport.Test_Setup,
	live_ctx: rawptr,
	live: proc(rawptr) -> bool,
	// Called with the credential lock held. Must never inspect credentials.
	locked_live: proc(rawptr) -> bool,
	fixture_cut: proc(string),
	now: proc(rawptr) -> i64,
	now_ctx: rawptr,
	foreground_admission: bool,
	interrupted: proc "contextless" () -> bool,
}

owner_of :: proc(fd: posix.FD) -> (Root_Identity, bool) {
	stat: posix.stat_t
	if posix.fstat(fd, &stat) != .OK || !posix.S_ISDIR(stat.st_mode) ||
	   stat.st_uid != posix.geteuid() || u32(transmute(posix._mode_t)stat.st_mode) != 0o40700 || !no_acl(fd) {
		return {}, false
	}
	return {u64(stat.st_uid), u64(stat.st_dev), u64(stat.st_ino)}, true
}

unix_now :: proc(env: ^Env) -> i64 {
	return env.now(env.now_ctx) if env.now != nil else time.time_to_unix(time.now())
}

@(private)
environment_active :: proc(env: ^Env) -> bool {
	if env == nil || env.store == nil || transport.cancelled(env.cancel) ||
	   env.interrupted != nil && env.interrupted() ||
	   time.tick_diff(time.tick_now(), env.deadline) <= 0 {return false}
	owner, ok := owner_of(env.root)
	return ok && owner == env.owner
}

active :: proc(env: ^Env) -> bool {
	return environment_active(env) && (env.live == nil || env.live(env.live_ctx))
}

@(private)
locked_active :: proc(env: ^Env) -> bool {
	if !environment_active(env) {return false}
	if env.locked_live != nil {return env.locked_live(env.live_ctx)}
	return env.live == nil || env.live(env.live_ctx)
}

inspect :: proc(env: ^Env, account, host: string, allocator: mem.Allocator) -> (Binding, auth.State, auth.Status) {
	if !active(env) || !spec.account_name(account) {return {}, .Absent, .Invalid}
	seen, status := auth.inspect(env.store, spec.FAMILY, account, allocator, include_policy = true)
	defer auth.summary_destroy(&seen, allocator)
	if status != .Ok {return {}, .Absent, status}
	b, ok := binding_from(account, host, seen, env.owner, allocator)
	if !ok {return {}, .Absent, .Conflict}
	return b, seen.state, .Ok
}

live :: proc(env: ^Env, binding: ^Binding, need_fresh := true) -> bool {
	if !active(env) || binding == nil {return false}
	seen, st := auth.inspect(env.store, spec.FAMILY, binding.policy.account, include_policy = true)
	defer auth.summary_destroy(&seen)
	return st == .Ok && auth.matches_policy_binding(binding.auth, seen) &&
	       seen.scopes == binding.policy.scope &&
	       (!need_fresh || seen.expires_at == 0 || seen.expires_at > unix_now(env))
}

@(private)
Session :: struct {
	env: ^Env,
	binding: ^Binding,
	lease: auth.Lease,
	hosts: [1]string,
	client: transport.Client,
}

@(private)
session_live :: proc(ctx: rawptr) -> bool {
	s := (^Session)(ctx)
	return s.lease.login == s.binding.auth.login && s.lease.generation == s.binding.auth.generation &&
	       live(s.env, s.binding) && (s.lease.expires_at == 0 || s.lease.expires_at > unix_now(s.env))
}

@(private)
session_open :: proc(s: ^Session, env: ^Env, b: ^Binding) -> bool {
	s^ = {env = env, binding = b, hosts = {b.policy.host}}
	if !live(env, b, false) {return false}
	if transport.client_open(&s.client, {hosts = s.hosts[:], test = env.test}) != .None {return false}
	lease, ok := acquire(env, b, false)
	if !ok {transport.client_close(&s.client); return false}
	s.lease = lease
	if !session_live(s) {session_close(s); return false}
	return true
}

@(private)
session_close :: proc(s: ^Session) {
	auth.lease_destroy(&s.lease)
	transport.client_close(&s.client)
	s^ = {}
}

@(private)
request :: proc(s: ^Session, method: spec.Method, path, query, body: string, limit: int,
                extra: type_of(transport.Request{}.admission) = {}) -> (transport.Request, bool) {
	url, err := strings.concatenate({"https://", s.binding.policy.host, "/api/v4", path,
	                                "?" if query != "" else "", query}, context.temp_allocator)
	if err != nil {return {}, false}
	r := transport.Request{
		url = url, cancel = s.env.cancel, foreground_admission = s.env.foreground_admission,
		interrupted = s.env.interrupted,
		admission = {ctx = s, allowed = session_live} if extra.allowed == nil else extra,
		credential = transport.Credential{s.binding.policy.host, "Authorization", "Bearer ", s.lease.access},
		limits = {body = u64(limit), total = time.tick_diff(time.tick_now(), s.env.deadline), attempts = 1},
	}
	switch method {
	case .Get: r.method = .GET
	case .Post: r.method = .POST
	case .Put: r.method = .PUT
	case .Delete: r.method = .DELETE
	case .Invalid: return {}, false
	}
	if body != "" {
		r.body = transmute([]u8)body
		r.headers = form_headers[:]
	}
	return r, r.limits.total > 0
}

@(private)
form_headers := [?]transport.Field{{"Content-Type", "application/x-www-form-urlencoded"}}
