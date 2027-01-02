// The table of upload_next, row for row as proofs/Upload.lean prints it
// (docs/migration/noko-gdocs-write.md, section 7). write_check.py compares.
package main

import "core:fmt"
import googledocs "../../../odin/connectors/googledocs"

Range :: struct {
	offset, end: u64,
}

main :: proc() {
	ranges := [?]Range{{0, 5}, {0, 10}, {4, 5}, {4, 10}, {9, 10}}
	// -1 is a complete answer.
	answers := [?]int{-1, 0, 3, 4, 5, 9, 10, 11}
	names := [googledocs.Upload_Step]string {
		.Invalid = "invalid",
		.Again   = "again",
		.Done    = "done",
		.Unknown = "unknown",
	}
	for r in ranges {
		for stalls in ([]int{0, 2, 3}) {
			for parts in ([]int{0, 254, 255}) {
				for answer in answers {
					u := googledocs.Upload{offset = r.offset, total = 10, stalls = stalls, parts = parts}
					complete := answer < 0
					next, step := googledocs.upload_next(u, r.end, complete, complete ? 0 : u64(answer))
					fmt.printf("%d %d %d %d ", r.offset, r.end, stalls, parts)
					if complete {
						fmt.print("c")
					} else {
						fmt.print(answer)
					}
					fmt.printfln(" -> %s %d %d %d", names[step], next.offset, next.stalls, next.parts)
				}
			}
		}
	}
}
