package agentquota

// Aliases are exclusive, including null values: ambiguity never chooses a winner.
@(private)
muse_alias :: proc(data: []u8, names: []string) -> (value: []u8, found, valid: bool) {
 valid = true
 for name in names {
  v, exists := json_member(data, name)
  if exists { if found { return nil, false, false }; value = v; found = true }
 }
 return
}

@(private)
muse_time :: proc(data: []u8, millis: bool) -> (u64, bool) {
 if len(data) > 0 && data[0] == '"' && !millis {
  s, ok := json_key(data, 0, len(data)); if !ok { return 0, false }
  return rfc3339_ms(string(s.bytes[:s.count]))
 }
 n, ok := json_uint(data); if !ok { return 0, false }
 if millis { return n, n <= 253402300799999 }
 return seconds_to_ms(n)
}

@(private)
muse_decode :: proc(data: []u8, key: Key, supplied: Optional_U64, received, max_age: u64) -> Outcome {
 if !json_document(data) { return Outcome{code = .Malformed} }
 allowance, has := json_member(data, "allowance")
 reason, has_reason := json_member(data, "reason")
 if has && string(allowance) != "null" {
  if has_reason || len(allowance) == 0 || allowance[0] != '{' { return Outcome{code = .Malformed} }
 } else {
  if !has_reason || len(reason) < 2 || reason[0] != '"' { return Outcome{code = .Malformed} }
  s, ok := json_key(reason, 0, len(reason)); if !ok { return Outcome{code = .Malformed} }
  switch string(s.bytes[:s.count]) {
  case "server_sent_no_usage": return Outcome{code = .Missing}
  case "not_logged_in", "api_key", "no_allowance": return Outcome{code = .Missing_Auth}
  case "unauthorized", "token_expired": return Outcome{code = .Unauthorized}
  case "rate_limit": return Outcome{code = .Rate_Limited}
  case: return Outcome{code = .Malformed}
  }
 }
 obs, present, valid := muse_alias(allowance, []string{"observedAtMs", "observed_at_ms", "observedAt", "observed_at"})
 if !valid { return Outcome{code = .Malformed} }
 provider: Optional_U64
 if present && string(obs) != "null" {
  _, ms1 := json_member(allowance, "observedAtMs"); _, ms2 := json_member(allowance, "observed_at_ms")
  n, ok := muse_time(obs, ms1 || ms2); if !ok { return Outcome{code = .Malformed} }; provider = {true, n}
 }
 observed, ok := observation(received, supplied, provider, false); if !ok { return Outcome{code = .Malformed} }
 s := Snapshot{key = key, observed_ms = observed, received_ms = received}
 for i in 0..<2 {
  row: []u8; exists: bool
  if i == 0 { row, exists, valid = muse_alias(allowance, []string{"window", "fiveHour", "five_hour"}) } else { row, exists = json_member(allowance, "weekly") }
  if !valid { return Outcome{code = .Malformed} }; if !exists || string(row) == "null" { continue }
  if len(row) == 0 || row[0] != '{' { return Outcome{code = .Malformed} }
  raw, found, good := muse_alias(row, []string{"usedPercent", "used_percent"}); if !good || !found { return Outcome{code = .Malformed} }
  pct, parsed := decimal_micros(string(raw)); if !parsed { return Outcome{code = .Malformed} }
  kind := Window_Name.Five_Hour; minutes: u64 = 300; if i == 1 { kind = .Seven_Day; minutes = 10080 }
  raw, found, good = muse_alias(row, []string{"windowDurationMins", "window_duration_mins"}); if !good { return Outcome{code = .Malformed} }
  if found && string(raw) != "null" { minutes, parsed = json_uint(raw); if !parsed || minutes == 0 || minutes > u64(max(u32))/60 { return Outcome{code = .Malformed} } }
  w := percent_window(kind, pct); w.duration_seconds = {true, minutes*60}
  raw, found, good = muse_alias(row, []string{"resetsAtMs", "resets_at_ms", "resetsAt", "resets_at"}); if !good { return Outcome{code = .Malformed} }
  if found && string(raw) != "null" {
   _, ms1 := json_member(row, "resetsAtMs"); _, ms2 := json_member(row, "resets_at_ms")
   n, valid_time := muse_time(raw, ms1 || ms2); if !valid_time { return Outcome{code = .Malformed} }; w.reset_ms = {true, n}
  }
  s.windows[s.window_count] = w; s.window_count += 1
 }
 if !finish_snapshot(&s, max_age) { return Outcome{code = .Malformed} }
 return Outcome{code = .Ok, snapshot = s}
}
