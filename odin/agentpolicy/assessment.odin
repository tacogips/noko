package agentpolicy

import "core:math"
import agent "../../vendor/miko/agent"

// Subscription observations are supplied by the caller; assessment performs no IO.
Subscription_Status :: enum u8 { Invalid, Available, Limit_Hit, Unauthorized, Token_Expired, Unavailable, Stale }
Assessment_Status :: enum u8 { Invalid_Usage, Unsupported, Unavailable, Unauthorized, Token_Expired, Stale, Expired, Available, Limit_Hit }
Window_Kind :: enum u8 { Invalid, Five_Hour, Weekly, Billing_Cycle, Other }
Credit_Unit :: enum u8 { Invalid, USD, Credits }
Credit_Field :: enum u8 { Used, Limit, Balance, Unlimited }
Credits :: struct {
 unit: Credit_Unit,
 present: bit_set[Credit_Field; u8],
 used, limit, balance: f64,
 unlimited: bool,
}
Usage_Window :: struct {
 kind: Window_Kind,
 duration_s: u64,
 utilization_bps: u16,
 hit: bool,
 has_reset: bool,
 reset_s: u64,
}
Subscription_Snapshot :: struct {
 vendor: agent.Vendor,
 source: Source,
 captured_s: u64,
 status: Subscription_Status,
 has_credits: bool,
 credits: Credits,
 window_count: u8,
 windows: [8]Usage_Window,
}
Assessment :: struct {
 status: Assessment_Status,
 has_remaining: bool,
 remaining_bps: u16,
 has_credits: bool,
 credits: Credits,
 window_count: u8,
 windows: [8]Usage_Window,
 expired: [8]bool,
}

@(private)
valid_amount :: proc(x: f64) -> bool {
 return !math.is_nan(x) && !math.is_inf(x) && x >= 0
}

// A nil snapshot denotes an absent observation, distinct from an explicit status.
assess :: proc(vendor: agent.Vendor, source: Source, snapshot: ^Subscription_Snapshot, now_s, ttl_s: u64) -> (out: Assessment) {
 out.status = .Invalid_Usage
 if !agent.vendor_valid(vendor) || source <= .Invalid || source > .CLI_JSON || ttl_s == 0 { return }
 info := agent.vendor_info(vendor)
 caps, reason := capabilities(info.id)
 if reason != .None { return }
 if source not_in caps.sources { out.status = .Unsupported; return }
 if snapshot == nil { out.status = .Unavailable; return }
 s := snapshot^
 if s.vendor != vendor || s.source != source || s.captured_s > now_s || s.window_count > 8 || s.status <= .Invalid || s.status > .Stale { return }
 if s.has_credits {
  c := s.credits
  known: bit_set[Credit_Field; u8] = {.Used, .Limit, .Balance, .Unlimited}
  if c.unit <= .Invalid || c.unit > .Credits || c.present - known != {} { return }
  if (.Used in c.present && !valid_amount(c.used)) || (.Limit in c.present && !valid_amount(c.limit)) || (.Balance in c.present && !valid_amount(c.balance)) { return }
 }
 for i in 0..<int(s.window_count) {
  w := s.windows[i]
  if w.kind <= .Invalid || w.kind > .Other || w.duration_s == 0 || w.utilization_bps > 10000 { return }
  if (w.kind == .Five_Hour && w.duration_s != 18000) || (w.kind == .Weekly && w.duration_s != 604800) { return }
 }
 #partial switch s.status {
 case .Unauthorized: out.status = .Unauthorized; return
 case .Token_Expired: out.status = .Token_Expired; return
 case .Unavailable: out.status = .Unavailable; return
 case .Stale: out.status = .Stale; return
 }
 if now_s - s.captured_s >= ttl_s { out.status = .Expired; return }
 out.has_credits = s.has_credits
 if s.has_credits {
  out.credits.unit = s.credits.unit
  out.credits.present = s.credits.present
  if .Used in s.credits.present { out.credits.used = s.credits.used }
  if .Limit in s.credits.present { out.credits.limit = s.credits.limit }
  if .Balance in s.credits.present { out.credits.balance = s.credits.balance }
  if .Unlimited in s.credits.present { out.credits.unlimited = s.credits.unlimited }
 }
 out.window_count = s.window_count
 any_expired := false
 for i in 0..<int(s.window_count) {
  w := s.windows[i]
  out.windows[i] = w
  // An absent reset has no value; do not expose unused caller storage as
  // an observed reset in the returned snapshot.
  if !w.has_reset { out.windows[i].reset_s = 0 }
  if w.has_reset && w.reset_s <= now_s { out.expired[i] = true; any_expired = true; continue }
  remaining: u16 = 10000 - w.utilization_bps
  if w.hit { remaining = 0 }
  if !out.has_remaining || remaining < out.remaining_bps { out.remaining_bps = remaining }
  out.has_remaining = true
 }
 if s.status == .Limit_Hit { out.status = .Limit_Hit; out.has_remaining = true; out.remaining_bps = 0; return }
 if out.has_remaining && out.remaining_bps == 0 { out.status = .Limit_Hit; return }
 // An explicitly supplied credits object with no present fields carries no
 // measurement. Preserve it in the result, but do not report availability
 // solely on the strength of an empty object.
 if !out.has_remaining && (!out.has_credits || out.credits.present == {}) {
  if any_expired { out.status = .Expired } else { out.status = .Unavailable }
  return
 }
 out.status = .Available
 return
}
