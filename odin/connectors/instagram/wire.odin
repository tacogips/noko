package instagram

import "core:mem"
import "core:strings"
import soc "../soceffects"
import spec "spec"

// Cursor writes into caller-owned bounded storage and latches overflow.
Buffer :: struct {bytes: []u8, used: int, failed: bool}

put :: proc(b: ^Buffer, s: string) {
 if b.failed || len(s) > len(b.bytes)-b.used {b.failed = true; return}
 b.used += copy(b.bytes[b.used:], s)
}

byte :: proc(b: ^Buffer, c: u8) {
 if b.failed || b.used == len(b.bytes) {b.failed = true; return}
 b.bytes[b.used] = c
 b.used += 1
}

text :: proc(b: ^Buffer) -> string {return string(b.bytes[:b.used])}

form :: proc(b: ^Buffer, s: string) {
 hex := "0123456789ABCDEF"
 for c in transmute([]u8)s {
  switch c {
  case 'a'..='z', 'A'..='Z', '0'..='9', '-', '.', '_', '*': byte(b, c)
  case ' ': byte(b, '+')
  case: byte(b, '%'); byte(b, hex[c >> 4]); byte(b, hex[c & 15])
  }
 }
}

param :: proc(b: ^Buffer, started: ^bool, key, value: string, lead: u8 = '?') {
 if started^ {byte(b, '&')} else if lead != 0 {byte(b, lead)}
 started^ = true
 form(b, key)
 byte(b, '=')
 form(b, value)
}

graph_host :: proc "contextless" (login: spec.Login) -> string {
 switch login {
 case .Facebook: return "graph.facebook.com"
 case .Instagram: return "graph.instagram.com"
 case .Invalid: return ""
 }
 return ""
}

resource :: proc(s: spec.Selection) -> string {
 keys := [7]spec.Key{.Media_Id, .Comment_Id, .Hashtag_Id, .Catalog_Id,
                       .Conversation_Id, .Message_Id, .Instagram_Scoped_User_Id}
 for key in keys {
  if key in s.present {return s.values[key]}
 }
 return ""
}

graph_path :: proc(b: ^Buffer, row: spec.Row, s: spec.Selection) {
 put(b, "/v26.0/")
 if strings.has_prefix(row.path, "@") {
  put(b, s.values[.Target_Account])
  put(b, row.path[1:])
 } else if strings.has_prefix(row.path, "$") {
  put(b, resource(s))
  put(b, row.path[1:])
 } else {
  put(b, row.path)
 }
}

quote :: proc(b: ^Buffer, value: string) {
 hex := "0123456789abcdef"
 byte(b, '"')
 for c in transmute([]u8)value {
  switch c {
  case '"', '\\': byte(b, '\\'); byte(b, c)
  case 0..=31: put(b, "\\u00"); byte(b, hex[c >> 4]); byte(b, hex[c & 15])
  case: byte(b, c)
  }
 }
 byte(b, '"')
}

json_value :: proc(b: ^Buffer, value: soc.JSON_Node) {
 switch value.kind {
 case .Null: put(b, "null")
 case .Bool: put(b, "true" if value.flag else "false")
 case .Number: put(b, value.text)
 case .String: quote(b, value.text)
 case .Array, .Object:
  is_object := value.kind == .Object
  byte(b, '{' if is_object else '[')
  for item, i in value.items {
   if i != 0 {byte(b, ',')}
   if is_object {quote(b, value.keys[i]); byte(b, ':')}
   json_value(b, item)
  }
  byte(b, '}' if is_object else ']')
 }
}

// Provider-supplied secret fields and reflected lease values are never emitted.
safe_value :: proc(value: soc.JSON_Node, secret_value: string) -> bool {
 if secret_value != "" && strings.contains(value.text, secret_value) {return false}
 for key in value.keys {
  if key == "access_token" || key == "app_secret" || key == "client_secret" ||
     key == "authorization" || key == "refresh_token" ||
     (secret_value != "" && strings.contains(key, secret_value)) {return false}
 }
 for item in value.items {if !safe_value(item, secret_value) {return false}}
 return true
}

storage :: proc(n: int, allocator: mem.Allocator) -> (Buffer, bool) {
 bytes, err := make([]u8, n, allocator)
 return Buffer{bytes = bytes}, err == nil
}
