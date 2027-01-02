package agentquota

// These projections run only after json_document has validated the entire
// bounded document, including decoded-key uniqueness.
@(private)
json_member :: proc(data: []u8, name: string) -> (value: []u8, found: bool) {
 p := Json_Scan{data = data}; json_ws(&p)
 if p.pos >= len(data) || data[p.pos] != '{' { return nil, false }
 p.pos += 1; json_ws(&p)
 for p.pos < len(data) && data[p.pos] != '}' {
  start := p.pos; end, ok := json_string_end(data, start); if !ok { return nil, false }
  key, valid := json_key(data, start, end); if !valid { return nil, false }
  p.pos = end; json_ws(&p); p.pos += 1; json_ws(&p)
  start = p.pos
  if !json_value(&p, 1) { return nil, false }
  if string(key.bytes[:key.count]) == name { return data[start:p.pos], true }
  json_ws(&p)
  if p.pos < len(data) && data[p.pos] == ',' { p.pos += 1; json_ws(&p) } else { break }
 }
 return nil, false
}

@(private)
claude_window :: proc(data: []u8, name: Window_Name, duration: u64) -> (Window, bool) {
 if len(data) == 0 || data[0] != '{' { return {}, false }
 raw, found := json_member(data, "utilization"); if !found { return {}, false }
 used, ok := decimal_micros(string(raw)); if !ok { return {}, false }
 w := percent_window(name, used); w.duration_seconds = {true, duration}
 reset, has_reset := json_member(data, "resets_at")
 if has_reset && string(reset) != "null" {
  if len(reset) < 2 || reset[0] != '"' { return {}, false }
  // RFC3339 contains only ASCII; decoded escapes are accepted via json_key.
  decoded, valid := json_key(reset, 0, len(reset)); if !valid { return {}, false }
  ms, valid_time := rfc3339_ms(string(decoded.bytes[:decoded.count])); if !valid_time { return {}, false }
  w.reset_ms = {true, ms}
 }
 return w, true
}

@(private)
claude_decode :: proc(data: []u8, key: Key, observed, received, max_age: u64) -> Outcome {
 if !json_document(data) { return Outcome{code = .Malformed} }
 s := Snapshot{key = key, observed_ms = observed, received_ms = received}
 names := [2]string{"five_hour", "seven_day"}
 kinds := [2]Window_Name{.Five_Hour, .Seven_Day}
 durations := [2]u64{18000, 604800}
 for i in 0..<2 {
  raw, found := json_member(data, names[i]); if !found || string(raw) == "null" { continue }
  w, ok := claude_window(raw, kinds[i], durations[i]); if !ok { return Outcome{code = .Malformed} }
  s.windows[s.window_count] = w; s.window_count += 1
 }
 extra, found := json_member(data, "extra_usage")
 if found && string(extra) != "null" {
  credits, ok := claude_credits(extra)
  if !ok { return Outcome{code = .Malformed} }
  s.credits = credits
 }
 if !finish_snapshot(&s, max_age) { return Outcome{code = .Malformed} }
 return Outcome{code = .Ok, snapshot = s}
}

@(private)
claude_credits :: proc(data: []u8) -> (Credits, bool) {
 if len(data) == 0 || data[0] != '{' { return {}, false }
 enabled, found := json_member(data, "is_enabled")
 if !found || (string(enabled) != "true" && string(enabled) != "false") { return {}, false }
 c := Credits{present = true, unit = .USD, enabled = {true, string(enabled) == "true"}}
 names := [3]string{"used_credits", "monthly_limit", "utilization"}
 for i in 0..<3 {
  raw, exists := json_member(data, names[i])
  if !exists || string(raw) == "null" { continue }
  value, ok := decimal_micros(string(raw)); if !ok { return {}, false }
  if i < 2 { value = (value + 50) / 100 }
  switch i {
  case 0: c.used = {true, value}
  case 1: c.limit = {true, value}
  case 2: c.used_percent = {true, value}
  }
 }
 return c, true
}
