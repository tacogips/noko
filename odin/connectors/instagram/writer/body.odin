package instagram_writer

import "core:mem"
import "core:slice"
import ig ".."
import spec "../spec"
import soc "../../soceffects"

// Re-encode the validated operation schema into the caller’s arena.
body :: proc(view: spec.Write, payload: []u8, scopes: string, features: Features,
             allocator: mem.Allocator, required: ^Features = nil) -> ([]u8, string, bool) {
 if spec.validate(view.id, view) != .Ok || len(payload) > spec.JSON_LIMIT {return nil, "", false}
 if view.id == .Delete || view.id == .Unsubscribe {
  return nil, "", len(payload) == 0
 }
 out, ok := ig.storage(spec.JSON_LIMIT, allocator)
 if !ok {return nil, "", false}
 kind := "application/x-www-form-urlencoded"
 started := false
 if view.id == .Subscribe {
  if len(payload) != 0 {return nil, "", false}
  names: [128]u8
  list := ig.Buffer{bytes = names[:]}
  fields := view.selection.fields
  for field, i in fields[:view.selection.field_count] {
   if i > 0 {ig.byte(&list, ',')}
   ig.put(&list, field)
  }
  if list.failed {return nil, "", false}
  ig.param(&out, &started, "subscribed_fields", ig.text(&list), 0)
  return out.bytes[:out.used], kind, !out.failed
 }
 root, decoded := soc.decode_json(string(payload), soc.json_bounds(spec.JSON_LIMIT), allocator)
 if decoded != .Valid || root.kind != .Object {return nil, "", false}
 field, wire_field: string
 #partial switch view.id {
 case .Create: if !create_valid(root) {return nil, "", false}
 case .Publish:
  if !shape(root, {"creation_id"}) || str(root, "creation_id") != view.selection.values[.Creation_Id] {return nil, "", false}
 case .Reply: if !shape(root, {"message"}) || str(root, "message") == "" {return nil, "", false}
 case .Hide:
  if len(root.keys) != 0 {return nil, "", false}
  ig.put(&out, "hide=true")
  return out.bytes[:out.used], kind, true
 case .Shopping_Appeal:
  if !shape(root, {"product_id", "reason"}) || !spec.identifier(str(root, "product_id")) || str(root, "reason") == "" {
   return nil, "", false
  }
 case .Send:
  if !send_valid(root, view, scopes, features) {return nil, "", false}
  if required != nil {
   message, _ := member(root, "message")
   attachment, _ := member(message, "attachment")
   required^ = {human_agent = has(root, "tag"), owned_messaging_media = str(attachment, "type") == "MEDIA_SHARE"}
  }
  sorted_json(&out, root, allocator)
  return out.bytes[:out.used], "application/json", !out.failed
 case .Shopping_Tags: field, wire_field = "tags", "updated_tags"
 case .Quick_Replies: field = "replies"
 case .Button: field = "buttons"
 case .Ice_Breakers_Set: field, wire_field = "ice_breakers", "ice_breakers"
 case .Persistent_Menu_Set: field, wire_field = "items", "persistent_menu"
 case: return nil, "", false
 }
 temp, allocated := ig.storage(spec.JSON_LIMIT, allocator)
 if !allocated {return nil, "", false}
 if field != "" {
  items, found := member(root, field)
  if !found || !validate_items(view.id, items) {return nil, "", false}
  #partial switch view.id {
  case .Quick_Replies, .Button:
   if !ig.messaging_scopes(view.login, scopes, false) || str(root, "text") == "" {return nil, "", false}
   if view.id == .Quick_Replies && !shape(root, {"text", "replies"}) {return nil, "", false}
   if view.id == .Button && (!shape(root, {"kind", "text", "buttons"}) || str(root, "kind") != "button") {return nil, "", false}
   if view.id == .Quick_Replies {
    ig.put(&out, `{"message":{"quick_replies":`)
    sorted_json(&out, items, allocator)
    ig.put(&out, `,"text":`)
    ig.quote(&out, str(root, "text"))
    ig.put(&out, `},"recipient":{"id":`)
   } else {
    ig.put(&out, `{"message":{"attachment":{"payload":{"buttons":`)
    sorted_json(&out, items, allocator)
    ig.put(&out, `,"template_type":"button","text":`)
    ig.quote(&out, str(root, "text"))
    ig.put(&out, `},"type":"template"}},"recipient":{"id":`)
   }
   ig.quote(&out, view.selection.values[.Recipient_Igsid])
   ig.put(&out, "}}")
   kind = "application/json"
  case .Ice_Breakers_Set, .Persistent_Menu_Set:
   if len(root.keys) != 1 || !ig.messaging_scopes(view.login, scopes, false) {return nil, "", false}
   ig.byte(&out, '{')
   ig.quote(&out, wire_field)
   ig.byte(&out, ':')
   sorted_json(&out, items, allocator)
   ig.byte(&out, '}')
   kind = "application/json"
  case .Shopping_Tags:
   if len(root.keys) != 1 {return nil, "", false}
   form_item(&out, &started, wire_field, items, &temp, allocator)
  }
 } else if view.id == .Shopping_Appeal {
  reason, _ := member(root, "reason")
  product, _ := member(root, "product_id")
  form_item(&out, &started, "appeal_reason", reason, &temp, allocator)
  form_item(&out, &started, "product_id", product, &temp, allocator)
 } else {
  keys, err := make([]string, len(root.keys), allocator)
  if err != nil {return nil, "", false}
  copy(keys, root.keys)
  slice.sort(keys)
  for key in keys {
   value, _ := member(root, key)
   form_item(&out, &started, key, value, &temp, allocator)
  }
 }
 if out.failed {return nil, "", false}
 return out.bytes[:out.used], kind, true
}
