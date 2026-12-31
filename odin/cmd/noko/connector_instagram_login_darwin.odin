package main

import "core:strings"
import "core:sys/posix"
import auth "../../connectors/auth"
import ig "../../connectors/instagram"
import spec "../../connectors/instagram/spec"
import sa "../../connectors/socialauth"
import secret "../../connectors/secret"
import soc "../../connectors/soceffects"

@(private)
Instagram_Import :: struct {
 identity: sa.Identity,
 kind: sa.Credential_Kind,
 policy, access: soc.Digest,
 expires: i64,
 attestation: []u8,
}

@(private)
instagram_policy :: proc(policy: sa.Policy) -> bool {
 if sa.profile_info(policy.profile).family != .Instagram ||
    !sa.profile_audience(policy.profile, policy.origin, policy.credential) ||
    !spec.identifier(policy.subject) {return false}
 issuer := sa.origin_text(policy.origin)
 #partial switch policy.origin {
 case .Instagram_Upload:
  if len(policy.rights) != 1 || policy.rights[0].id != sa.Operation(spec.ID.Upload) {return false}
  issuer = sa.origin_text(.Facebook if policy.profile == .Instagram_Facebook_Writer else .Instagram)
 case .Facebook:
  if policy.profile == .Instagram_OEmbed &&
     (policy.issuer == sa.origin_text(.Facebook) || policy.issuer == sa.origin_text(.Instagram)) {
   issuer = policy.issuer
  }
 case .Instagram:
 case: return false
 }
 if policy.credential == .Webhook_Secret && len(policy.rights) != 1 {return false}
 if issuer == "" || policy.issuer != issuer {return false}
 for right in policy.rights {
  if !ig.scopes_allow(policy.profile, policy.origin, policy.credential, right, policy.scopes) {return false}
 }
 return true
}

@(private)
instagram_attested :: proc(h: ^Instagram_Local, bytes: []u8, policy, access: soc.Digest, expires: i64) -> bool {
 payload, signed := instagram_signed(h, .Credential, bytes)
 if !signed {return false}
 decoder := ig.Record_Decoder{remaining = payload}
 if string(ig.take_field(&decoder)) != "noko.instagram.credential.v1" ||
    ig.take_digest(&decoder) != policy ||
    !instagram_digest_matches(ig.take_digest(&decoder), access) {return false}
 expiry := ig.take_number(&decoder)
 issued := ig.take_number(&decoder)
 until := ig.take_number(&decoder)
 now := h.auth_env.now(h.auth_env.clock_ctx)
 return ig.record_done(decoder) && now > 0 && expires >= 0 && expiry == u64(expires) &&
        issued > 0 && issued <= u64(now) && u64(now) < until && until <= u64(max(i64)) &&
        (expiry == 0 || until <= expiry)
}

@(private)
instagram_verified_leaf :: proc(out: []u8, policy, access: soc.Digest) -> cstring {
 policy, access := policy, access
 if len(out) < 130 {return nil}
 _ = ig.record_leaf(out, "", policy[:])
 return cstring(raw_data(out)) if ig.record_leaf(out[64:], "-", access[:]) != nil else nil
}

@(private)
instagram_provider_verify :: proc(user: rawptr, expected: sa.Identity, kind: sa.Credential_Kind,
                                  token: secret.Secret, expires: i64) -> bool {
 h := (^Instagram_Local)(user)
 candidate := h.importing
 if candidate == nil || !sa.gate_active(h.auth_env.gate) || expected != candidate.identity ||
    token == nil || kind != candidate.kind || expires != candidate.expires {return false}
 value := ig.sha256(transmute([]u8)secret.expose(token))
 return instagram_digest_matches(value, candidate.access) &&
        instagram_attested(h, candidate.attestation, candidate.policy, value, expires)
}

@(private)
instagram_private_login :: proc(user: rawptr, profile: sa.Profile, account: string) -> auth.Status {
 h := (^Instagram_Local)(user)
 if !h.login_enabled || h.importing != nil || !auth.valid_name(account) ||
    !sa.gate_live(h.auth_env.gate) {return .Invalid}
 imports := ig.private_dir(h.dir, "imports")
 if imports < 0 {return .Unsafe}
 name: [256]u8
 copy(name[:], account)
 leaf := cstring(&name[0])
 dir := ig.private_dir(imports, leaf)
 if dir < 0 {
  _ = posix.close(imports)
  return .Unsafe
 }
 policy_buffer: [sa.POLICY_BYTES]u8
 expiry_buffer: [32]u8
 token_buffer: [secret.MAX_BYTES]u8
 attestation_buffer: [1024]u8
 defer ig.wipe(token_buffer[:])
 policy_bytes, policy_ok := ig.read_private(dir, "policy", policy_buffer[:])
 expiry_bytes, expiry_ok := ig.read_private(dir, "expires-at", expiry_buffer[:])
 token_bytes, token_ok := ig.read_private(dir, "access", token_buffer[:])
 signed, signed_ok := ig.read_private(dir, "attestation", attestation_buffer[:])
 attached := ig.directory_current(h.dir, imports, "imports") && ig.directory_current(imports, dir, leaf)
 dir_closed := posix.close(dir) == .OK
 imports_closed := posix.close(imports) == .OK
 if !policy_ok || !expiry_ok || !token_ok || !signed_ok || !attached || !dir_closed || !imports_closed {
  return .Unsafe
 }
 expires, decimal := spec.decimal(strings.trim_space(string(expiry_bytes)))
 if !decimal || expires > u64(max(i64)) || !secret.visible(string(token_bytes)) {return .Invalid}
 policy, decoded := sa.policy_decode(string(policy_bytes), h.auth_env.owner, ig.catalog, h.allocator)
 defer sa.policy_destroy(&policy, h.allocator)
 if decoded != .Ok {return decoded}
 if policy.profile != profile || policy.account != account || !instagram_policy(policy) {return .Conflict}
 canonical, encoded := sa.policy_encode(policy, ig.catalog, h.allocator)
 if encoded != .Ok {return encoded}
 defer delete(canonical, h.allocator)
 if canonical != string(policy_bytes) {return .Conflict}
 candidate := Instagram_Import{
  identity = {policy.issuer, policy.subject, policy.client, policy.scopes},
  kind = policy.credential, policy = ig.sha256(policy_bytes), access = ig.sha256(token_bytes),
  expires = i64(expires), attestation = signed,
 }
 if !instagram_attested(h, signed, candidate.policy, candidate.access, candidate.expires) {return .Conflict}
 token, copied := secret.make_secret(string(token_bytes), h.allocator)
 if !copied {return .Memory}
 defer secret.destroy(&token)
 current, observed := sa.observe(&h.auth_env, profile, account)
 defer auth.summary_destroy(&current)
 if observed != .Ok && observed != .Absent {return observed}
 verified := ig.private_dir(h.dir, "verified", true)
 if verified < 0 {return .Unsafe}
 cache_name: [130]u8
 scratch: [1024]u8
 kept := ig.retain_private(verified, instagram_verified_leaf(cache_name[:], candidate.policy, candidate.access),
                          signed, scratch[:]) && ig.directory_current(h.dir, verified, "verified")
 if posix.close(verified) != .OK || !kept {return .Unsafe}
 // lifetime: socialauth calls Verify synchronously before installing this grant.
 h.importing = &candidate
 defer h.importing = nil
 _, status := sa.login(&h.auth_env, policy, {
  subject = policy.subject, client_id = policy.client, scopes = policy.scopes,
  access = token, expires_at = candidate.expires,
 }, {current.state, current.generation, current.login})
 return status
}

@(private)
instagram_lease_verified :: proc(user: rawptr, binding: ^sa.Binding, lease: ^sa.Lease) -> bool {
 h := (^Instagram_Local)(user)
 token := sa.lease_secret(lease)
 if token == nil || !binding.valid || !instagram_local_live(h) {return false}
 policy_bytes := sa.binding_snapshot(binding).policy
 policy, decoded := sa.policy_decode(policy_bytes, h.auth_env.owner, ig.catalog, h.allocator)
 defer sa.policy_destroy(&policy, h.allocator)
 if decoded != .Ok || !instagram_policy(policy) {return false}
 policy_hash := ig.sha256(transmute([]u8)policy_bytes)
 access_hash := ig.sha256(transmute([]u8)secret.expose(token))
 verified := ig.private_dir(h.dir, "verified")
 if verified < 0 {return false}
 leaf: [130]u8
 buffer: [1024]u8
 bytes, read := ig.read_private(verified, instagram_verified_leaf(leaf[:], policy_hash, access_hash), buffer[:], true)
 checked := read && ig.directory_current(h.dir, verified, "verified")
 return posix.close(verified) == .OK && checked &&
        instagram_attested(h, bytes, policy_hash, access_hash, binding.summary.expires_at)
}
