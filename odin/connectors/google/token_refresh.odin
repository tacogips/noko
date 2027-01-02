package connector_google

import "core:mem"
import "core:strings"
import auth "../auth"
import bound_policy "../documentocr/policy"
import secret "../secret"
import transport "../transport"

@(private)
refresh_grant :: proc(ctx: rawptr, g: ^auth.Grant, out: ^auth.Refreshed) -> auth.Refresh_Result {
	env := (^Env)(ctx)
	env.detail, env.code = .Ok, .None
	exact_scope := env.exact_refresh_scope
	if exact_scope != "" && exact_scope != g.scopes {return .Failed}
	approved: bound_policy.Policy
	policy_memory: mem.Dynamic_Arena
	mem.dynamic_arena_init(&policy_memory)
	defer mem.dynamic_arena_destroy(&policy_memory)
	if g.policy != "" {
		decoded, ok := bound_policy.decode(g.policy, env.policy_owner, mem.dynamic_arena_allocator(&policy_memory))
		need, valid := need_parse(g.subject)
		if !ok || !valid || decoded.canonical != g.policy || decoded.client != g.client_id ||
		   bound_policy.subject_for(decoded) != g.subject || policy_scope(need) != g.scopes {
			env.detail = .Bad_Response
			return .Failed
		}
		approved, exact_scope = decoded, g.scopes
	} else if strings.has_prefix(g.subject, "google-service:") {
		if _, valid := profile_need(g.subject, g.scopes); !valid {
			env.detail = .Bad_Response
			return .Failed
		}
		exact_scope = g.scopes
	} else if env.refresh_exact_scope_set {
		exact_scope = g.scopes
	}
	return exchange_refresh(env, g, out, exact_scope, &approved)
}

// The form and token decoding are shared by legacy refresh and social refresh.
// Social identity verification takes place in socialauth before the store
// commits the rotated credential.
@(private)
exchange_refresh :: proc(env: ^Env, g: ^auth.Grant, out: ^auth.Refreshed, exact_scope: string, approved: ^bound_policy.Policy) -> auth.Refresh_Result {
	buffer, err := make([]u8, FORM_LIMIT)
	if err != nil {
		env.detail = .Memory
		return .Failed
	}
	defer {
		mem.zero_explicit(raw_data(buffer), len(buffer))
		delete(buffer)
	}
	w := Writer{buffer = buffer}
	put_field(&w, "grant_type", "refresh_token", true)
	put_field(&w, "refresh_token", secret.expose(g.refresh_key))
	put_field(&w, "client_id", g.client_id)
	if g.client_private != nil {put_field(&w, "client_secret", secret.expose(g.client_private))}
	if w.full {
		env.detail = .Bad_Response
		return .Failed
	}
	now := env.now(env.ctx)
	answer := post(env, TOKEN_URL, buffer[:w.n])
	defer transport.response_destroy(&answer.inner)
	if answer.failed != .None {
		env.code = answer.failed
		// A lost reply or a success head with an unreadable body may
		// hide a rotation. Fence the social binding in either case.
		if approved == nil && (answer.sent_unknown || answer.status == 200) {return .Rejected}
		when MUTANT == "network_rejects" {
			return .Rejected
		}
		return answer.failed == .Cancelled ? .Cancelled : .Failed
	}
	if approved == nil && answer.status == 200 && !social_token_json_valid(answer.body) {return .Rejected}
	tokens: Tokens
	defer tokens_destroy(&tokens)
	env.detail = token_parse(answer.status, answer.body, false, &tokens, exact_refresh_scope = exact_scope, match_scope_set = env.refresh_exact_scope_set || approved == nil)
	#partial switch env.detail {
	case .Ok:
	case .Grant_Refused:
		return .Rejected
	case:
		return .Rejected if approved == nil && answer.status == 200 else .Failed
	}
	expires_at, timed := expiry_after(now, tokens.expires_in)
	if !timed {
		env.detail = .Bad_Response // the record is left as it is
		return .Rejected if approved == nil else .Failed
	}
	if approved != nil && g.policy != "" && !verify_policy_identity(env, approved^, tokens.access, exact_scope) {
		env.detail = .Bad_Response
		return .Failed
	}
	out.access, tokens.access = tokens.access, nil
	out.refresh_key, tokens.refresh_key = tokens.refresh_key, nil
	out.expires_at = expires_at
	return .Ok
}

// What auth needs to refresh a Google account. env must outlive it.
acquisition :: proc(env: ^Env, account: string, rejected: u64) -> auth.Acquire {
	return {
		service = SERVICE,
		account = account,
		now = proc(ctx: rawptr) -> i64 {
			env := (^Env)(ctx)
			return env.now(env.ctx)
		},
		refresh = refresh_grant,
		cancelled = proc(ctx: rawptr) -> bool {return cancelled((^Env)(ctx))},
		ctx = env,
		rejected = rejected,
	}
}
