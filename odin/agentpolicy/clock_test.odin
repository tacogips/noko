#+test
package agentpolicy

import "core:testing"

@(test)
deadline_boundaries :: proc(t: ^testing.T) {
 c := deadline_begin(max(u64) - 5, 5)
 remaining, ok := deadline_remaining(&c, max(u64) - 5)
 testing.expect(t, ok && remaining == 5)
 remaining, ok = deadline_remaining(&c, max(u64) - 1)
 testing.expect(t, ok && remaining == 1)
 remaining, ok = deadline_remaining(&c, max(u64))
 testing.expect(t, !ok && remaining == 0 && c.expired)
 _, ok = deadline_remaining(&c, max(u64) - 5)
 testing.expect(t, !ok)
}

@(test)
deadline_regression_and_zero :: proc(t: ^testing.T) {
 c := deadline_begin(100, 10)
 _, ok := deadline_remaining(&c, 104)
 testing.expect(t, ok)
 _, ok = deadline_remaining(&c, 103)
 testing.expect(t, !ok && c.expired)
 _, ok = deadline_remaining(&c, 105)
 testing.expect(t, !ok)
 zero := deadline_begin(0, 0)
 _, ok = deadline_remaining(&zero, 0)
 testing.expect(t, !ok)
 _, ok = deadline_remaining(nil, 0)
 testing.expect(t, !ok)
}

@(test)
deadline_monotonic_sequences :: proc(t: ^testing.T) {
 // Repeated observations do not spend the budget; elapsed time does.
 c := deadline_begin(50, 7)
 samples := [4]u64{50, 50, 52, 56}
 for now in samples {
  remaining, ok := deadline_remaining(&c, now)
  testing.expect(t, ok && remaining == 7 - (now - 50))
  testing.expect(t, c.last_ms == now && !c.expired)
 }
 remaining, ok := deadline_remaining(&c, 57)
 testing.expect(t, !ok && remaining == 0 && c.expired)
 last := c.last_ms
 remaining, ok = deadline_remaining(&c, 58)
 testing.expect(t, !ok && remaining == 0 && c.last_ms == last)

 // Regression from an intermediate observation is terminal even if the new
 // sample is still later than the original start.
 r := deadline_begin(50, 100)
 _, ok = deadline_remaining(&r, 70)
 testing.expect(t, ok)
 remaining, ok = deadline_remaining(&r, 69)
 testing.expect(t, !ok && remaining == 0 && r.expired && r.last_ms == 70)
 remaining, ok = deadline_remaining(&r, 71)
 testing.expect(t, !ok && remaining == 0 && r.last_ms == 70)
}

// The remaining budget depends on elapsed time, including repeated samples;
// expiration and regression must remain terminal for every later observation.
@(test)
deadline_small_domain_exhaustive :: proc(t: ^testing.T) {
 for start in u64(0)..<4 {
  for budget in u64(0)..<5 {
   for first in start..<(start + 6) {
    for second in start..<(start + 6) {
     c := deadline_begin(start, budget)
     remaining, ok := deadline_remaining(&c, first)
     expected_first := budget > 0 && first - start < budget
     testing.expect(t, ok == expected_first)
     if expected_first { testing.expect(t, remaining == budget - (first - start)) } else { testing.expect(t, remaining == 0) }
     remaining, ok = deadline_remaining(&c, second)
     expected_second := expected_first && second >= first && second - start < budget
     testing.expect(t, ok == expected_second)
     if expected_second { testing.expect(t, remaining == budget - (second - start)) } else { testing.expect(t, remaining == 0 && c.expired) }
    }
   }
  }
 }
}

// Subtraction must remain safe when a monotonic clock approaches u64's limit.
@(test)
deadline_near_maximum :: proc(t: ^testing.T) {
 max := ~u64(0)
 for offset in u64(0)..<4 {
  start := max - offset
  for budget in u64(1)..<5 {
   for delta in u64(0)..=offset {
    c := deadline_begin(start, budget)
    remaining, ok := deadline_remaining(&c, start + delta)
    expected := delta < budget
    testing.expect(t, ok == expected)
    if expected { testing.expect(t, remaining == budget - delta) } else { testing.expect(t, remaining == 0 && c.expired) }
   }
  }
 }
}
