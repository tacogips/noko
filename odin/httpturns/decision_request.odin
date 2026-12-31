package httpturns

import "core:crypto/sha2"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import policy "../agentpolicy"
import wire "../../vendor/miko/wire"

DECISION_INPUT_CAP :: 65536

decision_digest :: proc(data: []u8) -> [32]u8 {
 digest: [32]u8
 hash: sha2.Context_256
 sha2.init_256(&hash)
 sha2.update(&hash, data)
 sha2.final(&hash, digest[:])
 _ = mem.zero_explicit(&hash, size_of(hash))
 return digest
}

decision_target_valid :: proc(d: policy.Decision_Destination) -> bool {
 path, suffix := policy.decision_paths(d.engine, d.operation)
 return d.mode == .Loopback && suffix != "" && loopback_base_valid(d.base, path) &&
        len(d.target) == len(d.base) + len(suffix) &&
        d.target[:len(d.base)] == d.base && d.target[len(d.base):] == suffix
}

// Exact public rows. Keep the loopback validator separate.
decision_public_target_valid :: proc(d: policy.Decision_Destination) -> bool {
 if d.mode != .Public { return false }
 switch d.engine {
 case .OpenRouter:
  if d.base != "https://openrouter.ai/api" { return false }
  switch d.operation {
  case .Decisions: return d.target == "https://openrouter.ai/api/alpha/decisions"
  case .Extractions: return d.target == "https://openrouter.ai/api/alpha/extractions"
  case .Invalid:
  }
 case .TypeSafe:
  return d.operation == .Decisions && d.base == "https://api.typesafe.ai/v1" &&
         d.target == "https://api.typesafe.ai/v1/systemone"
 case .Unspecified:
 }
 return false
}

@(private)
Decision_Schema :: struct {
 root, entries: wire.Json,
 state: string,
}

@(private)
member :: proc(v: wire.Json, name: string) -> wire.Json {
 item, _ := wire.json_get(v, name)
 return item
}

@(private)
members_allowed :: proc(v: wire.Json, allowed: []string) -> bool {
 if v.kind != .Object { return false }
 for key in v.keys {
  found := false
  for name in allowed {
   if key == name { found = true; break }
  }
  if !found { return false }
 }
 return true
}

@(private)
decision_key :: proc(s: string) -> bool {
 if len(s) == 0 || len(s) > 64 { return false }
 for i in 0 ..< len(s) {
  switch s[i] {
  case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_', '-':
  case: return false
  }
 }
 return true
}

@(private)
nonblank_text :: proc(v: wire.Json) -> bool {
 return v.kind == .String && strings.trim_space(v.text) != ""
}

@(private)
decision_item_valid :: proc(v: wire.Json, extraction, native: bool) -> bool {
 if !members_allowed(v, {"type", "instructions", "criteria", "items"}) { return false }
 kind := member(v, "type")
 if kind.kind != .String { return false }
 instructions, has_instructions := wire.json_get(v, "instructions")
 if has_instructions && instructions.kind != .String { return false }
 criteria, has_criteria := wire.json_get(v, "criteria")
 items, has_items := wire.json_get(v, "items")
 if extraction {
  return !has_criteria && ((kind.text == "text" && !has_items) ||
         (kind.text == "list" && has_items && items.kind == .String && items.text == "text"))
 }
 if has_items || (native && !nonblank_text(instructions)) { return false }
 if has_criteria {
  for value in criteria.items {
   if !nonblank_text(value) { return false }
  }
 }
 switch kind.text {
 case "noul":
  if !has_criteria { return nonblank_text(instructions) }
  return members_allowed(criteria, {"true", "false"}) && len(criteria.keys) == 2
 case "choice":
  if criteria.kind != .Object || len(criteria.keys) < 2 || len(criteria.keys) > 128 { return false }
  for key in criteria.keys { if !decision_key(key) { return false } }
  return true
 case "score":
  return criteria.kind == .Array && len(criteria.items) >= 2 && len(criteria.items) <= (10 if native else 128)
 case "box":
  return !native && !has_criteria && nonblank_text(instructions)
 }
 return false
}

@(private)
read_decision_schema :: proc(data: []u8, d: policy.Decision_Destination, a: mem.Allocator) -> (Decision_Schema, wire.Json_Fail) {
 if len(data) == 0 || len(data) > DECISION_INPUT_CAP || !utf8.valid_string(string(data)) {
  return {}, .Syntax
 }
 root, err := wire.json_parse(string(data), a)
 if err != .None { return {}, err }
 extraction := d.operation == .Extractions
 entry_name := "fields" if extraction else "questions"
 allowed := [4]string{"model", "state", entry_name, "provider"}
 count := 3
 if d.engine == .OpenRouter && !extraction { count = 4 }
 if !members_allowed(root, allowed[:count]) { return {}, .Syntax }
 model, state, entries := member(root, "model"), member(root, "state"), member(root, entry_name)
 if model.kind != .String || model.text != d.model || !nonblank_text(state) ||
    entries.kind != .Object || len(entries.items) == 0 || len(entries.items) > 128 {
  return {}, .Syntax
 }
 if constraint, found := wire.json_get(root, "provider"); found {
  falls := member(constraint, "allow_fallbacks")
  if !members_allowed(constraint, {"allow_fallbacks"}) || falls.kind != .Bool || falls.boolean {
   return {}, .Syntax
  }
 }
 for key, i in entries.keys {
  if !decision_key(key) || !decision_item_valid(entries.items[i], extraction, d.engine == .TypeSafe) {
   return {}, .Syntax
  }
 }
 return {root, entries, state.text}, .None
}
