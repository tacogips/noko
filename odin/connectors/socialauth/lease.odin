package connector_socialauth

import "core:time"
import auth "../auth"
import secret "../secret"

@(private)
need_valid :: proc(env: ^Env, n: Need) -> bool {
	return configured(env) && auth.valid_name(n.account) && profile_audience(n.profile, n.origin, n.credential) &&
	       right_shape(n.right) && n.grant == n.right && env.catalog(n.profile, n.origin, n.right) &&
	       printable(n.target, ID_BYTES) && printable(n.file_root, POLICY_BYTES) && root_ok(n.file_root) &&
	       n.limits.requests > 0 && n.limits.seconds > 0
}

@(private)
allow :: proc(p: Policy, n: Need) -> (Need, bool) {
	if p.profile != n.profile || p.origin != n.origin || p.credential != n.credential || p.account != n.account ||
	   n.limits.requests > p.limits.requests || n.limits.seconds > p.limits.seconds ||
	   n.limits.request_bytes > p.limits.request_bytes || n.limits.response_bytes > p.limits.response_bytes ||
	   n.limits.file_bytes > p.limits.file_bytes {
		return {}, false
	}
	found_right, found_target, found_root := false, false, false
	owned_view := n
	owned_view.account = p.account
	for r in p.rights {
		if r == n.right {
			owned_view.right, owned_view.grant = r, r
			found_right = true
			break
		}
	}
	for target in p.targets {
		if target == n.target {
			owned_view.target = target
			found_target = true
			break
		}
	}
	for root in p.roots {
		if root == n.file_root {
			owned_view.file_root = root
			found_root = true
			break
		}
	}
	return owned_view, found_right && found_target && found_root
}

// Binds local record metadata. Only the nonrecursive active gate is consulted.
// No credential is returned or refreshed, including during workflow binding.
bind :: proc(env: ^Env, need: Need, allocator := context.allocator) -> (Binding, auth.Status) {
	if !need_valid(env, need) {return {}, .Invalid}
	if !gate_active(env.gate) {return {}, .Cancelled}
	sum, status := inspect(env, need.profile, need.account, allocator)
	keep := false
	defer if !keep {auth.summary_destroy(&sum, allocator)}
	if status != .Ok {return {}, status}
	if sum.state == .Revoked {return {}, .Revoked}
	if sum.state != .Active {return {}, .Login_Required}
	p, decoded := policy_decode(sum.policy, env.owner, env.catalog, allocator)
	defer policy_destroy(&p, allocator)
	if decoded != .Ok {return {}, decoded}
	n, allowed := allow(p, need)
	if !allowed {return {}, .Conflict}
	if !gate_active(env.gate) {return {}, .Cancelled}
	keep = true
	return {true, n, identity_of(p), sum, allocator}, .Ok
}

binding_snapshot :: proc(binding: ^Binding) -> auth.Policy_Binding {
	if binding == nil || !binding.valid {return {}}
	return binding_of(binding.summary)
}

// The private provider identity borrows the binding's policy storage.
binding_identity :: proc(binding: ^Binding) -> Identity {
	if binding == nil || !binding.valid {return {}}
	return binding.identity
}

binding_destroy :: proc(binding: ^Binding) {
	if binding == nil || !binding.valid {return}
	auth.summary_destroy(&binding.summary, binding.allocator)
	binding^ = {}
}

lease_secret :: proc(lease: ^Lease) -> secret.Secret {
	return lease.value.access if lease != nil else nil
}

lease_destroy :: proc(lease: ^Lease) {
	if lease != nil {auth.lease_destroy(&lease.value)}
}

@(private)
Call :: struct {
	env: ^Env,
	policy: Policy,
}

// Runs under auth's lock. All provider requests must independently use the
// nonrecursive active gate and deadline at their transport boundary.
@(private)
refresh_checked :: proc(ctx: rawptr, previous: ^auth.Grant, out: ^auth.Refreshed) -> auth.Refresh_Result {
	call := (^Call)(ctx)
	env := call.env
	p := call.policy
	if !gate_active(env.gate) {return .Cancelled}
	if previous.client_id != p.client || previous.scopes != p.scopes {return .Failed}
	result := env.provider.refresh(env.provider.ctx, previous, out)
	if result != .Ok {return result}
	// An unverifiable rotation cannot leave the old snapshot usable.
	if out.access == nil || !expires_ok(p.credential, profile_info(p.profile), out.expires_at, env.now(env.clock_ctx)) ||
	   !env.provider.verify(env.provider.ctx, identity_of(p), p.credential, out.access, out.expires_at) {
		return .Rejected
	}
	return .Ok
}

@(private)
acquire :: proc(env: ^Env, p: Policy, expected: auth.Policy_Binding, may_refresh, force: bool) -> (Lease, auth.Status) {
	info := profile_info(p.profile)
	if !gate_live(env.gate) {return {}, .Cancelled}
	call := Call{env, p}
	// lifetime: auth calls both hooks synchronously while call and policy live.
	a := auth.Acquire{
		service = info.service,
		account = p.account,
		ctx = &call,
		allows_ctx = &call,
		policy_binding = expected,
		bound = expected.login,
		force = force,
		now = proc(ctx: rawptr) -> i64 {
			e := (^Call)(ctx).env
			return e.now(e.clock_ctx)
		},
		cancelled = proc(ctx: rawptr) -> bool {return !gate_active((^Call)(ctx).env.gate)},
		active = proc(ctx: rawptr) -> bool {return gate_active((^Call)(ctx).env.gate)},
		allows = proc(ctx: rawptr, scopes: string) -> bool {return scopes == (^Call)(ctx).policy.scopes},
	}
	if info.service == "google" {a.indexed_subject = info.subject}
	if may_refresh && env.provider.refresh != nil && env.provider.verify != nil &&
	   (p.credential == .Bearer || p.credential == .OAuth1) {a.refresh = refresh_checked}
	if force && a.refresh == nil {return {}, .Unsupported}
	left := time.tick_diff(time.tick_now(), env.gate.deadline)
	if left <= 0 {return {}, .Cancelled}
	a.wait = i64(min(left, 30 * time.Second))
	got, snapshot, st := auth.acquire_with_summary(env.store, a)
	keep := false
	defer if !keep {auth.lease_destroy(&got)}
	defer auth.summary_destroy(&snapshot)
	if st != .Ok {return {}, st}
	if force {
		if expected.generation == max(u64) {return {}, .Conflict}
		expected_local := expected
		expected_local.generation += 1
		if !auth.matches_policy_binding(expected_local, snapshot) {return {}, .Conflict}
	} else if !auth.matches_policy_binding(expected, snapshot) {
		// An implicit refresh persisted a new generation. The old approval
		// cannot use the new token.
		return {}, .Conflict
	}
	if got.login != snapshot.login || got.generation != snapshot.generation ||
	   got.expires_at != snapshot.expires_at || snapshot.scopes != p.scopes ||
	   !expires_ok(p.credential, info, snapshot.expires_at, env.now(env.clock_ctx)) {return {}, .Conflict}
	if !gate_live(env.gate) {return {}, .Cancelled}
	keep = true
	return {got}, .Ok
}

@(private)
use_binding :: proc(env: ^Env, binding: ^Binding, may_refresh: bool) -> (Lease, auth.Status) {
	if binding == nil || !binding.valid || !need_valid(env, binding.need) {return {}, .Invalid}
	p, st := policy_decode(binding.summary.policy, env.owner, env.catalog)
	defer policy_destroy(&p)
	if st != .Ok {return {}, st}
	if _, allowed := allow(p, binding.need); !allowed || !scopes_admitted(env, p) {return {}, .Conflict}
	return acquire(env, p, binding_snapshot(binding), may_refresh, false)
}

lease :: proc(env: ^Env, binding: ^Binding) -> (Lease, auth.Status) {
	return use_binding(env, binding, true)
}

revalidate :: proc(env: ^Env, binding: ^Binding) -> auth.Status {
	got, st := use_binding(env, binding, false)
	lease_destroy(&got)
	return st
}

refresh :: proc(env: ^Env, profile: Profile, account: string, expected: auth.Policy_Binding) -> auth.Status {
	sum, st := observe(env, profile, account)
	defer auth.summary_destroy(&sum)
	if st != .Ok {return st}
	if !auth.matches_policy_binding(expected, sum) {return .Conflict}
	p, decoded := policy_decode(sum.policy, env.owner, env.catalog)
	defer policy_destroy(&p)
	if decoded != .Ok {return decoded}
	got, refreshed := acquire(env, p, expected, true, true)
	lease_destroy(&got)
	return refreshed
}
