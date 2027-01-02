package cataloggraphql

import "core:encoding/json"
import "core:mem"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"
import gql "../../vendor/odin-graphql/graphql"

DEFINITION_MAX_BYTES :: 512 * 1024
// The root object counts as one.
DEFINITION_MAX_DEPTH :: 10
ID_MEMBER :: "id"

// The compact encoding with recursively sorted members. Refuses a non object,
// excess depth or size, repeated members, invalid text and non integer numbers,
// which the local plan grammar never accepts.
encode_definition :: proc(value: gql.Value, arena: mem.Allocator) -> ([]u8, bool) {
 if value.kind != .Object { return nil, false }
 b := strings.builder_make(arena)
 if !encode_value(&b, value, 1, arena) || strings.builder_len(b) > DEFINITION_MAX_BYTES { return nil, false }
 return b.buf[:], true
}

@(private)
encode_text :: proc(b: ^strings.Builder, text: string) -> bool {
 if !utf8.valid_string(text) { return false }
 digits := "0123456789abcdef"
 strings.write_byte(b, '"')
 for c in transmute([]u8)text {
  switch c {
  case '"': strings.write_string(b, `\"`)
  case '\\': strings.write_string(b, `\\`)
  case 0..<32:
   strings.write_string(b, `\u00`)
   strings.write_byte(b, digits[c >> 4])
   strings.write_byte(b, digits[c & 15])
  case: strings.write_byte(b, c)
  }
 }
 strings.write_byte(b, '"')
 return true
}

@(private)
encode_value :: proc(b: ^strings.Builder, value: gql.Value, depth: int, arena: mem.Allocator) -> bool {
 if depth > DEFINITION_MAX_DEPTH || strings.builder_len(b^) > DEFINITION_MAX_BYTES { return false }
 #partial switch value.kind {
 case .Null: strings.write_string(b, "null")
 case .Bool: strings.write_string(b, "true" if value.b else "false")
 case .Int:
  number: [32]u8
  strings.write_string(b, strconv.write_int(number[:], value.i, 10))
 case .String, .Enum: return encode_text(b, value.s)
 case .List:
  strings.write_byte(b, '[')
  for item, i in value.items {
   if i > 0 { strings.write_byte(b, ',') }
   if !encode_value(b, item, depth + 1, arena) { return false }
  }
  strings.write_byte(b, ']')
 case .Object:
  fields, err := slice.clone(value.fields, arena)
  if err != nil { return false }
  slice.sort_by(fields, proc(x, y: gql.Field_Value) -> bool { return x.name < y.name })
  strings.write_byte(b, '{')
  for field, i in fields {
   if i > 0 {
    if fields[i-1].name == field.name { return false }
    strings.write_byte(b, ',')
   }
   if !encode_text(b, field.name) { return false }
   strings.write_byte(b, ':')
   if !encode_value(b, field.value, depth + 1, arena) { return false }
  }
  strings.write_byte(b, '}')
 case: return false
 }
 return true
}

// A stored document as an ordered GraphQL object. Members are sorted so no map
// order reaches the output. All storage belongs to the arena.
decode_definition :: proc(bytes: []u8, arena: mem.Allocator) -> (gql.Value, bool) {
 parsed, err := json.parse(bytes, .JSON, true, arena)
 if err != .None { return {}, false }
 value, ok := from_json(parsed, arena)
 return value, ok && value.kind == .Object
}

@(private)
from_json :: proc(value: json.Value, arena: mem.Allocator) -> (gql.Value, bool) {
 switch v in value {
 case json.Null: return gql.v_null(), true
 case json.Boolean: return gql.v_bool(v), true
 case json.Integer: return gql.v_int(v), true
 case json.Float: return gql.v_float(v), true
 case json.String: return gql.v_str(v), true
 case json.Array:
  items, err := make([]gql.Value, len(v), arena)
  if err != nil { return {}, false }
  for item, i in v {
   ok: bool
   items[i], ok = from_json(item, arena)
   if !ok { return {}, false }
  }
  return gql.v_list(items), true
 case json.Object:
  fields, err := make([]gql.Field_Value, len(v), arena)
  if err != nil { return {}, false }
  i := 0
  for name, child in v {
   converted, ok := from_json(child, arena)
   if !ok { return {}, false }
   fields[i] = {name, converted}
   i += 1
  }
  slice.sort_by(fields, proc(x, y: gql.Field_Value) -> bool { return x.name < y.name })
  return gql.v_obj(fields), true
 }
 return gql.v_null(), true
}
