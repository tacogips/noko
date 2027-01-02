package main

import "core:fmt"
import policy "../.."

main :: proc() {
 values := [?]u32{0, 1, 2, 4095, 4096, 4294967294, 4294967295}
 for used in values {
  for cap in values {
   ticket := policy.Ticket{attempt = {run = 1, generation = 1, owner = 1, execution = 1, step = 1, node = 1}, serial = 1}
   state := policy.Lifecycle{ticket = ticket, phase = .Running, max_events = cap, max_bytes = 1, events = used}
   policy.lifecycle_observe(&state, ticket, 0, false, false, false)
   fmt.printf("%d %d %t %d\n", used, cap, state.phase == .Running, state.events)
  }
 }
}
