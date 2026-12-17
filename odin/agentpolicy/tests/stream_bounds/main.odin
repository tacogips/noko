package main

import "core:fmt"
import policy "../.."

main :: proc() {
 values := [?]u64{0, 1, 2, 1048575, 1048576, 18446744073709551614, 18446744073709551615}
 for used in values {
  for n in values {
   for cap in values {
    ticket := policy.Ticket{attempt = {run = 1, generation = 1, owner = 1, execution = 1, step = 1, node = 1}, serial = 1}
    state := policy.Lifecycle{ticket = ticket, phase = .Running, max_events = 1, max_bytes = cap, bytes = used}
    policy.lifecycle_observe(&state, ticket, n, false, false, false)
    fmt.printf("%d %d %d %t %d\n", used, n, cap, state.phase == .Running, state.bytes)
   }
  }
 }
}
