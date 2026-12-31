package instagram_writer

import "core:mem"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"
import ig ".."
import spec "../spec"
import soc "../../soceffects"

Features :: struct {human_agent, owned_messaging_media: bool}

@(private)
member :: proc(node: soc.JSON_Node, key: string) -> (soc.JSON_Node, bool) {return soc.json_member(node, key)}

@(private)
has :: proc(node: soc.JSON_Node, key: string) -> bool {
 _, ok := member(node, key)
 return ok
}

@(private)
str :: proc(node: soc.JSON_Node, key: string) -> string {
 val, ok := member(node, key)
 if !ok || val.kind != .String || strings.trim_space(val.text) == "" {return ""}
 return val.text
}

@(private)
shape :: proc(node: soc.JSON_Node, allowed: []string) -> bool {
 if node.kind != .Object {return false}
 for key in node.keys {
  found := false
  for candidate in allowed {if candidate == key {found = true; break}}
  if !found {return false}
 }
 return true
}

@(private)
unit_interval :: proc(value: soc.JSON_Node) -> bool {
 if value.kind != .Number {return false}
 x, ok := strconv.parse_f64(value.text)
 return ok && 0 <= x && x <= 1
}

@(private)
validate_items :: proc(id: spec.ID, items: soc.JSON_Node) -> bool {
 if items.kind != .Array || len(items.items) == 0 {return false}
 max_items := 3
 #partial switch id {
 case .Shopping_Tags: max_items = 5
 case .Quick_Replies: max_items = 13
 case .Ice_Breakers_Set: max_items = 4
 }
 if len(items.items) > max_items {return false}
 for item in items.items {
  #partial switch id {
  case .Shopping_Tags:
   if !shape(item, {"product_id", "x", "y"}) || !spec.identifier(str(item, "product_id")) {return false}
   x, has_x := member(item, "x")
   y, has_y := member(item, "y")
   if has_x != has_y || (has_x && (!unit_interval(x) || !unit_interval(y))) {return false}
  case .Quick_Replies:
   if !shape(item, {"content_type", "title", "payload"}) {return false}
   switch str(item, "content_type") {
   case "text":
    title := str(item, "title")
    if title == "" || utf8.rune_count(title) > 20 || str(item, "payload") == "" {return false}
   case "user_phone_number", "user_email":
    if len(item.keys) != 1 {return false}
   case: return false
   }
  case .Button, .Persistent_Menu_Set:
   if !shape(item, {"type", "title", "payload", "url"}) || len(item.keys) != 3 {return false}
   title := str(item, "title")
   if title == "" || utf8.rune_count(title) > 20 {return false}
   switch str(item, "type") {
   case "postback": if str(item, "payload") == "" {return false}
   case "web_url": if !spec.https_url(str(item, "url")) {return false}
   case: return false
   }
  case .Ice_Breakers_Set:
   if !shape(item, {"question", "payload"}) || str(item, "question") == "" || str(item, "payload") == "" {return false}
  case: return false
  }
 }
 return true
}

@(private)
send_valid :: proc(root: soc.JSON_Node, view: spec.Write, scopes: string, features: Features) -> bool {
 if !shape(root, {"recipient", "message", "tag", "sender_action", "message_reaction"}) {return false}
 recipient, _ := member(root, "recipient")
 if !shape(recipient, {"id", "comment_id"}) || len(recipient.keys) != 1 {return false}
 private_reply := has(recipient, "comment_id")
 target := str(recipient, "comment_id" if private_reply else "id")
 if target != view.selection.values[.Recipient_Igsid] || !ig.messaging_scopes(view.login, scopes, private_reply) {return false}
 if has(root, "tag") && (str(root, "tag") != "HUMAN_AGENT" || !features.human_agent) {return false}
 message, sends_message := member(root, "message")
 if !sends_message {
  action := str(root, "sender_action")
  if private_reply || has(root, "tag") {return false}
  switch action {
  case "typing_on", "typing_off", "mark_seen": return len(root.keys) == 2
  case "react", "unreact":
   reaction, _ := member(root, "message_reaction")
   if len(root.keys) != 3 || !shape(reaction, {"message_id", "reaction"}) ||
      !spec.identifier(str(reaction, "message_id")) {return false}
   return str(reaction, "reaction") == "love" if action == "react" else !has(reaction, "reaction")
  case: return false
  }
 }
 if has(root, "sender_action") || has(root, "message_reaction") ||
    !shape(message, {"text", "attachment", "quick_replies"}) {return false}
 text := str(message, "text")
 attachment, attached := member(message, "attachment")
 if has(message, "text") != (text != "") || (text != "") == attached {return false}
 if (private_reply || has(root, "tag")) && (attached || has(message, "quick_replies")) {return false}
 if replies, found := member(message, "quick_replies"); found {
  if text == "" || !validate_items(.Quick_Replies, replies) {return false}
 }
 if !attached {return true}
 payload, _ := member(attachment, "payload")
 if !shape(attachment, {"type", "payload"}) {return false}
 switch str(attachment, "type") {
 case "image", "video", "audio", "file":
  return shape(payload, {"url"}) && spec.https_url(str(payload, "url"))
 case "MEDIA_SHARE":
  return features.owned_messaging_media && shape(payload, {"id"}) && spec.identifier(str(payload, "id"))
 case "template":
  buttons, _ := member(payload, "buttons")
  return shape(payload, {"template_type", "text", "buttons"}) &&
   str(payload, "template_type") == "button" && str(payload, "text") != "" && validate_items(.Button, buttons)
 }
 return false
}

@(private)
create_valid :: proc(root: soc.JSON_Node) -> bool {
 if !shape(root, {"image_url", "video_url", "children", "caption", "media_type", "is_carousel_item",
  "upload_type", "thumb_offset", "cover_url", "share_to_feed", "alt_text", "location_id",
  "user_tags", "product_tags", "collaborators", "audio_name"}) {return false}
 routes := 0
 route_keys := []string{"image_url", "video_url", "children", "upload_type"}
 for key in route_keys {
  if has(root, key) {routes += 1}
 }
 if routes != 1 {return false}
 if has(root, "upload_type") {
  return str(root, "upload_type") == "resumable" && str(root, "media_type") == "REELS"
 }
 if has(root, "image_url") {return spec.https_url(str(root, "image_url"))}
 if has(root, "video_url") {return spec.https_url(str(root, "video_url"))}
 remaining := str(root, "children")
 for {
  child, comma, rest := strings.partition(remaining, ",")
  if !spec.identifier(child) {return false}
  if comma == "" {return true}
  remaining = rest
 }
}

@(private)
form_item :: proc(b: ^ig.Buffer, first: ^bool, key: string, value: soc.JSON_Node,
                  scratch: ^ig.Buffer, allocator: mem.Allocator) {
 word := value.text
 if value.kind != .String {
  scratch.used, scratch.failed = 0, false
  sorted_json(scratch, value, allocator)
  if scratch.failed {b.failed = true; return}
  word = ig.text(scratch)
 }
 ig.param(b, first, key, word, 0)
}

@(private)
Sorted_Member :: struct {key: string, value: soc.JSON_Node}

@(private)
sorted_json :: proc(out: ^ig.Buffer, node: soc.JSON_Node, allocator: mem.Allocator) {
 if out.failed {return}
 switch node.kind {
 case .Object:
  fields, err := make([]Sorted_Member, len(node.keys), allocator)
  if err != nil {out.failed = true; return}
  for key, i in node.keys {fields[i] = {key, node.items[i]}}
  slice.sort_by(fields, proc(a, b: Sorted_Member) -> bool {return a.key < b.key})
  ig.byte(out, '{')
  for field, i in fields {
   if i > 0 {ig.byte(out, ',')}
   ig.quote(out, field.key)
   ig.byte(out, ':')
   sorted_json(out, field.value, allocator)
  }
  ig.byte(out, '}')
 case .Array:
  ig.byte(out, '[')
  for value, i in node.items {
   if i > 0 {ig.byte(out, ',')}
   sorted_json(out, value, allocator)
  }
  ig.byte(out, ']')
 case .Null, .Bool, .Number, .String:
  ig.json_value(out, node)
 }
}
