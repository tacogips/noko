#+test
package agentpolicy
import "core:testing"
import agent "../../vendor/miko/agent"
@(test)
assessment_windows :: proc(t: ^testing.T) {
 s := Subscription_Snapshot{vendor = .Codex, source = .OAuth, captured_s = 100, status = .Available, window_count = 2}
 s.windows[0] = {kind = .Five_Hour, duration_s = 18000, has_reset = true, reset_s = 110}
 s.windows[1] = {kind = .Weekly, duration_s = 604800, utilization_bps = 2500}
 a := assess(.Codex, .OAuth, &s, 109, 20)
 testing.expect_value(t, a.status, Assessment_Status.Available)
 testing.expect_value(t, a.remaining_bps, u16(7500))
 a = assess(.Codex, .OAuth, &s, 110, 20)
 testing.expect(t, a.expired[0])
 testing.expect_value(t, assess(.Codex, .OAuth, &s, 120, 20).status, Assessment_Status.Expired)
 s.status = .Limit_Hit
 a = assess(.Codex, .OAuth, &s, 109, 20)
 testing.expect(t, a.status == .Limit_Hit && a.has_remaining && a.remaining_bps == 0)
}

@(test)
assessment_independent_boundaries :: proc(t: ^testing.T) {
 s := Subscription_Snapshot{vendor = .Codex, source = .OAuth, captured_s = 100, status = .Available, window_count = 3}
 s.windows[0] = {kind = .Other, duration_s = 1, utilization_bps = 9000, has_reset = true, reset_s = 105}
 s.windows[1] = {kind = .Weekly, duration_s = 604800, utilization_bps = 3000}
 s.windows[2] = {kind = .Five_Hour, duration_s = 18000, utilization_bps = 8000, hit = true}
 a := assess(.Codex, .OAuth, &s, 105, 10)
 testing.expect(t, a.status == .Limit_Hit && a.expired[0] && !a.expired[1] && a.has_remaining && a.remaining_bps == 0)
 testing.expect(t, a.window_count == 3 && a.windows[0].utilization_bps == 9000 && a.windows[1].duration_s == 604800)
 s.windows[2].hit = false
 a = assess(.Codex, .OAuth, &s, 105, 10)
 testing.expect(t, a.has_remaining && a.remaining_bps == 2000)
 s.window_count = 0
 s.has_credits = true
 s.credits = {unit = .USD, present = {.Balance}, balance = 0, used = 99}
 a = assess(.Codex, .OAuth, &s, 105, 10)
 testing.expect(t, a.status == .Available && !a.has_remaining && a.has_credits && .Balance in a.credits.present && a.credits.balance == 0 && a.credits.used == 0)
 s.status = .Limit_Hit
 a = assess(.Codex, .OAuth, &s, 105, 10)
 testing.expect(t, a.status == .Limit_Hit && a.has_remaining && a.remaining_bps == 0)
 testing.expect_value(t, assess(.Codex, .OAuth, &s, 110, 10).status, Assessment_Status.Expired)
 s.status = .Unauthorized
 testing.expect_value(t, assess(.Codex, .OAuth, &s, 110, 10).status, Assessment_Status.Unauthorized)
 s.status = .Token_Expired
 testing.expect_value(t, assess(.Codex, .OAuth, &s, 110, 10).status, Assessment_Status.Token_Expired)
 s.status = .Stale
 testing.expect_value(t, assess(.Codex, .OAuth, &s, 110, 10).status, Assessment_Status.Stale)
 s.status = .Unavailable
 testing.expect_value(t, assess(.Codex, .OAuth, &s, 110, 10).status, Assessment_Status.Unavailable)
}
@(test)
assessment_invalid :: proc(t: ^testing.T) {
 testing.expect_value(t, assess(.Codex, .OAuth, nil, 10, 1).status, Assessment_Status.Unavailable)
 testing.expect_value(t, assess(.Cursor, .OAuth, nil, 10, 1).status, Assessment_Status.Unsupported)
 s := Subscription_Snapshot{vendor = .Codex, source = .OAuth, captured_s = 11, status = .Available}
 testing.expect_value(t, assess(.Codex, .OAuth, &s, 10, 1).status, Assessment_Status.Invalid_Usage)
 s.captured_s = 10
 s.window_count = 9
 testing.expect_value(t, assess(.Codex, .OAuth, &s, 10, 1).status, Assessment_Status.Invalid_Usage)
 s.window_count = 1
 s.windows[0] = {kind = .Five_Hour, duration_s = 1}
 testing.expect_value(t, assess(.Codex, .OAuth, &s, 10, 1).status, Assessment_Status.Invalid_Usage)
 s.windows[0] = {kind = .Five_Hour, duration_s = 18000}
 a := assess(.Codex, .OAuth, &s, 10, 1)
 testing.expect(t, a.has_remaining && a.remaining_bps == 10000)
}

@(test)
assessment_contract_limits :: proc(t: ^testing.T) {
 s := Subscription_Snapshot{vendor = .Codex, source = .OAuth, captured_s = 0, status = .Available, window_count = 8}
 for i in 0..<8 {
  s.windows[i] = {kind = .Other, duration_s = 1, utilization_bps = u16(i * 1000)}
 }
 a := assess(.Codex, .OAuth, &s, 0, 1)
 testing.expect(t, a.status == .Available && a.window_count == 8 && a.remaining_bps == 3000)
 for i in 0..<8 { testing.expect_value(t, a.windows[i], s.windows[i]) }
 s.window_count = 9
 testing.expect_value(t, assess(.Codex, .OAuth, &s, 0, 1).status, Assessment_Status.Invalid_Usage)
 s.window_count = 1
 s.windows[0].utilization_bps = 10001
 testing.expect_value(t, assess(.Codex, .OAuth, &s, 0, 1).status, Assessment_Status.Invalid_Usage)
 s.windows[0].utilization_bps = 10000
 a = assess(.Codex, .OAuth, &s, 0, 1)
 testing.expect(t, a.status == .Limit_Hit && a.has_remaining && a.remaining_bps == 0)
 s.vendor = .ClaudeCode
 testing.expect_value(t, assess(.Codex, .OAuth, &s, 0, 1).status, Assessment_Status.Invalid_Usage)
 s.vendor = .Codex
 s.source = .CLI_Stdio
 testing.expect_value(t, assess(.Codex, .OAuth, &s, 0, 1).status, Assessment_Status.Invalid_Usage)
 testing.expect_value(t, assess(.Codex, .OAuth, &s, 0, 0).status, Assessment_Status.Invalid_Usage)
}

@(test)
assessment_credits_and_clock_limits :: proc(t: ^testing.T) {
 s := Subscription_Snapshot{vendor = .Codex, source = .OAuth, captured_s = max(u64) - 1, status = .Available, has_credits = true}
 s.credits = {unit = .Credits, present = {.Used, .Limit, .Balance, .Unlimited}, used = 1, limit = 2, balance = 0, unlimited = true}
 a := assess(.Codex, .OAuth, &s, max(u64), 2)
 testing.expect(t, a.status == .Available && a.has_credits && !a.has_remaining && a.credits == s.credits)
 testing.expect_value(t, assess(.Codex, .OAuth, &s, max(u64), 1).status, Assessment_Status.Expired)
 s.credits.used = -1
 testing.expect_value(t, assess(.Codex, .OAuth, &s, max(u64), 2).status, Assessment_Status.Invalid_Usage)
 s.credits.used = 0
 s.credits.balance = transmute(f64)u64(0x7ff8000000000000)
 testing.expect_value(t, assess(.Codex, .OAuth, &s, max(u64), 2).status, Assessment_Status.Invalid_Usage)
 s.credits.present = {.Used}
 a = assess(.Codex, .OAuth, &s, max(u64), 2)
 testing.expect(t, a.status == .Available && a.credits.balance == 0 && !a.credits.unlimited)
}

@(test)
assessment_rejects_invalid_data_before_status :: proc(t: ^testing.T) {
 s := Subscription_Snapshot{vendor = .Codex, source = .OAuth, captured_s = 10, status = .Unauthorized, window_count = 1}
 s.windows[0] = {kind = .Weekly, duration_s = 1}
 testing.expect_value(t, assess(.Codex, .OAuth, &s, 10, 5).status, Assessment_Status.Invalid_Usage)
 s.windows[0].duration_s = 604800
 testing.expect_value(t, assess(.Codex, .OAuth, &s, 10, 5).status, Assessment_Status.Unauthorized)
 s.has_credits = true
 s.credits = {unit = .USD, present = {.Balance}, balance = -1}
 testing.expect_value(t, assess(.Codex, .OAuth, &s, 10, 5).status, Assessment_Status.Invalid_Usage)
 s.credits.present = {}
 testing.expect_value(t, assess(.Codex, .OAuth, &s, 10, 5).status, Assessment_Status.Unauthorized)
 s.status = .Available
 s.has_credits = false
 s.windows[0] = {kind = .Weekly, duration_s = 604800, has_reset = true, reset_s = 10}
 a := assess(.Codex, .OAuth, &s, 10, 5)
 testing.expect(t, a.status == .Expired && a.expired[0] && !a.has_remaining)
}

@(test)
assessment_empty_credits_are_not_a_measurement :: proc(t: ^testing.T) {
 s := Subscription_Snapshot{vendor = .Codex, source = .OAuth, captured_s = 10, status = .Available, has_credits = true, credits = {unit = .USD}}
 a := assess(.Codex, .OAuth, &s, 10, 5)
 testing.expect(t, a.status == .Unavailable && a.has_credits && !a.has_remaining)
 s.window_count = 1
 s.windows[0] = {kind = .Other, duration_s = 1, has_reset = true, reset_s = 10}
 a = assess(.Codex, .OAuth, &s, 10, 5)
 testing.expect(t, a.status == .Expired && a.expired[0] && !a.has_remaining)
 s.credits.present = {.Balance}
 a = assess(.Codex, .OAuth, &s, 10, 5)
 testing.expect(t, a.status == .Available && a.has_credits && a.credits.balance == 0 && !a.has_remaining)
}

@(test)
assessment_empty_credits_preserve_live_window_and_status :: proc(t: ^testing.T) {
 s := Subscription_Snapshot{vendor = .Codex, source = .OAuth, captured_s = 10, status = .Available, has_credits = true, credits = {unit = .USD, balance = -1}, window_count = 1}
 s.windows[0] = {kind = .Other, duration_s = 1, utilization_bps = 2500, has_reset = true, reset_s = 11}
 a := assess(.Codex, .OAuth, &s, 10, 5)
 testing.expect(t, a.status == .Available && a.has_credits && a.credits.present == {} && a.credits.balance == 0)
 testing.expect(t, a.has_remaining && a.remaining_bps == 7500 && !a.expired[0])
 s.status = .Limit_Hit
 a = assess(.Codex, .OAuth, &s, 11, 5)
 testing.expect(t, a.status == .Limit_Hit && a.expired[0] && a.has_remaining && a.remaining_bps == 0)
 s.status = .Unauthorized
 a = assess(.Codex, .OAuth, &s, 11, 5)
 testing.expect(t, a.status == .Unauthorized && !a.has_credits && !a.has_remaining)
}

// A fresh explicit source limit takes precedence even without a measurement.
@(test)
assessment_limit_hit_without_measurements :: proc(t: ^testing.T) {
 s := Subscription_Snapshot{vendor = .Codex, source = .OAuth, captured_s = 10, status = .Limit_Hit}
 a := assess(.Codex, .OAuth, &s, 10, 5)
 testing.expect(t, a.status == .Limit_Hit && a.has_remaining && a.remaining_bps == 0 && !a.has_credits)
 s.window_count = 1
 s.windows[0] = {kind = .Other, duration_s = 1, has_reset = true, reset_s = 10}
 a = assess(.Codex, .OAuth, &s, 10, 5)
 testing.expect(t, a.status == .Limit_Hit && a.has_remaining && a.remaining_bps == 0 && a.expired[0])
 a = assess(.Codex, .OAuth, &s, 15, 5)
 testing.expect(t, a.status == .Expired && !a.has_remaining)
}

@(test)
assessment_absent_reset_does_not_publish_storage :: proc(t: ^testing.T) {
 s := Subscription_Snapshot{vendor = .Codex, source = .OAuth, captured_s = 10, status = .Available, window_count = 1}
 s.windows[0] = {kind = .Other, duration_s = 1, utilization_bps = 2500, reset_s = 9}
 a := assess(.Codex, .OAuth, &s, 10, 5)
 testing.expect(t, a.status == .Available && a.has_remaining && a.remaining_bps == 7500)
 testing.expect(t, !a.windows[0].has_reset && a.windows[0].reset_s == 0 && !a.expired[0])
 s.windows[0].has_reset = true
 a = assess(.Codex, .OAuth, &s, 10, 5)
 testing.expect(t, a.status == .Expired && a.windows[0].reset_s == 9 && a.expired[0])
}

@(test)
assessment_only_active_exhaustion_promotes_limit :: proc(t: ^testing.T) {
 s := Subscription_Snapshot{vendor = .Codex, source = .OAuth, captured_s = 10, status = .Available, has_credits = true, credits = {unit = .USD, present = {.Balance}, balance = 1}, window_count = 2}
 s.windows[0] = {kind = .Other, duration_s = 1, utilization_bps = 10000, has_reset = true, reset_s = 11}
 s.windows[1] = {kind = .Other, duration_s = 1, utilization_bps = 2500}
 a := assess(.Codex, .OAuth, &s, 10, 5)
 testing.expect(t, a.status == .Limit_Hit && a.has_remaining && a.remaining_bps == 0 && a.has_credits)
 a = assess(.Codex, .OAuth, &s, 11, 5)
 testing.expect(t, a.status == .Available && a.expired[0] && a.has_remaining && a.remaining_bps == 7500)
 s.windows[0].utilization_bps = 0
 s.windows[0].hit = true
 a = assess(.Codex, .OAuth, &s, 10, 5)
 testing.expect(t, a.status == .Limit_Hit && a.has_remaining && a.remaining_bps == 0)
 a = assess(.Codex, .OAuth, &s, 11, 5)
 testing.expect(t, a.status == .Available && a.expired[0] && a.remaining_bps == 7500)
}

// Exercise the reviewed fresh-assessment table across source status, window
// state and credit measurement. Expired exhausted windows must not constrain
// a live window, while an explicit source limit always supplies zero remaining.
@(test)
assessment_fresh_table_combinations :: proc(t: ^testing.T) {
 for source_limit in ([2]bool{false, true}) {
  for has_credits in ([2]bool{false, true}) {
  for measured in ([2]bool{false, true}) {
   if measured && !has_credits { continue }
   for window_case in 0..<4 {
    s := Subscription_Snapshot{vendor = .Codex, source = .OAuth, captured_s = 10, status = .Available, has_credits = has_credits, credits = {unit = .USD}}
    if source_limit { s.status = .Limit_Hit }
    if measured { s.credits.present = {.Balance} }
    switch window_case {
    case 1:
     s.window_count = 1
     s.windows[0] = {kind = .Other, duration_s = 1, utilization_bps = 10000, has_reset = true, reset_s = 10}
    case 2:
     s.window_count = 2
     s.windows[0] = {kind = .Other, duration_s = 1, utilization_bps = 10000, has_reset = true, reset_s = 10}
     s.windows[1] = {kind = .Other, duration_s = 1, utilization_bps = 2500}
    case 3:
     s.window_count = 1
     s.windows[0] = {kind = .Other, duration_s = 1, utilization_bps = 10000}
    }
    a := assess(.Codex, .OAuth, &s, 10, 5)
    testing.expect(t, a.has_credits == has_credits)
    if has_credits { testing.expect(t, a.credits.present == s.credits.present) } else { testing.expect(t, a.credits == {}) }
    testing.expect(t, a.window_count == s.window_count)
    if window_case == 1 || window_case == 2 { testing.expect(t, a.expired[0]) }
    if source_limit || window_case == 3 {
     testing.expect(t, a.status == .Limit_Hit && a.has_remaining && a.remaining_bps == 0)
    } else if window_case == 2 {
     testing.expect(t, a.status == .Available && a.has_remaining && a.remaining_bps == 7500)
    } else if measured {
     testing.expect(t, a.status == .Available && !a.has_remaining)
    } else if window_case == 1 {
     testing.expect(t, a.status == .Expired && !a.has_remaining)
    } else {
     testing.expect(t, a.status == .Unavailable && !a.has_remaining)
    }
   }
  }
  }
 }
}

// Window order affects the returned observations, but not the minimum live
// capacity. An expired exhausted window must never dominate a live one.
@(test)
assessment_window_permutations :: proc(t: ^testing.T) {
 windows := [3]Usage_Window{
  {kind = .Other, duration_s = 1, utilization_bps = 10000, has_reset = true, reset_s = 10},
  {kind = .Other, duration_s = 2, utilization_bps = 3000},
  {kind = .Other, duration_s = 3, utilization_bps = 7000},
 }
 for first in 0..<3 {
  for second in 0..<3 {
   if first == second { continue }
   third := 3 - first - second
   s := Subscription_Snapshot{vendor = .Codex, source = .OAuth, captured_s = 10, status = .Available, window_count = 3}
   s.windows[0], s.windows[1], s.windows[2] = windows[first], windows[second], windows[third]
   a := assess(.Codex, .OAuth, &s, 10, 5)
   testing.expect(t, a.status == .Available && a.has_remaining && a.remaining_bps == 3000)
   for i in 0..<3 {
    testing.expect_value(t, a.windows[i], s.windows[i])
    testing.expect_value(t, a.expired[i], s.windows[i].has_reset)
   }
  }
 }
}

// Every nonempty presence mask is a measurement, even when its values are
// zero. Storage for absent fields must not leak into the assessment.
@(test)
assessment_credit_presence_masks :: proc(t: ^testing.T) {
 for mask in 0..<16 {
  fields := transmute(bit_set[Credit_Field; u8])u8(mask)
  s := Subscription_Snapshot{vendor = .Codex, source = .OAuth, captured_s = 10, status = .Available, has_credits = true}
  s.credits = {unit = .USD, present = fields, used = 0, limit = 0, balance = 0, unlimited = true}
  a := assess(.Codex, .OAuth, &s, 10, 5)
  testing.expect(t, a.has_credits && a.credits.present == fields && !a.has_remaining)
  testing.expect_value(t, a.credits.unlimited, .Unlimited in fields)
  if mask == 0 {
   testing.expect_value(t, a.status, Assessment_Status.Unavailable)
  } else {
   testing.expect_value(t, a.status, Assessment_Status.Available)
  }
 }
}

// All six eligible usage providers across their source families, plus one
// unsupported source per provider and vendors with no eligible source.
@(test)
assessment_all_eligible_provider_source_pairs :: proc(t: ^testing.T) {
 pairs := [8]struct{v: agent.Vendor, good, bad: Source}{
  {.ClaudeCode, .CLI_Stdio, .CLI_Text},
  {.ClaudeCode, .OAuth, .CLI_JSON},
  {.Codex, .CLI_Stdio, .CLI_JSON},
  {.Codex, .Session_Fallback, .CLI_Text},
  {.KiroAcp, .CLI_Text, .OAuth},
  {.MuseAcp, .CLI_JSON, .CLI_Text},
  {.Antigravity, .CLI_JSON, .OAuth},
  {.Gemini, .CLI_JSON, .CLI_Stdio},
 }
 for pair in pairs {
  testing.expect_value(t, assess(pair.v, pair.good, nil, 10, 5).status, Assessment_Status.Unavailable)
  testing.expect_value(t, assess(pair.v, pair.bad, nil, 10, 5).status, Assessment_Status.Unsupported)
  s := Subscription_Snapshot{vendor = pair.v, source = pair.good, captured_s = 10, status = .Available, has_credits = true, credits = {unit = .USD, present = {.Balance}, balance = 3}}
  a := assess(pair.v, pair.good, &s, 10, 5)
  testing.expect(t, a.status == .Available && a.has_credits && a.credits.balance == 3)
  // A mismatched snapshot vendor or source is invalid usage, not a fallback.
  s.vendor = pair.v
  s.source = pair.bad
  testing.expect_value(t, assess(pair.v, pair.good, &s, 10, 5).status, Assessment_Status.Invalid_Usage)
 }
 for v in ([4]agent.Vendor{.Cursor, .CursorAcp, .OpenAi, .OpenRouter}) {
  testing.expect_value(t, assess(v, .OAuth, nil, 10, 5).status, Assessment_Status.Unsupported)
 }
}

// Invalid enum ordinals, unknown credit bits, zero-duration windows and
// Billing_Cycle windows.
@(test)
assessment_invalid_tags_and_billing_cycle :: proc(t: ^testing.T) {
 testing.expect_value(t, assess(agent.Vendor(99), .OAuth, nil, 10, 5).status, Assessment_Status.Invalid_Usage)
 testing.expect_value(t, assess(.Codex, Source(99), nil, 10, 5).status, Assessment_Status.Invalid_Usage)
 testing.expect_value(t, assess(.Codex, .Invalid, nil, 10, 5).status, Assessment_Status.Invalid_Usage)
 s := Subscription_Snapshot{vendor = .Codex, source = .OAuth, captured_s = 10, status = .Available, has_credits = true, credits = {unit = .USD, present = {.Balance}, balance = 1}}
 s.credits.unit = Credit_Unit(99)
 testing.expect_value(t, assess(.Codex, .OAuth, &s, 10, 5).status, Assessment_Status.Invalid_Usage)
 s.credits.unit = .USD
 s.credits.present = transmute(bit_set[Credit_Field; u8])u8(1 << 4)
 testing.expect_value(t, assess(.Codex, .OAuth, &s, 10, 5).status, Assessment_Status.Invalid_Usage)
 s.credits.present = {.Balance}
 s.window_count = 1
 s.windows[0] = {kind = Window_Kind(99), duration_s = 60}
 testing.expect_value(t, assess(.Codex, .OAuth, &s, 10, 5).status, Assessment_Status.Invalid_Usage)
 s.windows[0] = {kind = .Other, duration_s = 0}
 testing.expect_value(t, assess(.Codex, .OAuth, &s, 10, 5).status, Assessment_Status.Invalid_Usage)
 s.windows[0] = {kind = .Billing_Cycle, duration_s = 2592000, utilization_bps = 2500}
 a := assess(.Codex, .OAuth, &s, 10, 5)
 testing.expect(t, a.status == .Available && a.has_remaining && a.remaining_bps == 7500 && a.windows[0].kind == .Billing_Cycle)
 s.windows[0].duration_s = 0
 testing.expect_value(t, assess(.Codex, .OAuth, &s, 10, 5).status, Assessment_Status.Invalid_Usage)
 s.windows[0].duration_s = 2592000
 s.status = Subscription_Status(99)
 testing.expect_value(t, assess(.Codex, .OAuth, &s, 10, 5).status, Assessment_Status.Invalid_Usage)
}
