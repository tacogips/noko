package main

import "core:fmt"
import policy "../.."

main :: proc() {
 values := [?]u64{0, 1, 2, 299999, 300000, 18446744073709551614, 18446744073709551615}
 for start in values {
  for budget in values {
   for first in values {
    for second in values {
     for third in values {
     clock := policy.deadline_begin(start, budget)
     remaining1, valid1 := policy.deadline_remaining(&clock, first)
     remaining2, valid2 := policy.deadline_remaining(&clock, second)
     remaining3, valid3 := policy.deadline_remaining(&clock, third)
     fmt.printf("%d %d %d %d %d %t %d %t %d %t %d\n", start, budget, first, second, third, valid1, remaining1, valid2, remaining2, valid3, remaining3)
     }
    }
   }
  }
 }
}
