package agentquota

import "core:strings"
import "core:unicode/utf8"

@(private)
kiro_find :: proc(s, needle: string) -> int {
 if len(needle) > len(s) { return -1 }
 for i in 0..=len(s)-len(needle) { if s[i:i+len(needle)] == needle { return i } }
 return -1
}

// Parse bounded, sanitized lines; no provider text is retained in the result.
@(private)
kiro_decode :: proc(data: []u8, key: Key, observed, received, max_age: u64) -> Outcome {
 if !utf8.valid_string(string(data)) { return Outcome{code = .Malformed} }
 rows: [3]struct { found: bool, used, limit: u64, percent: Optional_U64 }
 reset: Optional_U64
 header := false
 pos, lines := 0, 0
 for pos < len(data) {
  lines += 1; if lines > 128 { return Outcome{code = .Malformed} }
  line: [1024]u8; lower: [1024]u8; n, raw := 0, 0
  for pos < len(data) && data[pos] != '\n' {
   c := data[pos]; pos += 1
   if c == '\r' { if pos >= len(data) || data[pos] != '\n' { return Outcome{code = .Malformed} }; continue }
   raw += 1
   if raw > 1024 { return Outcome{code = .Malformed} }
   if c == 27 {
    if pos >= len(data) || data[pos] != '[' { return Outcome{code = .Malformed} }
    pos += 1; raw += 1; count := 2
    for pos < len(data) && ((data[pos] >= '0' && data[pos] <= '9') || data[pos] == ';') { pos += 1; raw += 1; count += 1 }
    if pos >= len(data) || data[pos] != 'm' || count+1 > 32 { return Outcome{code = .Malformed} }
    pos += 1; raw += 1; if raw > 1024 { return Outcome{code = .Malformed} }; continue
   }
   if (c < 32 && c != '\t') || c == 127 { return Outcome{code = .Malformed} }
   // UTF-8 encodes the C1 control range as C2 80..9F. These are controls
   // too, not printable provider metadata or valid terminal formatting.
   if c == 0xc2 && pos < len(data) && data[pos] >= 0x80 && data[pos] <= 0x9f { return Outcome{code = .Malformed} }
   line[n] = c; if c >= 'A' && c <= 'Z' { c += 32 }; lower[n] = c; n += 1
  }
  if pos < len(data) { pos += 1 }
  s := strings.trim_space(string(line[:n])); l := strings.trim_space(string(lower[:n]))
  if kiro_find(l, "estimated usage") >= 0 {
   if header { return Outcome{code = .Malformed} }; header = true
   at := kiro_find(l, "resets on ")
   if at >= 0 {
    start := at+len("resets on "); if start+10 > len(s) { return Outcome{code = .Malformed} }
    rest := s[start+10:]
    if rest != "" {
     if rest[0] != ' ' && rest[0] != '\t' { return Outcome{code = .Malformed} }
     rest = strings.trim_space(rest)
     if len(rest) == 0 || rest[0] != '|' { return Outcome{code = .Malformed} }
    }
    date: [20]u8; copy(date[:10], transmute([]u8)s[start:start+10]); tail: string = "T00:00:00Z"; copy(date[10:], transmute([]u8)tail)
    v, ok := rfc3339_ms(string(date[:])); if !ok { return Outcome{code = .Malformed} }; reset = {true, v}
   }
  }
  index := -1; body := ""; suffix := ""
  if strings.has_prefix(l, "credits (") {
   index = 0; end := kiro_find(l, " covered in plan)"); if end < 9 { return Outcome{code = .Malformed} }
   body = s[9:end]; suffix = strings.trim_space(s[end+len(" covered in plan)"):])
  } else if strings.has_prefix(l, "trial credits:") { index = 1; body = strings.trim_space(s[len("trial credits:"):])
  } else if strings.has_prefix(l, "bonus credits:") { index = 2; body = strings.trim_space(s[len("bonus credits:"):]) }
  if index < 0 {
   // A damaged known label must not be hidden by a valid lower-priority
   // row. Unrelated metadata remains ignorable.
   if strings.has_prefix(l, "credits ") || l == "credits" ||
      strings.has_prefix(l, "trial credits") || strings.has_prefix(l, "bonus credits") {
    return Outcome{code = .Malformed}
   }
   continue
  }
  if rows[index].found { return Outcome{code = .Malformed} }
  sep := "/"; if index == 0 { sep = " of " }
  body_lower: [1024]u8
  for byte, i in transmute([]u8)body { c := byte; if c >= 'A' && c <= 'Z' { c += 32 }; body_lower[i] = c }
  split := kiro_find(string(body_lower[:len(body)]), sep); if split < 0 { return Outcome{code = .Malformed} }
  used, a := decimal_micros(strings.trim_space(body[:split])); limit, b := decimal_micros(strings.trim_space(body[split+len(sep):])); if !a || !b { return Outcome{code = .Malformed} }
  pct: Optional_U64
  if suffix != "" {
   if len(suffix) < 3 || suffix[0] != ',' || suffix[len(suffix)-1] != '%' { return Outcome{code = .Malformed} }
   p, ok := decimal_micros(strings.trim_space(suffix[1:len(suffix)-1])); if !ok { return Outcome{code = .Malformed} }; pct = {true, p}
  }
  rows[index] = {true, used, limit, pct}
 }
 selected := -1; for i in 0..<3 { if rows[i].found { selected = i; break } }
 if selected < 0 { return Outcome{code = .Malformed} }
 row := rows[selected]; window, credits, ok := credit_window(row.used, row.limit, row.percent); if !ok { return Outcome{code = .Malformed} }
 window.reset_ms = reset; credits.reset_ms = reset
 snapshot := Snapshot{key = key, observed_ms = observed, received_ms = received, window_count = 1, credits = credits}
 snapshot.windows[0] = window
 if !finish_snapshot(&snapshot, max_age) { return Outcome{code = .Malformed} }
 return Outcome{code = .Ok, snapshot = snapshot}
}
