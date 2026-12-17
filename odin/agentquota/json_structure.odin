package agentquota

// A bounded syntax pass precedes provider projection. Keys are compared after
// unescaping, so spelling the same member with a Unicode escape is ambiguous.
@(private)
Json_Key :: struct { bytes: [64]u8, count: int }
@(private)
Json_Scan :: struct { data: []u8, pos, tokens: int }

@(private)
json_key :: proc(s: []u8, start, end: int) -> (key: Json_Key, ok: bool) {
 i := start+1
 for i < end-1 {
  c := s[i]; i += 1
  if c == '\\' {
   e := s[i]; i += 1
   switch e {
   case '"', '\\', '/': c = e
   case 'b': c = 8
   case 'f': c = 12
   case 'n': c = 10
   case 'r': c = 13
   case 't': c = 9
   case 'u':
    v, _ := json_hex4(s, i); i += 4
    if v >= 0xd800 && v <= 0xdbff {
     low, _ := json_hex4(s, i+2); i += 6
     v = 0x10000 + (v-0xd800)*1024 + (low-0xdc00)
    }
    encoded: [4]u8; n := 0
    if v < 0x80 { encoded[0] = u8(v); n = 1
    } else if v < 0x800 { encoded[0] = u8(0xc0 | (v >> 6)); encoded[1] = u8(0x80 | (v & 63)); n = 2
    } else if v < 0x10000 { encoded[0] = u8(0xe0 | (v >> 12)); encoded[1] = u8(0x80 | ((v >> 6) & 63)); encoded[2] = u8(0x80 | (v & 63)); n = 3
    } else { encoded[0] = u8(0xf0 | (v >> 18)); encoded[1] = u8(0x80 | ((v >> 12) & 63)); encoded[2] = u8(0x80 | ((v >> 6) & 63)); encoded[3] = u8(0x80 | (v & 63)); n = 4 }
    if key.count+n > len(key.bytes) { return {}, false }
    for j in 0..<n { key.bytes[key.count] = encoded[j]; key.count += 1 }
    continue
   }
  }
  if key.count == len(key.bytes) { return {}, false }
  key.bytes[key.count] = c; key.count += 1
 }
 return key, key.count > 0
}

@(private)
json_ws :: proc(p: ^Json_Scan) { for p.pos < len(p.data) && json_space(p.data[p.pos]) { p.pos += 1 } }

@(private)
json_value :: proc(p: ^Json_Scan, depth: int) -> bool {
 json_ws(p)
 if depth > 8 || p.pos >= len(p.data) || p.tokens >= 256 { return false }
 p.tokens += 1
 c := p.data[p.pos]
 if c == '{' {
  p.pos += 1; json_ws(p)
  keys: [32]Json_Key; count := 0
  if p.pos < len(p.data) && p.data[p.pos] == '}' { p.pos += 1; return true }
  for {
   if count == len(keys) || p.tokens >= 256 { return false }
   start := p.pos; end, valid := json_string_end(p.data, start); if !valid { return false }
   key, valid_key := json_key(p.data, start, end); if !valid_key { return false }
   for j in 0..<count { if keys[j] == key { return false } }
   keys[count] = key; count += 1; p.tokens += 1; p.pos = end; json_ws(p)
   if p.pos >= len(p.data) || p.data[p.pos] != ':' { return false }; p.pos += 1
   if !json_value(p, depth+1) { return false }; json_ws(p)
   if p.pos >= len(p.data) { return false }
   if p.data[p.pos] == '}' { p.pos += 1; return true }
   if p.data[p.pos] != ',' { return false }; p.pos += 1; json_ws(p)
  }
 }
 if c == '[' {
  p.pos += 1; json_ws(p)
  if p.pos < len(p.data) && p.data[p.pos] == ']' { p.pos += 1; return true }
  for {
   if !json_value(p, depth+1) { return false }; json_ws(p)
   if p.pos >= len(p.data) { return false }
   if p.data[p.pos] == ']' { p.pos += 1; return true }
   if p.data[p.pos] != ',' { return false }; p.pos += 1
  }
 }
 if c == '"' { end, ok := json_string_end(p.data, p.pos); if !ok { return false }; p.pos = end; return true }
 if c == '-' || (c >= '0' && c <= '9') { end, ok := json_number_end(p.data, p.pos); if !ok { return false }; p.pos = end; return true }
 words := [3]string{"true", "false", "null"}
 for word in words {
  if p.pos+len(word) <= len(p.data) && string(p.data[p.pos:p.pos+len(word)]) == word { p.pos += len(word); return true }
 }
 return false
}

@(private)
json_document :: proc(data: []u8) -> bool {
 p := Json_Scan{data = data}; json_ws(&p)
 if p.pos >= len(data) || data[p.pos] != '{' || !json_value(&p, 1) { return false }
 json_ws(&p); return p.pos == len(data)
}
