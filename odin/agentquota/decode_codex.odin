package agentquota

@(private)
json_uint :: proc(data: []u8) -> (u64, bool) {
 if len(data) == 0 { return 0, false }
 n: u64
 for c in data {
  if c < '0' || c > '9' { return 0, false }
  d := u64(c - '0'); if n > (max(u64) - d) / 10 { return 0, false }; n = n * 10 + d
 }
 return n, true
}

@(private)
codex_window :: proc(data: []u8, name: Window_Name, session: bool, observed: u64) -> (Window, bool) {
 if len(data) == 0 || data[0] != '{' { return {}, false }
 other := [3]string{"window_minutes", "resets_at", "resets_in_seconds"}
 if session { other = {"limit_window_seconds", "reset_at", "reset_after_seconds"} }
 for name in other { _, exists := json_member(data, name); if exists { return {}, false } }
 raw, found := json_member(data, "used_percent"); if !found { return {}, false }
 pct, ok := decimal_micros(string(raw)); if !ok { return {}, false }
 duration_name := "limit_window_seconds"; absolute := "reset_at"; relative := "reset_after_seconds"
 if session { duration_name = "window_minutes"; absolute = "resets_at"; relative = "resets_in_seconds" }
 raw, found = json_member(data, duration_name); if !found { return {}, false }
 duration, valid := json_uint(raw); if !valid || duration == 0 { return {}, false }
 if session { if duration > u64(max(u32)) / 60 { return {}, false }; duration *= 60 }
 if duration > u64(max(u32)) { return {}, false }
 w := percent_window(name, pct); w.duration_seconds = {true, duration}
 a, has_a := json_member(data, absolute); b, has_b := json_member(data, relative)
 if has_a && string(a) != "null" {
  v, good := json_uint(a); if !good { return {}, false }; ms, fits := seconds_to_ms(v); if !fits { return {}, false }; w.reset_ms = {true, ms}
 }
 if has_b && string(b) != "null" {
  v, good := json_uint(b); if !good { return {}, false }; ms, fits := relative_reset(observed, v); if !fits || (w.reset_ms.present && w.reset_ms.value != ms) { return {}, false }; w.reset_ms = {true, ms}
 }
 return w, true
}

@(private)
codex_decode :: proc(data: []u8, key: Key, supplied: Optional_U64, received, max_age: u64) -> Outcome {
 if !json_document(data) { return Outcome{code = .Malformed} }
 provider: Optional_U64
 raw, found := json_member(data, "observed_ms")
 if found && string(raw) != "null" { n, ok := json_uint(raw); if !ok { return Outcome{code = .Malformed} }; provider = {true, n} }
 observed, observation_ok := observation(received, supplied, provider, key.source == .Session)
 if !observation_ok { return Outcome{code = .Malformed} }
 s := Snapshot{key = key, observed_ms = observed, received_ms = received}
 session := key.source == .Session
 limits := data
 wham_names := [2]string{"primary_window", "secondary_window"}
 session_names := [2]string{"primary", "secondary"}
 names := wham_names
 if session {
  names = session_names
  _, exists := json_member(data, "rate_limit"); if exists { return Outcome{code = .Malformed} }
  for name in wham_names {
   if _, mixed := json_member(data, name); mixed { return Outcome{code = .Malformed} }
  }
 } else {
  limits, found = json_member(data, "rate_limit")
  if !found || string(limits) == "null" {
   limits = nil
  } else if len(limits) == 0 || limits[0] != '{' {
   return Outcome{code = .Malformed}
  }
  for name in session_names {
   if _, mixed := json_member(data, name); mixed { return Outcome{code = .Malformed} }
   if _, mixed := json_member(limits, name); mixed { return Outcome{code = .Malformed} }
  }
 }
 kinds := [2]Window_Name{.Primary, .Secondary}
 for i in 0..<2 {
  row, exists := json_member(limits, names[i]); if !exists || string(row) == "null" { continue }
  w, ok := codex_window(row, kinds[i], session, observed); if !ok { return Outcome{code = .Malformed} }
  s.windows[s.window_count] = w; s.window_count += 1
 }
 credits, exists := json_member(data, "credits")
 if exists && string(credits) != "null" {
  if len(credits) == 0 || credits[0] != '{' { return Outcome{code = .Malformed} }
  c := Credits{present = true, unit = .Provider_Credits}
  flag_names := [2]string{"has_credits", "unlimited"}
  for name, i in flag_names {
   flag, present := json_member(credits, name); if !present || string(flag) == "null" { continue }
   if string(flag) != "true" && string(flag) != "false" { return Outcome{code = .Malformed} }
   if i == 0 { c.enabled = {true, string(flag) == "true"} } else { c.unlimited = {true, string(flag) == "true"} }
  }
  if !c.enabled.present && !c.unlimited.present { return Outcome{code = .Malformed} }
  balance, present := json_member(credits, "balance")
  if present && string(balance) != "null" {
   if len(balance) > 0 && balance[0] == '"' { decoded, ok := json_key(balance, 0, len(balance)); if !ok { return Outcome{code = .Malformed} }; n, valid := decimal_micros(string(decoded.bytes[:decoded.count])); if !valid { return Outcome{code = .Malformed} }; c.balance = {true, n}
   } else { n, valid := decimal_micros(string(balance)); if !valid { return Outcome{code = .Malformed} }; c.balance = {true, n} }
  }
  s.credits = c
 }
 if !finish_snapshot(&s, max_age) { return Outcome{code = .Malformed} }
 return Outcome{code = .Ok, snapshot = s}
}
