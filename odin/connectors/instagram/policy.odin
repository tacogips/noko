package instagram

import "core:strings"
import spec "spec"
import sa "../socialauth"

profile :: proc "contextless" (login: spec.Login, role: spec.Role) -> sa.Profile {
 if login != .Facebook && login != .Instagram {return .Invalid}
 switch role {
 case .Reader: return .Instagram_Facebook_Reader if login == .Facebook else .Instagram_Reader
 case .Writer: return .Instagram_Facebook_Writer if login == .Facebook else .Instagram_Writer
 case .Verifier: return .Instagram_Webhook
 case .Invalid: return .Invalid
 }
 return .Invalid
}

origin :: proc "contextless" (login: spec.Login) -> sa.Origin {
 switch login {
 case .Facebook: return .Facebook
 case .Instagram: return .Instagram
 case .Invalid: return .Invalid
 }
 return .Invalid
}

catalog :: proc(p: sa.Profile, audience: sa.Origin, right: sa.Right) -> bool {
 row := spec.get(spec.ID(right.id))
 if row.id == .Invalid || row.name != right.name {return false}
 if p == .Instagram_OEmbed {return row.id == .OEmbed && audience == .Facebook}
 if row.id == .Upload && audience == .Instagram_Upload {
  return audience == .Instagram_Upload && (p == .Instagram_Writer || p == .Instagram_Facebook_Writer)
 }
 if audience != .Instagram && audience != .Facebook {return false}
 login := spec.Login.Facebook if audience == .Facebook else spec.Login.Instagram
 return p == profile(login, row.role)
}

has_scope :: proc(scopes, required: string) -> bool {
 it := scopes
 for it != "" {
  word, _, rest := strings.partition(it, " ")
  if word == required {return true}
  it = rest
 }
 return false
}

messaging_scopes :: proc(login: spec.Login, scopes: string, private_reply: bool) -> bool {
 if login == .Facebook {
  if !has_scope(scopes, "instagram_basic") {return false}
  if private_reply {
   return has_scope(scopes, "instagram_manage_comments") && has_scope(scopes, "pages_read_engagement")
  }
  return has_scope(scopes, "instagram_manage_messages") && has_scope(scopes, "pages_manage_metadata")
 }
 if login == .Instagram {
  return has_scope(scopes, "instagram_business_basic") &&
   has_scope(scopes, "instagram_business_manage_comments" if private_reply else "instagram_business_manage_messages")
 }
 return false
}

scopes_allow :: proc(p: sa.Profile, audience: sa.Origin, kind: sa.Credential_Kind,
                    right: sa.Right, scopes: string) -> bool {
 if !catalog(p, audience, right) || !sa.profile_audience(p, audience, kind) {return false}
 if kind == .Webhook_Secret || kind == .Application {return scopes == ""}
 if kind != .Bearer {return false}
 facebook := p == .Instagram_Facebook_Reader || p == .Instagram_Facebook_Writer
 login := spec.Login.Facebook if facebook else spec.Login.Instagram
 id := spec.ID(right.id)
 #partial switch id {
 case .Conversations_List, .Conversations_Find, .Conversation_Find, .Messages_List, .Messages_Get,
      .User_Profile, .Messaging_Profile, .Ice_Breakers_Get, .Persistent_Menu_Get,
      .Quick_Replies, .Button, .Ice_Breakers_Set, .Persistent_Menu_Set:
  return messaging_scopes(login, scopes, false)
 case .Send:
  // Exact recipient action is checked again against the sealed JSON input.
  return messaging_scopes(login, scopes, false) || messaging_scopes(login, scopes, true)
 case .Create, .Upload, .Publish:
  return has_scope(scopes, "instagram_basic" if facebook else "instagram_business_basic") &&
         has_scope(scopes, "instagram_content_publish" if facebook else "instagram_business_content_publish")
 case .Reply, .Hide, .Delete:
  return has_scope(scopes, "instagram_basic" if facebook else "instagram_business_basic") &&
         has_scope(scopes, "instagram_manage_comments" if facebook else "instagram_business_manage_comments")
 case .Subscribe, .Unsubscribe, .Subscriptions_List:
  return has_scope(scopes, "instagram_basic" if facebook else "instagram_business_basic") &&
         has_scope(scopes, "pages_manage_metadata" if facebook else "instagram_business_manage_messages")
 }
 return has_scope(scopes, "instagram_basic" if facebook else "instagram_business_basic")
}
