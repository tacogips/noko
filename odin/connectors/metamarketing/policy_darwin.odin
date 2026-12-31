package metamarketing

import "core:crypto/hash"
import "core:mem"
import "core:strings"
import auth "../auth"
import social "../socialauth"
import effects "../soceffects"
import spec "spec"

profile :: proc(role: spec.Role) -> social.Profile {
    switch role {
    case .Reader: return .Meta_Reader
    case .Writer: return .Meta_Writer
    case .Deleter: return .Meta_Deleter
    case .Invalid: return .Invalid
    }
    return .Invalid
}

catalog :: proc(selected: social.Profile, origin: social.Origin, right: social.Right) -> bool {
    row := spec.get(spec.ID(right.id))
    return row.id != .Invalid && row.effect != .Local_Write &&
           origin == .Facebook && selected == profile(row.role) && right.name == row.name
}

scopes_allow :: proc(selected: social.Profile, origin: social.Origin,
                     credential: social.Credential_Kind, right: social.Right, scopes: string) -> bool {
    if credential != .Bearer || !catalog(selected, origin, right) {return false}
    rest := scopes
    for scope in strings.split_iterator(&rest, " ") {
        if scope == "ads_management" || (scope == "ads_read" && selected == .Meta_Reader) {return true}
    }
    return false
}

need :: proc(id: spec.ID, account, grant, target, root: string, limits: social.Limits) -> (social.Need, bool) {
    row := spec.get(id)
    if !auth.valid_name(account) || row.id == .Invalid || grant != row.name {return {}, false}
    right := social.Right{social.Operation(id), row.name}
    p := profile(row.role)
    if !catalog(p, .Facebook, right) {return {}, false}
    return {p, .Facebook, .Bearer, account, right, right, target, root, limits}, true
}

// Length framing keeps independent rights, policy and operand fields from
// sharing a commitment when they contain separators.
seal :: proc(domain: string, fields: ..string) -> Digest {
    h: hash.Context
    hash.init(&h, .SHA256)
    seal_field(&h, domain)
    for field in fields {seal_field(&h, field)}
    result: Digest
    hash.final(&h, result[:])
    return result
}

@(private)
seal_field :: proc(h: ^hash.Context, text: string) {
    length := u64le(len(text))
    hash.update(h, (cast([^]u8)&length)[:8])
    hash.update(h, transmute([]u8)text)
}

access_of :: proc(binding: ^social.Binding, target, file, assertion: string) -> effects.Access {
    if binding == nil || !binding.valid {return {}}
    bound := social.binding_snapshot(binding)
    identity := social.binding_identity(binding)
    gen := u64le(bound.generation)
    return {
        family = .Meta_Marketing,
        operation = u16(binding.need.right.id),
        owner = seal("noko.meta.owner.v1", binding.need.account, bound.subject, identity.issuer, identity.subject, identity.client),
        rights = seal("noko.meta.rights.v1", binding.need.right.name, target, file, assertion),
        generation = seal("noko.meta.generation.v1", bound.policy,
                          string((cast([^]u8)&bound.login)[:size_of(auth.Login)]),
                          string((cast([^]u8)&gen)[:8])),
    }
}

bind_account :: proc(env: ^social.Env, request: social.Need, allocator: mem.Allocator) -> (social.Binding, auth.Status) {
    if env == nil {return {}, .Invalid}
    scoped := env^
    scoped.catalog, scoped.scopes_allow = catalog, scopes_allow
    return social.bind(&scoped, request, allocator)
}
