package metamarketing

import "core:mem"
import "core:slice"
import "core:strconv"
import "core:strings"
import auth "../auth"
import secret "../secret"
import effects "../soceffects"
import social "../socialauth"
import transport "../transport"
import spec "spec"

// Private setup uses the supplied token both as the debugger's credential
// and as the token being verified. The Graph API decides whether that token
// has debugger authority. No unrelated app credential is substituted.
Provider :: struct {
    gate: ^social.Gate,
    cancel: ^transport.Cancel,
    test: ^transport.Test_Setup,
}

provider :: proc(config: ^Provider) -> social.Provider {return {ctx = config, verify = verify_login}}

@(private)
DEBUG_PATH :: "/v25.0/debug_token"

@(private)
Verification :: struct {
    provider: ^Provider,
    expected: social.Identity,
    credential, protected_target: secret.Secret,
    expiry: i64,
    checked: bool,
}

@(private)
verify_login :: proc(user: rawptr, expected: social.Identity, kind: social.Credential_Kind,
                     token: secret.Secret, expires_at: i64) -> bool {
    setup := (^Provider)(user)
    if setup == nil || setup.gate == nil || !social.gate_active(setup.gate^) || kind != .Bearer ||
       expected.issuer != spec.ORIGIN || !spec.numeric(expected.subject) || !spec.numeric(expected.client) ||
       token == nil || expires_at < 0 || !social.scope_set(expected.scopes) {return false}
    raw := secret.expose(token)
    prefix :: DEBUG_PATH+"?input_token="
    if len(raw) == 0 || len(raw) > (secret.MAX_BYTES-len(prefix))/3 {return false}
    scratch, err := make([]u8, len(prefix)+len(raw)*3, context.allocator)
    if err != nil {return false}
    defer delete(scratch)
    defer mem.zero_explicit(raw_data(scratch), len(scratch))
    n := copy(scratch, prefix)
    digits := "0123456789ABCDEF"
    for c in transmute([]u8)raw {
        if c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '_' || c == '-' {
            scratch[n] = c
            n += 1
        } else {
            scratch[n], scratch[n+1], scratch[n+2] = '%', digits[c>>4], digits[c&15]
            n += 3
        }
    }
    target, valid := secret.make_secret(string(scratch[:n]))
    if !valid {return false}
    defer secret.destroy(&target)
    check := Verification{provider = setup, expected = expected, credential = token,
                          protected_target = target, expiry = expires_at}
    ctx := effects.Context{
        user = &check, cancel = setup.cancel, deadline = setup.gate.deadline,
        live = verification_live, authorize = verification_authorize, test_transport = setup.test,
    }
    access := verification_access(&check)
    result, _ := effects.read_pages(&ctx, access, DEBUG_PATH,
                                    {pages = 1, bytes = 64*1024, items = 1, cursor_bytes = 128},
                                    verification_build, verification_decode, context.allocator)
    return result.category == .Complete && check.checked
}

@(private)
verification_access :: proc(v: ^Verification) -> effects.Access {
    return {.Meta_Marketing, u16(spec.ID.Graph_Get),
            seal("noko.meta.token-subject.v1", v.expected.issuer, v.expected.subject, v.expected.client),
            sha("noko.meta.login.debug_token.v1"), sha(v.expected.scopes)}
}

@(private)
verification_live :: proc(user: rawptr) -> bool {
    check := (^Verification)(user)
    return social.gate_active(check.provider.gate^)
}

@(private)
verification_authorize :: proc(user: rawptr, request: effects.Authorization) -> bool {
    check := (^Verification)(user)
    if request.access != verification_access(check) {return false}
    switch request.point {
    case .Read, .Before_Send, .Publish:
        return request.http_authority == "" ||
               (request.http_authority == spec.HOST && request.http_target == DEBUG_PATH && request.method == .GET)
    case .Invalid, .Preview, .Apply, .Reconcile, .Status: return false
    }
    return false
}

@(private)
verification_build :: proc(user: rawptr, cursor: string, _: mem.Allocator) -> (effects.Wire, bool) {
    v := (^Verification)(user)
    if cursor != DEBUG_PATH {return {}, false}
    limits := transport.default_limits()
    limits.body = 64*1024
    return {method = .GET, authority = spec.HOST, target = DEBUG_PATH,
            sealed_target = v.protected_target, limits = limits,
            credential = effects.Credential{spec.HOST, "Authorization", "Bearer ", v.credential}}, true
}

@(private)
verification_decode :: proc(user: rawptr, reply: ^effects.Response, a: mem.Allocator) -> (effects.Page, bool) {
    v := (^Verification)(user)
    root, parsed := effects.decode_json(string(reply.body), effects.json_bounds(64*1024), a)
    if parsed != .Valid || root.kind != .Object {return {}, false}
    data, has_data := effects.json_member(root, "data")
    if !has_data || data.kind != .Object {return {}, false}
    active, active_ok := effects.json_member(data, "is_valid")
    subject, subject_ok := effects.json_member(data, "user_id")
    client, client_ok := effects.json_member(data, "app_id")
    expiry, expiry_ok := effects.json_member(data, "expires_at")
    scopes, scopes_ok := effects.json_member(data, "scopes")
    kind, kind_ok := effects.json_member(data, "type")
    if !active_ok || active.kind != .Bool || !active.flag ||
       !subject_ok || subject.kind != .String || subject.text != v.expected.subject ||
       !client_ok || client.kind != .String || client.text != v.expected.client ||
       !expiry_ok || expiry.kind != .Number || !scopes_ok || scopes.kind != .Array ||
       !kind_ok || kind.kind != .String || (kind.text != "USER" && kind.text != "SYSTEM_USER") {
        return {}, false
    }
    expires, integer := strconv.parse_i64(expiry.text, 10)
    if !integer || expires != v.expiry {return {}, false}
    values, err := make([]string, len(scopes.items), a)
    if err != nil {return {}, false}
    for node, i in scopes.items {
        if node.kind != .String || node.text == "" || strings.contains(node.text, " ") {return {}, false}
        values[i] = node.text
    }
    slice.sort(values)
    set, join_error := strings.join(values, " ", a)
    if join_error != nil || set != v.expected.scopes {return {}, false}
    v.checked = true
    return {items = 1}, true
}

// The policy and provider are supplied by the trusted local setup path.
import_account :: proc(env: ^social.Env, profile: social.Profile, alias, policy: string,
                       token: secret.Secret, expires_at: i64, a: mem.Allocator) -> auth.Status {
    if env == nil || social.profile_info(profile).family != .Meta_Marketing {return .Invalid}
    approved, decoded := social.policy_decode(policy, env.owner, catalog, a)
    defer social.policy_destroy(&approved, a)
    if decoded != .Ok {return decoded}
    if approved.account != alias || approved.profile != profile || approved.issuer != spec.ORIGIN {
        return .Conflict
    }
    current, status := social.observe(env, profile, alias)
    defer auth.summary_destroy(&current)
    if status != .Ok && status != .Absent {return status}
    _, stored := social.login(env, approved,
        {subject = approved.subject, scopes = approved.scopes, client_id = approved.client,
         access = token, expires_at = expires_at}, {current.state, current.generation, current.login})
    return stored
}
