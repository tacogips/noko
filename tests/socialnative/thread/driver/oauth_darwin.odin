package main

import auth "../../../../odin/connectors/auth"
import secret "../../../../odin/connectors/secret"
import accounts "../../../../odin/connectors/socialauth"
import effects "../../../../odin/connectors/soceffects"
import native "../../../../odin/connectors/thread"
import spec "../../../../odin/connectors/thread/spec"

EXCHANGE_RIGHT :: accounts.Right{accounts.Operation(spec.ID.Oauth_Exchange), "oauth-exchange"}
EXCHANGE_REDIRECT :: "https://example.test/callback"

Exchange_Sink :: struct {
	env: ^accounts.Env,
	policy: ^accounts.Policy,
	prior: auth.Observed,
	writes: int,
}

store_exchange :: proc(user: rawptr, token: native.Token_Result) -> bool {
	sink := (^Exchange_Sink)(user)
	if token.subject != "100" || token.expires_in != 1000 ||
	   secret.expose(token.access) != "fixture-exchanged" || sink.writes != 0 {return false}
	_, result := accounts.login(sink.env, sink.policy^, {
		subject = sink.policy.subject, scopes = sink.policy.scopes, client_id = sink.policy.client,
		access = token.access, expires_at = clock(nil) + i64(token.expires_in),
	}, sink.prior)
	if result != .Ok {return false}
	sink.writes += 1
	return true
}

exchange :: proc(host: ^native.Host, selection: spec.Invocation, mode: string) -> effects.Category {
	verifier_size: int
	switch mode {
	case "oauth-42": verifier_size = 42
	case "oauth-43": verifier_size = 43
	case "oauth-128": verifier_size = 128
	case "oauth-129": verifier_size = 129
	case: fail("fixture verifier size")
	}
	bytes: [129]u8
	for &byte in bytes {byte = 'a'}
	verifier, verifier_ok := secret.make_secret(string(bytes[:verifier_size]))
	if !verifier_ok {fail("fixture verifier")}
	defer secret.destroy(&verifier)
	code, code_ok := secret.make_secret("fixture-code")
	if !code_ok {fail("fixture code")}
	defer secret.destroy(&code)
	client, client_ok := secret.make_secret("fixture-client-secret")
	if !client_ok {fail("fixture client secret")}
	defer secret.destroy(&client)

	env := host.accounts
	before, before_status := accounts.observe(env, .Threads_Writer, selection.account)
	if before_status != .Ok {fail("fixture initial account")}
	defer auth.summary_destroy(&before)
	policy, decoded := accounts.policy_decode(before.policy, env.owner, native.catalog)
	if decoded != .Ok {fail("fixture policy")}
	defer accounts.policy_destroy(&policy)
	sink := Exchange_Sink{env = env, policy = &policy, prior = {before.state, before.generation, before.login}}
	out: [1024]u8
	length, result := native.credentials(host, selection, {
		redirect = EXCHANGE_REDIRECT, verifier = verifier, code = code, client_secret = client,
	}, store_exchange, &sink, out[:], context.allocator)
	if length != 0 || out != {} {fail("credential escaped the private sink")}

	after, after_status := accounts.observe(env, .Threads_Writer, selection.account)
	if after_status != .Ok {fail("fixture account after exchange")}
	defer auth.summary_destroy(&after)
	if result != .Complete {
		if sink.writes != 0 || (auth.Observed{after.state, after.generation, after.login}) != sink.prior {
			fail("refused exchange changed storage")
		}
		return result
	}
	if sink.writes != 1 || after.generation != before.generation + 1 {fail("exchange was not stored once")}
	binding, bound := accounts.bind(env, {
		.Threads_Writer, .Threads, .Bearer, selection.account, EXCHANGE_RIGHT, EXCHANGE_RIGHT, "", "",
		{spec.WIRE_BYTES, spec.RESPONSE_BYTES, 0, 1, 120},
	})
	if bound != .Ok {fail("stored exchange binding")}
	defer accounts.binding_destroy(&binding)
	lease, leased := accounts.lease(env, &binding)
	if leased != .Ok {fail("stored exchange lease")}
	defer accounts.lease_destroy(&lease)
	if secret.expose(accounts.lease_secret(&lease)) != "fixture-exchanged" {fail("stored exchange token")}
	return result
}
