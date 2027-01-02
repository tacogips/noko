package x

import "core:crypto/ed25519"
import "core:crypto/hash"
import "core:mem"
import auth "../auth"
import sa "../socialauth"
import secret "../secret"
import soc "../soceffects"
import "spec"

Account_Pin :: [ed25519.PUBLIC_KEY_SIZE]u8

Account_Proof :: struct {
	expires_at, valid_until: i64,
	signature: [ed25519.SIGNATURE_SIZE]u8,
}

ACCOUNT_PROOF_SECONDS :: 300

// Sign this 32-byte digest with an independently provisioned verifier key.
// The verifier must first check the actual X issuer, audience, client,
// principal, role, scopes and product rights of the supplied credentials.
account_attestation_digest :: proc(verb: sa.Auth_Verb, canonical_policy: string, prior: auth.Observed,
                                   access, refresh: secret.Secret, proof: Account_Proof) -> soc.Digest {
	if verb != .Login && verb != .Refresh {return {}}
	if len(canonical_policy) == 0 || len(canonical_policy) > sa.POLICY_BYTES || access == nil ||
	   proof.expires_at < 0 || proof.valid_until <= 0 {return {}}
	h: hash.Context
	digest_init(&h, "noko.x.private-account-attestation.v1")
	frame(&h, "login" if verb == .Login else "refresh")
	frame(&h, canonical_policy)
	frame_number(&h, u64(prior.state))
	frame_number(&h, prior.generation)
	login := ([16]u8)(prior.login)
	frame_bytes(&h, login[:])
	frame_number(&h, u64(proof.expires_at))
	frame_number(&h, u64(proof.valid_until))
	frame(&h, secret.expose(access))
	frame(&h, secret.expose(refresh))
	digest := finish(&h)
	// The hash state can contain final partial blocks of the protected input.
	mem.zero_explicit(&h, size_of(h))
	return digest
}

@(private)
Verified_Account :: struct {
	env: ^sa.Env,
	policy: string,
	identity: sa.Identity,
	credential: sa.Credential_Kind,
	access, refresh: secret.Secret,
	proof: Account_Proof,
}

@(private)
account_verify :: proc(user: rawptr, expected: sa.Identity, kind: sa.Credential_Kind,
                       credential: secret.Secret, expires_at: i64) -> bool {
	proof := (^Verified_Account)(user)
	return sa.gate_active(proof.env.gate) && proof.env.now(proof.env.clock_ctx) <= proof.proof.valid_until &&
		expected == proof.identity && kind == proof.credential &&
		expires_at == proof.proof.expires_at && credential != nil &&
		secret.expose(credential) == secret.expose(proof.access)
}

@(private)
account_rotate :: proc(user: rawptr, previous: ^auth.Grant, out: ^auth.Refreshed) -> auth.Refresh_Result {
	proof := (^Verified_Account)(user)
	if !sa.gate_active(proof.env.gate) {return .Cancelled}
	if proof.credential != .Bearer || previous.policy != proof.policy || previous.refresh_key == nil ||
	   proof.env.now(proof.env.clock_ctx) > proof.proof.valid_until ||
	   secret.expose(previous.access) == secret.expose(proof.access) {return .Failed}
	token, copied := secret.make_secret(secret.expose(proof.access))
	if !copied {return .Failed}
	rotated: secret.Secret
	if proof.refresh != nil {
		rotated, copied = secret.make_secret(secret.expose(proof.refresh))
		if !copied {secret.destroy(&token); return .Failed}
	}
	out^ = {token, rotated, proof.proof.expires_at}
	return .Ok
}

// The host supplies the independent pin. All strings and secrets are borrowed
// synchronously. Only observed, independently attested credentials can reach
// the shared protected store. Refresh preserves the exact prior policy.
account_apply :: proc(env: ^sa.Env, pin: Account_Pin, verb: sa.Auth_Verb, profile: sa.Profile,
                      alias, canonical_policy: string, access, refresh: secret.Secret,
                      proof: Account_Proof) -> auth.Status {
	if env == nil || env.now == nil || env.catalog == nil || env.scopes_allow == nil ||
	   sa.profile_info(profile).family != .X || !auth.valid_name(alias) || pin == {} ||
	   (verb != .Login && verb != .Refresh) || access == nil ||
	   !secret.visible(secret.expose(access)) || !secret.visible(secret.expose(refresh)) {return .Invalid}
	if !sa.gate_live(env.gate) {return .Cancelled}
	policy, decoded := sa.policy_decode(canonical_policy, env.owner, env.catalog)
	defer sa.policy_destroy(&policy)
	if decoded != .Ok {return decoded}
	if policy.profile != profile || policy.account != alias {return .Conflict}
	if policy.origin == .X_Legacy_Upload {
		if policy.issuer != sa.origin_text(.X) && policy.issuer != sa.origin_text(.Twitter) {return .Conflict}
	} else if (policy.origin != .X && policy.origin != .Twitter) ||
	          policy.issuer != sa.origin_text(policy.origin) {return .Conflict}

	now := env.now(env.clock_ctx)
	if now <= 0 || proof.valid_until <= now || proof.valid_until - now > ACCOUNT_PROOF_SECONDS ||
	   (proof.expires_at != 0 && proof.expires_at <= now) {return .Conflict}
	if profile != .X_App && (!spec.digits(policy.subject, 19) || policy.subject[0] == '0') {return .Conflict}

	#partial switch policy.credential {
	case .Bearer:
		if profile == .X_App || proof.expires_at == 0 {return .Conflict}
	case .OAuth1:
		parts, valid := oauth1_parts(access)
		if profile == .X_App || !valid || parts[0] != policy.client || refresh != nil {return .Conflict}
	case .Application:
		if profile != .X_App || refresh != nil {return .Conflict}
	case: return .Conflict
	}
	for right in policy.rights {
		if !account_scope_requirements(profile, policy.origin, policy.credential, right, policy.scopes) ||
		   !env.scopes_allow(profile, policy.origin, policy.credential, right, policy.scopes) {return .Conflict}
	}
	before, observed := sa.observe(env, profile, alias)
	defer auth.summary_destroy(&before)
	if observed != .Ok && (verb != .Login || observed != .Absent) {return observed}
	if verb == .Refresh && (policy.credential != .Bearer || before.state != .Active ||
	                       before.policy != canonical_policy) {return .Conflict}
	digest := account_attestation_digest(verb, canonical_policy, {before.state, before.generation, before.login},
	                                     access, refresh, proof)
	public: ed25519.Public_Key
	pin := pin
	proof := proof
	if digest == {} || !ed25519.public_key_set_bytes(&public, pin[:]) ||
	   !ed25519.verify(&public, digest[:], proof.signature[:]) {return .Conflict}
	verified := Verified_Account{
		env = env, policy = canonical_policy, identity = {policy.issuer, policy.subject, policy.client, policy.scopes},
		credential = policy.credential, access = access, refresh = refresh, proof = proof,
	}
	bound := env^
	bound.provider = {&verified, account_verify, account_rotate}
	if verb == .Refresh {
		return sa.refresh(&bound, profile, alias, {before.subject, before.policy, before.login, before.generation})
	}
	_, status := sa.login(&bound, policy,
		{subject = policy.subject, client_id = policy.client, scopes = policy.scopes,
		 access = access, refresh_key = refresh, expires_at = proof.expires_at},
		{before.state, before.generation, before.login})
	return status
}
