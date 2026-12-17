package main

import "core:fmt"
import policy "../.."

main :: proc() {
 values := [?]u64{0, 1, 2, 299999, 300000, 18446744073709551614, 18446744073709551615}
 for start in values {
  for last in values {
   if start > last { continue }
   for now in values {
    for budget in values {
     clock := policy.Deadline_Sample{start_ms = start, last_ms = last, budget_ms = budget}
     remaining, valid := policy.deadline_remaining(&clock, now)
     sampled := u64(0)
     if valid { sampled = clock.last_ms }
     fmt.printf("%d %d %d %d %t %d %d\n", start, last, now, budget, valid, sampled, remaining)
    }
   }
  }
 }
}
