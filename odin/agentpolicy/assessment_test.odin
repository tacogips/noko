package agentpolicy
import "core:testing"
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
 testing.expect(t, a.status == .Available && a.expired[0] && !a.expired[1] && a.has_remaining && a.remaining_bps == 0)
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
 testing.expect(t, a.status == .Available && a.has_remaining && a.remaining_bps == 0)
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
