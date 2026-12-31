package connector_socialauth

import "core:time"
import auth "../auth"
import secret "../secret"

gate_active :: proc(g: Gate) -> bool {
	return g.active != nil && g.deadline != {} &&
	       time.tick_diff(time.tick_now(), g.deadline) > 0 && g.active(g.ctx)
}

gate_live :: proc(g: Gate) -> bool {
	return gate_active(g) && g.live != nil && g.live(g.ctx) && gate_active(g)
}

@(private)
configured :: proc(env: ^Env) -> bool {
	return env != nil && env.store != nil && env.now != nil && env.catalog != nil && env.owner != ""
}

// Fixed tier scope sets are validated by the policy codec. Other providers
// have operation-specific requirements supplied by their installed family.
@(private)
scopes_admitted :: proc(env: ^Env, p: Policy) -> bool {
	if auxiliary(p.credential) {return true}
	if env.scopes_allow == nil {
		return p.credential == .Bearer && profile_info(p.profile).scopes != ""
	}
	for right in p.rights {
		if !env.scopes_allow(p.profile, p.origin, p.credential, right, p.scopes) {return false}
	}
	return true
}

@(private)
binding_of :: proc(s: auth.Summary) -> auth.Policy_Binding {
	return {s.subject, s.policy, s.login, s.generation}
}

@(private)
observed_of :: proc(s: auth.Summary) -> auth.Observed {
	return {s.state, s.generation, s.login}
}

@(private)
identity_of :: proc(p: Policy) -> Identity {
	return {p.issuer, p.subject, p.client, p.scopes}
}

@(private)
inspect :: proc(env: ^Env, profile: Profile, account: string, allocator := context.allocator) -> (auth.Summary, auth.Status) {
	info := profile_info(profile)
	if !configured(env) || info.family == .Invalid || !auth.valid_name(account) {return {}, .Invalid}
	sum: auth.Summary
	st: auth.Status
	if info.service == "google" {
		sum, st = auth.inspect_indexed(env.store, info.service, account, info.subject, allocator)
		if st == .Conflict {
			// An inactive record may legitimately lack an index. An active
			// record with a missing, foreign or stale index remains unusable.
			sum, st = auth.inspect(env.store, info.service, account, allocator, include_policy = true)
			if st == .Ok && sum.state == .Active {st = .Conflict}
		}
	} else {
		sum, st = auth.inspect(env.store, info.service, account, allocator, include_policy = true)
	}
	keep := false
	defer if !keep {auth.summary_destroy(&sum, allocator)}
	if st != .Ok {return {}, st}
	if sum.login == {} || sum.generation == 0 || sum.subject != info.subject {return {}, .Conflict}
	policy, checked := policy_decode(sum.policy, env.owner, env.catalog)
	defer policy_destroy(&policy)
	if checked != .Ok {return {}, checked}
	if policy.profile != profile || policy.account != account || policy.scopes != sum.scopes ||
	   !scopes_admitted(env, policy) {return {}, .Conflict}
	keep = true
	return sum, .Ok
}

// Account management status. The caller destroys the returned summary and
// renders only state/role/expiry, never the private policy.
observe :: proc(env: ^Env, profile: Profile, account: string) -> (auth.Summary, auth.Status) {
	if !configured(env) {return {}, .Invalid}
	if !gate_live(env.gate) {return {}, .Cancelled}
	sum, st := inspect(env, profile, account)
	if st == .Ok && !gate_live(env.gate) {
		auth.summary_destroy(&sum)
		return {}, .Cancelled
	}
	return sum, st
}

@(private)
expires_ok :: proc(kind: Credential_Kind, info: Profile_Info, expiry, now: i64) -> bool {
	if now <= 0 {return false}
	if expiry == 0 {return info.service != "google" || kind != .Bearer}
	return expiry > now
}

@(private)
store_admission :: proc(env: ^Env) -> auth.Admission {
	return {env, proc(ctx: rawptr) -> bool {return gate_active((^Env)(ctx).gate)}}
}

// Deliberate private import, including the result of a provider login flow.
// The caller retains ownership of supplied secrets; subject, scopes and
// client must agree with the approved policy before the verifier sees a token.
login :: proc(env: ^Env, approved: Policy, supplied: auth.Grant, observed: auth.Observed) -> (u64, auth.Status) {
	if !configured(env) || env.provider.verify == nil || env.owner != approved.owner {return 0, .Invalid}
	info := profile_info(approved.profile)
	if supplied.subject != approved.subject || supplied.client_id != approved.client ||
	   supplied.scopes != approved.scopes || supplied.policy != "" || supplied.access == nil || !secret.visible(secret.expose(supplied.access)) ||
	   !secret.visible(secret.expose(supplied.refresh_key)) || !secret.visible(secret.expose(supplied.client_private)) ||
	   !expires_ok(approved.credential, info, supplied.expires_at, env.now(env.clock_ctx)) ||
	   (auxiliary(approved.credential) &&
	    (supplied.refresh_key != nil || supplied.client_private != nil)) {
		return 0, .Invalid
	}
	bytes, st := policy_encode(approved, env.catalog)
	if st != .Ok {return 0, st}
	defer delete(bytes)
	if !scopes_admitted(env, approved) {return 0, .Conflict}
	if !gate_live(env.gate) {return 0, .Cancelled}
	prior, prior_status := inspect(env, approved.profile, approved.account)
	defer auth.summary_destroy(&prior)
	if prior_status != .Ok && prior_status != .Absent {return 0, prior_status}
	if observed != observed_of(prior) {return 0, .Conflict}
	if !gate_live(env.gate) {return 0, .Cancelled}
	if !env.provider.verify(env.provider.ctx, identity_of(approved), approved.credential, supplied.access, supplied.expires_at) {
		return 0, .Conflict
	}
	if !gate_live(env.gate) {return 0, .Cancelled}
	grant := supplied
	grant.subject, grant.policy = info.subject, bytes
	generation, saved := auth.put(env.store, info.service, approved.account, grant,
	                             observed = observed, admission = store_admission(env))
	if saved != .Ok {return 0, saved}
	current, checked := inspect(env, approved.profile, approved.account)
	defer auth.summary_destroy(&current)
	if checked != .Ok {return 0, checked}
	if current.state != .Active || current.generation != generation || current.policy != bytes ||
	   current.expires_at != supplied.expires_at {return 0, .Conflict}
	if !gate_live(env.gate) {return 0, .Cancelled}
	return generation, .Ok
}

logout :: proc(env: ^Env, profile: Profile, account: string, expected: auth.Policy_Binding,
               remote: auth.Revoke_Proc = nil) -> auth.Status {
	current, st := observe(env, profile, account)
	defer auth.summary_destroy(&current)
	if st != .Ok {return st}
	if expected != binding_of(current) {return .Conflict}
	info := profile_info(profile)
	return auth.revoke(env.store, info.service, account, remote, env.provider.ctx, true,
	                  observed_of(current), policy_binding = expected, admission = store_admission(env))
}
