package connector_google

import "core:mem"
import "core:strings"
import auth "../auth"
import codec "../documentocr/codec"
import policy "../documentocr/policy"
import secret "../secret"
import transport "../transport"

@(private)
verify_policy_identity :: proc(env: ^Env, approved: policy.Policy, token: secret.Secret, scope: string) -> bool {
	if cancelled(env) || token == nil {return false}
	buf, err := make([]u8, FORM_LIMIT)
	if err != nil {return false}
	defer {
		mem.zero_explicit(raw_data(buf), len(buf))
		delete(buf)
	}
	w := Writer{buffer = buf}
	put_field(&w, "access_token", secret.expose(token), true)
	if w.full {return false}
	replied := post(env, "https://oauth2.googleapis.com/tokeninfo", buf[:w.n])
	defer transport.response_destroy(&replied.inner)
	if replied.failed != .None || replied.status != 200 || cancelled(env) {return false}
	work: mem.Dynamic_Arena
	mem.dynamic_arena_init(&work)
	defer mem.dynamic_arena_destroy(&work)
	root, decoded := codec.parse(string(replied.body), mem.dynamic_arena_allocator(&work))
	sub, s := codec.text(root, "sub")
	aud, a := codec.text(root, "aud")
	granted, g := codec.text(root, "scope")
	return decoded && s && a && g && sub == approved.subject && aud == approved.client && granted == scope
}

// The caller owns the summary and the arena backing the checked family policy.
policy_inspect :: proc(env: ^Env, account: string, need: Need, allocator: mem.Allocator, active := true) -> (auth.Summary, policy.Policy, Status) {
	subject := policy_subject(need)
	if env == nil || env.store == nil || subject == "" {return {}, {}, .Scope_Missing}
	sum, st := auth.inspect(env.store, SERVICE, account, include_policy = true)
	if st != .Ok {return {}, {}, status_of_acquire(env, st)}
	keep := false
	defer if !keep {auth.summary_destroy(&sum)}
	p, ok := policy.decode(sum.policy, env.policy_owner, allocator)
	if !ok || p.canonical != sum.policy || p.account != account || sum.subject != subject ||
	   policy.subject_for(p) != subject || sum.scopes != policy_scope(need) ||
	   sum.login == {} || sum.generation == 0 {return {}, {}, .Scope_Missing}
	if sum.state == .Active {
		indexed, indexed_status := auth.inspect_indexed(env.store, SERVICE, account, subject)
		defer auth.summary_destroy(&indexed)
		if indexed_status != .Ok || !auth.matches_policy_binding(policy_binding(sum), indexed) ||
		   indexed.scopes != sum.scopes || indexed.expires_at != sum.expires_at {return {}, {}, .Replaced}
	} else if active {
		return {}, {}, .Not_Signed_In
	}
	keep = true
	return sum, p, .Ok
}

policy_binding :: proc(sum: auth.Summary) -> auth.Policy_Binding {
	return {sum.subject, sum.policy, sum.login, sum.generation}
}

// Acquisition checks the observed index and policy together under auth.
// An implicit refresh fences out the attempt that observed the old generation.
policy_lease :: proc(env: ^Env, account: string, need: Need, expected: auth.Policy_Binding, force := false) -> (auth.Lease, auth.Summary, Status) {
	if env == nil || env.now == nil || cancelled(env) {return {}, {}, .Cancelled}
	scope := policy_scope(need)
	subject := policy_subject(need)
	if subject == "" || subject != expected.subject || expected.generation == max(u64) && force {return {}, {}, .Scope_Missing}
	a := acquisition(env, account, 0)
	a.bound = expected.login
	a.indexed_subject = subject
	a.policy_binding = expected
	a.force = force
	// lifetime: the scope and Env remain borrowed through auth.acquire_with_summary.
	a.allows_ctx = &scope
	a.allows = proc(ctx: rawptr, granted: string) -> bool {return granted == (^string)(ctx)^}
	lease, snapshot, st := auth.acquire_with_summary(env.store, a)
	keep := false
	defer if !keep {
		auth.lease_destroy(&lease)
		auth.summary_destroy(&snapshot)
	}
	if st != .Ok {return {}, {}, status_of_acquire(env, st)}
	binding := expected
	if force {binding.generation += 1}
	if cancelled(env) || !auth.matches_policy_binding(binding, snapshot) ||
	   lease.login != snapshot.login || lease.expires_at != snapshot.expires_at ||
	   lease.generation != snapshot.generation || snapshot.expires_at <= env.now(env.ctx) {
		return {}, {}, .Replaced
	}
	keep = true
	return lease, snapshot, .Ok
}

@(private)
policy_lifecycle :: proc(env: ^Env, r: ^Request, out, err: ^strings.Builder) -> int {
	work: mem.Dynamic_Arena
	mem.dynamic_arena_init(&work)
	defer mem.dynamic_arena_destroy(&work)
	a := mem.dynamic_arena_allocator(&work)
	need := r.needs[0]
	sum, _, st := policy_inspect(env, r.account, need, a, active = false)
	defer auth.summary_destroy(&sum)
	if st != .Ok {return report(err, st, r.account, nil)}
	expected := policy_binding(sum)
	switch r.verb {
	case .Status:
		state := "ok"
		if sum.state == .Rejected {state = "login_required"}
		if sum.state == .Revoked {state = "revoked"}
		if !write_account(out, state, r.account, sum.scopes, nil, sum.expires_at, sum.subject) {return lost(err)}
	case .Refresh:
		lease, fresh, status := policy_lease(env, r.account, need, expected, force = true)
		defer auth.lease_destroy(&lease)
		defer auth.summary_destroy(&fresh)
		if status != .Ok {return report(err, status, r.account, nil)}
		if !write_account(out, "ok", r.account, fresh.scopes, nil, fresh.expires_at, fresh.subject) {return lost(err)}
	case .Logout, .Revoke:
		observed := auth.Observed{sum.state, sum.generation, sum.login}
		rev := Revocation{env = env, account = r.account}
		revoke := revoke_remote if r.verb == .Revoke && sum.state == .Active else nil
		status := auth.revoke(env.store, SERVICE, r.account, revoke, &rev, true, observed, policy_binding = expected)
		if status != .Ok {
			mapped := .Revoke_Failed if status == .Remote_Revoke_Failed else status_of_acquire(env, status)
			return report(err, mapped, r.account, nil)
		}
		if !write_done(out, r.account) {return lost(err)}
	case .Help, .Login, .Accounts: return 2
	}
	return 0
}
