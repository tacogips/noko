package instagram_verifier

import "core:mem"
import ig ".."
import spec "../spec"
import secret "../../secret"
import soc "../../soceffects"

challenge :: soc.webhook_challenge

// Output is usable only on success. Raw input is authenticated before parsing.
decode :: proc(body: []u8, signature: string, key: secret.Secret, out: []u8,
               allocator: mem.Allocator) -> (int, bool) {
 if len(body) > spec.WEBHOOK_LIMIT || !soc.verify_webhook_body(body, signature, key) {return 0, false}
 arena: mem.Dynamic_Arena
 mem.dynamic_arena_init(&arena, allocator, allocator)
 defer mem.dynamic_arena_destroy(&arena)
 scratch := mem.dynamic_arena_allocator(&arena)
 root, result := soc.decode_json(string(body), soc.json_bounds(spec.WEBHOOK_LIMIT), scratch)
 if result != .Valid || root.kind != .Object || !ig.safe_value(root, secret.expose(key)) {return 0, false}
 changes, is_batch := soc.json_member(root, "changes")
 entries := []soc.JSON_Node{root}
 if is_batch {
  if changes.kind != .Array {return 0, false}
  entries = changes.items
 }
 b := ig.Buffer{bytes = out}
 ig.byte(&b, '[')
 for entry, i in entries {
  if entry.kind != .Object {return 0, false}
  field, field_ok := soc.json_member(entry, "field")
  value, value_ok := soc.json_member(entry, "value")
  if !field_ok || !value_ok || field.kind != .String ||
     (field.text == "story_insights" && value.kind != .Object) {return 0, false}
  if i != 0 {ig.byte(&b, ',')}
  ig.put(&b, `{"field":`)
  ig.quote(&b, field.text)
  ig.put(&b, `,"value":`)
  ig.json_value(&b, value)
  ig.put(&b, `,"additional_fields":{`)
  has_extra := false
  for name, j in entry.keys {
   if name == "field" || name == "value" {continue}
   if has_extra {ig.byte(&b, ',')}
   ig.quote(&b, name)
   ig.byte(&b, ':')
   ig.json_value(&b, entry.items[j])
   has_extra = true
  }
  ig.put(&b, "}}")
 }
 ig.put(&b, "]\n")
 if b.failed {return 0, false}
 return b.used, true
}
