package agentpolicy

// Deadline_Sample tracks the single monotonic budget of a reserved attempt.
// The owner must initialize it once and sample it at each policy boundary.
Deadline_Sample :: struct {
 start_ms, last_ms, budget_ms: u64,
 expired: bool,
}

// A zero budget is immediately expired. Regression and expiry are sticky.
deadline_begin :: proc(now_ms, budget_ms: u64) -> Deadline_Sample {
 return {start_ms = now_ms, last_ms = now_ms, budget_ms = budget_ms, expired = budget_ms == 0}
}

// Returns a positive remaining duration only while the budget is valid.
deadline_remaining :: proc(clock: ^Deadline_Sample, now_ms: u64) -> (remaining_ms: u64, valid: bool) {
 if clock == nil || clock.expired { return 0, false }
 if now_ms < clock.last_ms || now_ms < clock.start_ms {
  clock.expired = true
  return 0, false
 }
 clock.last_ms = now_ms
 elapsed := now_ms - clock.start_ms
 if elapsed >= clock.budget_ms {
  clock.expired = true
  return 0, false
 }
 return clock.budget_ms - elapsed, true
}
