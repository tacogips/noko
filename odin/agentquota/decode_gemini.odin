package agentquota

// The two routes share a document format, never an identity.
@(private)
gemini_decode :: proc(data: []u8, key: Key, observed, received, max_age: u64) -> Outcome {
 if !json_document(data) { return Outcome{code = .Malformed} }
 product, found := json_member(data, "product")
 if !found || len(product) < 2 || product[0] != '"' { return Outcome{code = .Malformed} }
 decoded, ok := json_key(product, 0, len(product))
 if !ok || string(decoded.bytes[:decoded.count]) != "antigravity" { return Outcome{code = .Malformed} }
 quota, exists := json_member(data, "quota")
 if !exists || len(quota) == 0 || quota[0] != '{' { return Outcome{code = .Malformed} }
 s := Snapshot{key = key, observed_ms = observed, received_ms = received}
 names := [2]string{"gemini-5h", "gemini-weekly"}
 kinds := [2]Window_Name{.Five_Hour, .Seven_Day}
 durations := [2]u64{18000, 604800}
 disabled_count := 0
 for i in 0..<2 {
  row, present := json_member(quota, names[i]); if !present || string(row) == "null" { continue }
  if len(row) == 0 || row[0] != '{' { return Outcome{code = .Malformed} }
  disabled, has_disabled := json_member(row, "disabled")
  if has_disabled && string(disabled) != "null" {
   if string(disabled) != "true" && string(disabled) != "false" { return Outcome{code = .Malformed} }
   if string(disabled) == "true" { disabled_count += 1; continue }
  }
  raw, has_fraction := json_member(row, "remaining_fraction"); if !has_fraction { return Outcome{code = .Malformed} }
  fraction, valid := decimal_micros(string(raw)); if !valid || fraction > 1_000_000 { return Outcome{code = .Malformed} }
  w := percent_window(kinds[i], 100_000_000 - fraction * 100)
  w.duration_seconds = {true, durations[i]}
  absolute, has_absolute := json_member(row, "reset_time")
  if has_absolute && string(absolute) != "null" {
   if len(absolute) < 2 || absolute[0] != '"' { return Outcome{code = .Malformed} }
   value, valid_string := json_key(absolute, 0, len(absolute)); if !valid_string { return Outcome{code = .Malformed} }
   ms, valid_time := rfc3339_ms(string(value.bytes[:value.count])); if !valid_time { return Outcome{code = .Malformed} }
   w.reset_ms = {true, ms}
  }
  relative, has_relative := json_member(row, "reset_in_seconds")
  if has_relative && string(relative) != "null" {
   seconds, valid_seconds := json_uint(relative); if !valid_seconds { return Outcome{code = .Malformed} }
   ms, valid_time := relative_reset(observed, seconds)
   if !valid_time || (w.reset_ms.present && w.reset_ms.value != ms) { return Outcome{code = .Malformed} }
   w.reset_ms = {true, ms}
  }
  s.windows[s.window_count] = w; s.window_count += 1
 }
 if s.window_count == 0 && disabled_count > 0 { return Outcome{code = .Missing} }
 if !finish_snapshot(&s, max_age) { return Outcome{code = .Malformed} }
 return Outcome{code = .Ok, snapshot = s}
}
