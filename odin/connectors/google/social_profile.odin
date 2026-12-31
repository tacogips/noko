package connector_google

import "core:mem"
import "core:strings"
import "core:time"
import auth "../auth"
import codec "../documentocr/codec"
import secret "../secret"
import social "../socialauth"
import transport "../transport"

GOOGLE_SOCIAL_ISSUER :: "https://accounts.google.com"
@(private)
TOKEN_INFO_URL :: "https://oauth2.googleapis.com/tokeninfo"

@(private)
social_token_json_valid :: proc(body: []u8) -> bool {
	if len(body) > TOKEN_LIMIT {return false}
	work: mem.Dynamic_Arena
	mem.dynamic_arena_init(&work)
	defer mem.dynamic_arena_destroy(&work)
	_, valid := codec.parse(string(body), mem.dynamic_arena_allocator(&work))
	return valid
}

// Keep this context alive while socialauth holds the returned callbacks.
// The gate must be the account environment's gate. The HTTP adapter is the
// normal connector transport, or an explicitly injected private test peer.
Social_Provider :: struct {
	google: ^Env,
	gate: ^social.Gate,
}

social_provider :: proc(peer: ^Social_Provider) -> social.Provider {
	return {peer, social_verify, social_refresh}
}

@(private)
social_verify :: proc(ctx: rawptr, expected: social.Identity, kind: social.Credential_Kind,
                      token: secret.Secret, expiry: i64) -> bool {
	peer := (^Social_Provider)(ctx)
	if peer == nil || peer.google == nil || peer.google.now == nil || peer.gate == nil || kind != .Bearer ||
	   expected.issuer != GOOGLE_SOCIAL_ISSUER || token == nil || expiry <= 0 ||
	   !social.gate_active(peer.gate^) {return false}
	env := peer.google^
	env.social_gate = peer.gate
	raw, err := make([]u8, FORM_LIMIT)
	if err != nil {return false}
	defer {
		mem.zero_explicit(raw_data(raw), len(raw))
		delete(raw)
	}
	writer := Writer{buffer = raw}
	put_field(&writer, "access_token", secret.expose(token), true)
	if writer.full {return false}
	reply := post(&env, TOKEN_INFO_URL, raw[:writer.n])
	defer transport.response_destroy(&reply.inner)
	if reply.failed != .None || reply.status != 200 || len(reply.body) > TOKEN_LIMIT || cancelled(&env) {return false}
	work: mem.Dynamic_Arena
	mem.dynamic_arena_init(&work)
	defer mem.dynamic_arena_destroy(&work)
	root, decoded := codec.parse(string(reply.body), mem.dynamic_arena_allocator(&work))
	if !decoded {return false}
	sub, s := codec.text(root, "sub")
	aud, a := codec.text(root, "aud")
	granted, g := codec.text(root, "scope")
	issuer, has_issuer := codec.text(root, "iss")
	_, issuer_present := codec.member(root, "iss")
	exp, exp_ok := codec.natural(root, "exp", quoted = true)
	if !exp_ok {exp, exp_ok = codec.natural(root, "exp")}
	now := env.now(env.ctx)
	if !exp_ok || exp > u64(max(i64)) || now <= 0 || i64(exp) <= now || expiry > i64(exp) {return false}
	return s && a && g && sub == expected.subject && aud == expected.client &&
	       same_refresh_scopes(expected.scopes, granted) &&
	       (!issuer_present || has_issuer && issuer == expected.issuer)
}

@(private)
social_refresh :: proc(ctx: rawptr, grant: ^auth.Grant, out: ^auth.Refreshed) -> auth.Refresh_Result {
	peer := (^Social_Provider)(ctx)
	if peer == nil || peer.google == nil || peer.google.now == nil || peer.gate == nil ||
	   !social.gate_active(peer.gate^) {return .Cancelled}
	env := peer.google^
	env.social_gate = peer.gate
	return exchange_refresh(&env, grant, out, grant.scopes, nil)
}

// The family host supplies an approved typed policy and private OAuth client.
// This always uses the existing single loopback listener and PKCE, with manual
// open and no scope override. The original observation fences the final put.
social_sign_in :: proc(env: ^Env, account_env: ^social.Env, approved: social.Policy,
                       config: ^Client_Config, timeout := DEFAULT_TIMEOUT) -> Status {
	info := social.profile_info(approved.profile)
	if env == nil || account_env == nil || env.store == nil || env.store != account_env.store ||
	   env.now == nil || config == nil || info.service != SERVICE || approved.credential != .Bearer ||
	   config.client_id != approved.client || account_env.owner != approved.owner ||
	   timeout < time.Second || timeout > 600 * time.Second || !secret.visible(config.client_id) ||
	   !strings.has_prefix(config.path, "/") || !secret.visible(config.path) ||
	   strings.index_any(config.path, "%?#@") >= 0 || len(config.path) > 1024 {return .Scope_Missing}
	encoded, valid := social.policy_encode(approved, account_env.catalog)
	defer delete(encoded)
	if valid != .Ok {return .Scope_Missing}
	seen, inspected := social.observe(account_env, approved.profile, approved.account)
	defer auth.summary_destroy(&seen)
	if inspected != .Ok && inspected != .Absent {return status_of_acquire(env, inspected)}
	google_env := env^
	google_env.social_gate = &account_env.gate
	accounts := account_env^
	peer := Social_Provider{&google_env, &accounts.gate}
	accounts.provider = social_provider(&peer)
	signin: Sign_In
	defer signin_end(&signin)
	options := Sign_In_Options{account = approved.account, config = config, no_browser = true, timeout = timeout}
	snapshot := Seen{state = seen.state, generation = seen.generation, login = seen.login}
	if status := signin_start(&signin, &google_env, options, info.subject, info.scopes, snapshot); status != .Ok {
		return status
	}
	for {
		done, status := signin_poll(&signin, POLL_SLICE)
		if !done {continue}
		if status != .Ok {return status}
		break
	}
	if status := signin_exchange(&signin); status != .Ok {return status}
	grant := auth.Grant{
		subject = approved.subject,
		client_id = config.client_id,
		client_private = config.client_private,
		scopes = signin.tokens.scopes,
		access = signin.tokens.access,
		refresh_key = signin.tokens.refresh_key,
		expires_at = signin.expires_at,
	}
	observed := auth.Observed{seen.state, seen.generation, seen.login}
	_, stored := social.login(&accounts, approved, grant, observed)
	return .Replaced if stored == .Conflict else status_of_acquire(env, stored)
}
