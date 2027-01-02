package resend_account

import "core:time"
import "../../auth"
import "../../secret"
import "../../transport"
import "../spec"

Environment :: struct {
	store: ^auth.Store,
	owner: Owner,
	deadline: time.Tick,
	cancel: ^transport.Cancel,
	now: proc(rawptr) -> i64,
	live: proc(rawptr) -> bool,
	ctx: rawptr,
	// Credential acquisition may call this while it owns the alias lock.
	active: proc(rawptr) -> bool,
}

Session :: struct {
	env: ^Environment,
	name: string,
	policy: Policy,
	doc: Policy_Document,
	seen: auth.Summary,
	binding: auth.Policy_Binding,
}

CLOCK_BUDGET :: 30 * time.Second

wall_now :: proc(env: ^Environment) -> i64 {
	if env.now != nil {return env.now(env.ctx)}
	return time.time_to_unix(time.now())
}
remaining :: proc(env: ^Environment) -> time.Duration {
	return time.tick_diff(time.tick_now(), env.deadline)
}
available :: proc(env: ^Environment) -> bool {
	return env != nil && !transport.cancelled(env.cancel) && remaining(env) > 0 &&
		(env.live == nil || env.live(env.ctx))
}

session_open :: proc(s: ^Session, env: ^Environment, name: string, role: spec.Role,
                     active := true) -> auth.Status {
	if !spec.alias(name) || !available(env) {return .Invalid}
	s.env, s.name = env, name
	seen, st := auth.inspect(env.store, spec.FAMILY, name, include_policy = true)
	if st != .Ok {return st}
	s.seen = seen
	p, ok := policy_open(&s.doc, seen.policy, name, seen.subject, role, env.owner)
	if !ok || string(s.doc.canonical) != seen.policy || seen.scopes != p.role ||
				seen.login == {} || seen.generation == 0 {return .Conflict}
	s.policy, s.binding = p, {p.subject, seen.policy, seen.login, seen.generation}
	if active && !session_live(s) {return .Login_Required}
	return .Ok
}

session_close :: proc(s: ^Session) {
	policy_close(&s.doc)
	auth.summary_destroy(&s.seen)
	s^ = {}
}

session_live :: proc(ctx: rawptr) -> bool {
	s := (^Session)(ctx)
	if s == nil || !available(s.env) {return false}
	fresh, st := auth.inspect(s.env.store, spec.FAMILY, s.name, include_policy = true)
	defer auth.summary_destroy(&fresh)
	now := wall_now(s.env)
	return st == .Ok && auth.matches_policy_binding(s.binding, fresh) && fresh.scopes == s.policy.role &&
		fresh.expires_at == s.seen.expires_at && now > 0 && (fresh.expires_at == 0 || now < fresh.expires_at)
}

@(private)
acquire_now :: proc(ctx: rawptr) -> i64 {return wall_now((^Session)(ctx).env)}
@(private)
acquire_cancelled :: proc(ctx: rawptr) -> bool {
	env := (^Session)(ctx).env
	if env.active == nil {return !available(env)}
	return transport.cancelled(env.cancel) || remaining(env) <= 0 || !env.active(env.ctx)
}
@(private)
acquire_allows :: proc(ctx: rawptr, scopes: string) -> bool {return scopes == (^Session)(ctx).policy.role}

lease :: proc(s: ^Session) -> (auth.Lease, auth.Status) {
	if !session_live(s) {return {}, .Conflict}
	token, current, st := auth.acquire_with_summary(s.env.store, {
		service = spec.FAMILY, account = s.name, now = acquire_now, ctx = s,
		cancelled = acquire_cancelled, allows = acquire_allows, allows_ctx = s,
		policy_binding = s.binding, wait = i64(remaining(s.env)),
	})
	defer auth.summary_destroy(&current)
	if st != .Ok {return {}, st}
	if !auth.matches_policy_binding(s.binding, current) || current.scopes != s.policy.role ||
				token.login != s.binding.login || token.generation != s.binding.generation ||
				token.expires_at != current.expires_at || !session_live(s) {
		auth.lease_destroy(&token)
		return {}, .Conflict
	}
	return token, .Ok
}

logout :: proc(s: ^Session) -> auth.Status {
	if !session_live(s) {return .Conflict}
	return auth.revoke(s.env.store, spec.FAMILY, s.name, nil, nil, keep_on_failure = true,
		observed = auth.Observed{s.seen.state, s.seen.generation, s.seen.login}, policy_binding = s.binding)
}

// The explicit input and selected environment are borrowed. An enabled
// store fallback may only reopen the observed bound alias of the same role.
login :: proc(env: ^Environment, selection: ^spec.Selection, policy: ^Policy, canonical, explicit, from_env: string) -> auth.Status {
	if !available(env) || selection.mode != .Login || policy.account != selection.account ||
				policy.subject != selection.subject || policy.role != spec.role_name(selection.role) ||
				policy.download_origin != selection.download_origin || canonical == "" {return .Invalid}
	if selection.role == .Verifier && !endpoint_secret_valid(explicit) {return .Invalid}
	seen: Session
	defer session_close(&seen)
	prior := session_open(&seen, env, selection.account, selection.role, active = false)
	if prior != .Ok && prior != .Absent {return prior}
	if prior == .Ok && seen.policy.subject != policy.subject {return .Conflict}
	observed: auth.Observed
	if prior == .Ok {observed = {seen.seen.state, seen.seen.generation, seen.seen.login}}
	key := explicit
	if key == "" && selection.role != .Verifier {key = from_env}
	fallback: auth.Lease
	defer auth.lease_destroy(&fallback)
	if key == "" && selection.use_store && prior == .Ok && selection.role != .Verifier {
		st: auth.Status
		fallback, st = lease(&seen)
		if st != .Ok {return st}
		key = secret.expose(fallback.access)
	}
	if key == "" || !secret.visible(key) || len(key) > secret.MAX_BYTES {return .Invalid}
	owned, copied := secret.make_secret(key)
	if !copied {return .Memory}
	defer secret.destroy(&owned)
	if !available(env) {return .Cancelled}
	_, st := auth.put(env.store, spec.FAMILY, selection.account, {
		subject = policy.subject, scopes = policy.role, access = owned, policy = canonical,
	}, observed = observed)
	return st
}
