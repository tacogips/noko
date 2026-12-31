package instagram_spec

import "core:net"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

Login :: enum u8 {Invalid, Facebook, Instagram}
Key :: enum u8 {
 Target_Account, Username, Media_Id, Comment_Id, Metric, Period, Url,
 Max_Width, Hide_Caption, Omit_Script, Query, Hashtag_Id, Comments_Limit,
 Comments_After, Catalog_Id, Product_Id, Recipient_Igsid,
 Instagram_Scoped_User_Id, Conversation_Id, Message_Id, Limit, After,
 Input, Signature, Creation_Id, Uri, Offset, Predecessor, Upload_Account, Fields,
}
Keys :: bit_set[Key; u64]
KEY_NAMES := [Key]string{
 .Target_Account = "target-account", .Username = "username", .Media_Id = "media-id", .Comment_Id = "comment-id", .Metric = "metric", .Period = "period", .Url = "url",
 .Max_Width = "max-width", .Hide_Caption = "hide-caption", .Omit_Script = "omit-script", .Query = "query", .Hashtag_Id = "hashtag-id", .Comments_Limit = "comments-limit",
 .Comments_After = "comments-after", .Catalog_Id = "catalog-id", .Product_Id = "product-id", .Recipient_Igsid = "recipient-igsid",
 .Instagram_Scoped_User_Id = "instagram-scoped-user-id", .Conversation_Id = "conversation-id", .Message_Id = "message-id", .Limit = "limit", .After = "after",
 .Input = "input", .Signature = "signature", .Creation_Id = "creation-id", .Uri = "uri", .Offset = "offset", .Predecessor = "predecessor", .Upload_Account = "upload-account", .Fields = "fields",
}

FileRef :: struct {path: string, length: u64, sha256: [32]u8}
Selection :: struct {
 values: [Key]string,
 present: Keys,
 fields: [5]string,
 field_count: u8,
}
Read :: struct {id: ID, login: Login, selection: Selection}
Write :: struct {id: ID, login: Login, selection: Selection, file: FileRef}
Verify :: struct {id: ID, login: Login, selection: Selection, file: FileRef}
Operands :: union {Read, Write, Verify}
Diagnostic :: enum u8 {Invalid, Ok, Operation, Missing, Surplus, Value, File}
SUBSCRIPTION_FIELDS :: [5]string{"comments", "mentions", "messages", "messaging_postbacks", "story_insights"}

parts :: proc(operands: Operands) -> (ID, Login, Selection, FileRef) {
 switch v in operands {
 case Read: return v.id, v.login, v.selection, {}
 case Write: return v.id, v.login, v.selection, v.file
 case Verify: return v.id, v.login, v.selection, v.file
 }
 return .Invalid, .Invalid, {}, {}
}

operands_for :: proc(id: ID, login: Login, selection: Selection, file: FileRef = {}) -> Operands {
 switch get(id).effect {
 case .Read: return Read{id, login, selection}
 case .Mutation: return Write{id, login, selection, file}
 case .Verify: return Verify{id, login, selection, file}
 case .Invalid: return nil
 }
 return nil
}

identifier :: proc "contextless" (value: string, max_bytes := 512) -> bool {
 if len(value) == 0 || len(value) > max_bytes {return false}
 for c in transmute([]u8)value {
  if !alnum(c) && c != '_' && c != '-' {return false}
 }
 return true
}

cursor :: proc "contextless" (value: string) -> bool {
 if len(value) == 0 || len(value) > 4096 {return false}
 for c in transmute([]u8)value {
  if !alnum(c) && c != '_' && c != '-' && c != '=' {return false}
 }
 return true
}

@(private)
alnum :: proc "contextless" (c: u8) -> bool {
 return ('0' <= c && c <= '9') || ('a' <= c && c <= 'z') || ('A' <= c && c <= 'Z')
}

decimal :: proc(value: string) -> (u64, bool) {
 if value == "" {return 0, false}
 for c in transmute([]u8)value {if c < '0' || c > '9' {return 0, false}}
 return strconv.parse_u64(value, 10)
}

hex_text :: proc "contextless" (text: string, size: int) -> bool {
 if len(text) != size {return false}
 for c in transmute([]u8)text {
  if !('0' <= c && c <= '9') && !('a' <= c && c <= 'f') {return false}
 }
 return true
}

relative_path :: proc(path: string) -> bool {
 if len(path) == 0 || len(path) > 1024 || !utf8.valid_string(path) {return false}
 for c in transmute([]u8)path {if c <= 32 || c == 127 || c == '\\' {return false}}
 tail := path
 for {
  part, rest, more := split_once(tail, "/")
  if part == "" || part == "." || part == ".." {return false}
  if !more {return true}
  tail = rest
 }
}

upload_path :: proc(uri: string) -> (string, bool) {
 prefix :: "https://rupload.facebook.com"
 if !strings.has_prefix(uri, prefix) {return "", false}
 path := uri[len(prefix):]
 if len(path) <= 1 || len(path) > 4096 || path[0] != '/' {return "", false}
 for c in transmute([]u8)path {
  if !alnum(c) && c != '/' && c != '-' && c != '_' && c != '.' {return "", false}
 }
 if !relative_path(path[1:]) {return "", false}
 return path, true
}

https_url :: proc(value: string, protect_query := false) -> bool {
 if len(value) > 4096 || !strings.has_prefix(value, "https://") || !utf8.valid_string(value) {return false}
 for c in transmute([]u8)value {
  if c <= 32 || c == 127 || c == '\\' || c == '#' {return false}
 }
 host := value[8:]
 i := strings.index_any(host, "/?")
 if i >= 0 {host = host[:i]}
 if !https_authority(host) {return false}
 if protect_query {
  _, query, more := split_once(value, "?")
  for more {
   item, rest, next := split_once(query, "&")
   key, _, _ := split_once(item, "=")
   if token_key(key) {return false}
   query, more = rest, next
  }
 }
 return true
}

validate :: proc(id: ID, operands: Operands) -> Diagnostic {
 row := get(id)
 actual, login, selection, file := parts(operands)
 if row.id == .Invalid || actual != id || (login != .Facebook && login != .Instagram) {return .Operation}
 switch _ in operands {
 case Read: if row.effect != .Read {return .Operation}
 case Write: if row.effect != .Mutation {return .Operation}
 case Verify: if row.effect != .Verify {return .Operation}
 }
 if selection.present & row.required != row.required {return .Missing}
 if selection.present & (row.required | row.optional) != selection.present {return .Surplus}
 for key in Key {
  v := selection.values[key]
  if key not_in selection.present {
   if v != "" {return .Surplus}
   continue
  }
  good := false
  #partial switch key {
  case .After, .Comments_After: good = cursor(v)
  case .Limit, .Comments_Limit, .Max_Width, .Offset:
   n, ok := decimal(v)
   good = ok
   if key == .Max_Width {good = good && 320 <= n && n <= 658}
   else if key != .Offset {good = good && 0 < n && n <= u64(max(u32))}
  case .Hide_Caption, .Omit_Script: good = v == "true"
  case .Url: good = https_url(v, true)
  case .Uri: _, good = upload_path(v)
  case .Input: good = relative_path(v)
  case .Predecessor: good = hex_text(v, 32)
  case .Signature: good = signature_ok(v)
  case .Metric, .Period, .Query:
   good = len(v) <= 4096 && strings.trim_space(v) != "" && utf8.valid_string(v)
   for c in transmute([]u8)v {if c < 32 || c == 127 {good = false}}
   if id == .Hashtag_Search && strings.contains(v, "#") {good = false}
  case .Fields: good = v == "" && selection.field_count > 0
  case: good = identifier(v)
  }
  if !good {return .Value}
 }
 if selection.field_count > len(selection.fields) ||
    (.Fields not_in selection.present && selection.field_count != 0) {return .Surplus}
 for field, i in selection.fields {
  if i >= int(selection.field_count) {
   if field != "" {return .Surplus}
   continue
  }
  found := false
  for allowed in SUBSCRIPTION_FIELDS {if field == allowed {found = true}}
  if !found {return .Value}
  for earlier in selection.fields[:i] {if field == earlier {return .Value}}
 }
 if file != {} {
  if row.bounds.file_bytes == 0 || file.path != selection.values[.Input] ||
     file.length == 0 || file.length > row.bounds.file_bytes || file.sha256 == {} {return .File}
  if id == .Upload {
   offset, _ := decimal(selection.values[.Offset])
   if offset > file.length {return .File}
  }
 }
 return .Ok
}

saved :: proc "contextless" (id: ID) -> bool {
 return get(id).id != .Invalid && id != .Challenge
}

@(private)
split_once :: proc(s, sep: string) -> (string, string, bool) {
 i := strings.index(s, sep)
 if i < 0 {return s, "", false}
 return s[:i], s[i+len(sep):], true
}


// Reject any ASCII case of token in query keys after a single URL decode.
@(private)
token_key :: proc "contextless" (key: string) -> bool {
 needle := "token"
 matched := 0
 for i := 0; i < len(key); i += 1 {
  c := key[i]
  if c == '%' && len(key)-i >= 3 {
   hi := unhex(key[i+1])
   lo := unhex(key[i+2])
   if hi >= 0 && lo >= 0 {
    c = u8(16*hi+lo)
    i += 2
   }
  }
  if 'A' <= c && c <= 'Z' {c += 32}
  if c == needle[matched] {
   matched += 1
   if matched == len(needle) {return true}
  } else {
   matched = 1 if c == 't' else 0
  }
 }
 return false
}

@(private)
unhex :: proc "contextless" (c: u8) -> int {
 if '0' <= c && c <= '9' {return int(c-'0')}
 if 'a' <= c && c <= 'f' {return int(c-'a'+10)}
 if 'A' <= c && c <= 'F' {return int(c-'A'+10)}
 return -1
}

@(private)
https_authority :: proc(host: string) -> bool {
 host := host
 if host == "" || strings.contains_any(host, "@%") {return false}
 if host[0] == '[' {
  end := strings.index_byte(host, ']')
  if end < 0 {return false}
  _, ok := net.parse_ip6_address(host[1:end])
  if !ok {return false}
  if end+1 == len(host) {return true}
  if host[end+1] != ':' {return false}
  port, valid := decimal(host[end+2:])
  return valid && port <= 65535
 }
 name, remainder, has_port := split_once(host, ":")
 if has_port {
  port, valid := decimal(remainder)
  if !valid || port > 65535 {return false}
 }
 if len(name) == 0 || len(name) > 253 {return false}
 for c in transmute([]u8)name {
  if !alnum(c) && c != '.' && c != '-' {return false}
 }
 return name[0] != '.' && name[0] != '-' && name[len(name)-1] != '-'
}

// Exact store alias grammar. Provider IDs have a separate validator.
account_alias :: proc "contextless" (value: string) -> bool {
 if len(value) == 0 || len(value) > 64 {return false}
 for c, i in transmute([]u8)value {
  if ('0' <= c && c <= '9') || ('a' <= c && c <= 'z') {continue}
  if i > 0 && (c == '_' || c == '-') {continue}
  return false
 }
 return true
}

@(private)
signature_ok :: proc "contextless" (value: string) -> bool {
 if len(value) != 71 || value[:7] != "sha256=" {return false}
 for c in transmute([]u8)value[7:] {if unhex(c) < 0 {return false}}
 return true
}
