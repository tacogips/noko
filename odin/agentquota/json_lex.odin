package agentquota

// JSON scalar scanning borrows input and allocates nothing. Structural limits,
// duplicate decoded keys and provider semantics are enforced by the parser.
@(private)
json_space :: proc(c: u8) -> bool { return c == ' ' || c == '\t' || c == '\r' || c == '\n' }

@(private)
json_hex :: proc(c: u8) -> (u32, bool) {
 if c >= '0' && c <= '9' { return u32(c-'0'), true }
 if c >= 'a' && c <= 'f' { return u32(c-'a')+10, true }
 if c >= 'A' && c <= 'F' { return u32(c-'A')+10, true }
 return 0, false
}

@(private)
json_hex4 :: proc(s: []u8, i: int) -> (u32, bool) {
 if i < 0 || i+4 > len(s) { return 0, false }
 v: u32
 for j in i..<i+4 {
  x, ok := json_hex(s[j]); if !ok { return 0, false }; v = v*16+x
 }
 return v, true
}

// Returns the byte immediately after a valid JSON string. Rejects invalid
// UTF-8, control bytes and unpaired UTF-16 escape surrogates.
@(private)
json_string_end :: proc(s: []u8, start: int) -> (int, bool) {
 if start < 0 || start >= len(s) || s[start] != '"' { return 0, false }
 i := start+1
 for i < len(s) {
  c := s[i]
  if c == '"' { return i+1, true }
  if c < 0x20 { return 0, false }
  if c == '\\' {
   i += 1
   if i >= len(s) { return 0, false }
   e := s[i]
   if e == 'u' {
    v, ok := json_hex4(s, i+1); if !ok { return 0, false }
    i += 5
    if v >= 0xd800 && v <= 0xdbff {
     if i+6 > len(s) || s[i] != '\\' || s[i+1] != 'u' { return 0, false }
     low, valid := json_hex4(s, i+2)
     if !valid || low < 0xdc00 || low > 0xdfff { return 0, false }
     i += 6
    } else if v >= 0xdc00 && v <= 0xdfff { return 0, false }
    continue
   }
   if e != '"' && e != '\\' && e != '/' && e != 'b' && e != 'f' && e != 'n' && e != 'r' && e != 't' { return 0, false }
   i += 1
   continue
  }
  if c < 0x80 { i += 1; continue }
  count := 0
  value: u32
  minimum: u32
  if c >= 0xc2 && c <= 0xdf { count = 2; value = u32(c & 0x1f); minimum = 0x80
  } else if c >= 0xe0 && c <= 0xef { count = 3; value = u32(c & 0x0f); minimum = 0x800
  } else if c >= 0xf0 && c <= 0xf4 { count = 4; value = u32(c & 0x07); minimum = 0x10000
  } else { return 0, false }
  if i+count > len(s) { return 0, false }
  for j in i+1..<i+count {
   if s[j] & 0xc0 != 0x80 { return 0, false }
   value = value*64 + u32(s[j] & 0x3f)
  }
  if value < minimum || value > 0x10ffff || (value >= 0xd800 && value <= 0xdfff) { return 0, false }
  i += count
 }
 return 0, false
}

// JSON grammar accepts signed and exponent numbers for unknown metadata;
// provider measurements separately use decimal_micros' stricter grammar.
@(private)
json_number_end :: proc(s: []u8, start: int) -> (int, bool) {
 i := start
 if i < 0 || i >= len(s) { return 0, false }
 if s[i] == '-' { i += 1 }
 if i >= len(s) { return 0, false }
 if s[i] == '0' { i += 1; if i < len(s) && s[i] >= '0' && s[i] <= '9' { return 0, false }
 } else {
  if s[i] < '1' || s[i] > '9' { return 0, false }
  for i < len(s) && s[i] >= '0' && s[i] <= '9' { i += 1 }
 }
 if i < len(s) && s[i] == '.' {
  i += 1; first := i
  for i < len(s) && s[i] >= '0' && s[i] <= '9' { i += 1 }
  if i == first { return 0, false }
 }
 if i < len(s) && (s[i] == 'e' || s[i] == 'E') {
  i += 1
  if i < len(s) && (s[i] == '+' || s[i] == '-') { i += 1 }
  first := i
  for i < len(s) && s[i] >= '0' && s[i] <= '9' { i += 1 }
  if i == first { return 0, false }
 }
 return i, true
}
