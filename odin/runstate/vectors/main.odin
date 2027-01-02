package main

import "core:fmt"
import rs ".."

main :: proc() {
	starts := [2]u64{0, max(u64)-40}
	delays := [5]u64{0, 1, 5, 10, 40}
	times := [10]u64{0, 9, 10, 11, 12, 14, 15, 16, 39, 40}
	for start in starts {
		for delay in delays {
			h := rs.Header{start_ms = start, deadline_ms = 40, stall_ms = delay}
			for dt in times {
				for flags in 0..<32 {
					active: [2]rs.Active
					for &slot, i in active {
						slot.key.ticket.serial = 3-u32(i)
						if flags & (2 >> uint(i)) != 0 {
							slot.phase = .Dispatched
							slot.last_progress_ms = start + 10 - 2*u64(i)
						}
					}
					sample := rs.Sample{now_ms = start+dt, cancel = flags & 4 != 0}
					g := rs.decide_priority(h, start+10, active[:], sample, flags & 8 != 0, flags & 16 != 0)
					fmt.println(start, delay, dt, flags, u8(g.priority), g.decisive.ticket.serial)
				}
			}
		}
	}
}
