package instagram

import "core:crypto/hash"
import auth "../auth"
import sa "../socialauth"
import soc "../soceffects"
import spec "spec"

frame :: proc(h: ^hash.Context, value: []u8) {
 size := u64le(len(value))
 hash.update(h, mem_bytes(&size))
 hash.update(h, value)
}

@(private)
mem_bytes :: proc(value: ^u64le) -> []u8 {
 return ([^]u8)(value)[:size_of(u64le)]
}

frame_text :: proc(h: ^hash.Context, value: string) {frame(h, transmute([]u8)value)}

finish :: proc(h: ^hash.Context) -> soc.Digest {
 result: soc.Digest
 hash.final(h, result[:])
 return result
}

digest :: proc(domain: string, values: ..string) -> soc.Digest {
 h: hash.Context
 hash.init(&h, .SHA256)
 frame_text(&h, domain)
 for value in values {frame_text(&h, value)}
 return finish(&h)
}

identity_matches :: proc(a, b: sa.Identity) -> bool {
 return a.issuer != "" && a.subject != "" && a.client != "" &&
        a.issuer == b.issuer && a.subject == b.subject && a.client == b.client
}

access_of :: proc(env: ^sa.Env, id: spec.ID, account: string, login: spec.Login,
                  selection: spec.Selection, primary: ^sa.Binding, auxiliary: ^sa.Binding,
                  rights: soc.Digest) -> (soc.Access, bool) {
 if env == nil || primary == nil || !primary.valid || rights == {} {return {}, false}
 source := sa.binding_identity(primary)
 if source.subject != selection.values[.Target_Account] || source.client == "" {return {}, false}
 h: hash.Context
 hash.init(&h, .SHA256)
 frame_text(&h, "noko.instagram.generations.v1")
 frame_binding(&h, sa.binding_snapshot(primary))
 if auxiliary != nil {
  if !auxiliary.valid || !identity_matches(source, sa.binding_identity(auxiliary)) {return {}, false}
  frame_binding(&h, sa.binding_snapshot(auxiliary))
 }
 return {family = .Instagram, operation = u16(id),
  owner = digest("noko.instagram.owner.v1", env.owner, account, graph_host(login), source.issuer, source.subject, source.client),
  rights = rights, generation = finish(&h)}, true
}

@(private)
frame_binding :: proc(h: ^hash.Context, binding: auth.Policy_Binding) {
 login := binding.login
 generation := u64le(binding.generation)
 frame(h, login[:])
 frame(h, mem_bytes(&generation))
 frame_text(h, binding.subject)
 frame_text(h, binding.policy)
}

binding_digest :: proc(binding: auth.Policy_Binding) -> soc.Digest {
 if binding == {} {return {}}
 h: hash.Context
 hash.init(&h, .SHA256)
 frame_text(&h, "noko.instagram.binding.v1")
 frame_binding(&h, binding)
 return finish(&h)
}

login_text :: proc(login: spec.Login) -> string {
 switch login {
 case .Facebook: return "facebook"
 case .Instagram: return "instagram"
 case .Invalid: return ""
 }
 return ""
}
