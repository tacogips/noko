// Prints the production decisions for the table that
// odin/connectors/gmailwrite/proofs/Upload.lean prints from the model.
package main

import "core:fmt"
import gmailwrite "../../../odin/connectors/gmailwrite"

step_name :: proc(s: gmailwrite.Upload_Step) -> string {
	switch s {
	case .Send:     return "send"
	case .Ask:      return "ask"
	case .Accepted: return "accepted"
	case .Refused:  return "refused"
	case .Unknown:  return "unknown"
	}
	return "unexpected"
}

main :: proc() {
	Case :: struct {
		name:  string,
		event: gmailwrite.Upload_Event,
	}
	events := [?]Case {
		{"done", {kind = .Done}},
		{"incomplete", {kind = .Incomplete, have = 0}},
		{"incomplete", {kind = .Incomplete, have = 1}},
		{"incomplete", {kind = .Incomplete, have = 2}},
		{"incomplete", {kind = .Incomplete, have = 3}},
		{"incomplete", {kind = .Incomplete, have = 4}},
		{"refused", {kind = .Refused}},
		{"lost", {kind = .Lost}},
		{"unsent", {kind = .Unsent}},
	}
	for offset in 0 ..< 3 {
		for asking in ([]bool{false, true}) {
			for unsure in ([]bool{false, true}) {
				for requests in ([]int{1, 15, 16}) {
					for c in events {
						u := gmailwrite.Upload{total = 3, offset = offset, requests = requests, asking = asking, unsure = unsure}
						t, step := gmailwrite.upload_next(u, c.event)
						fmt.printfln(
							"%d %d %d %d %s %d -> %d %d %d %d %s",
							offset, int(asking), int(unsure), requests, c.name, c.event.have,
							t.offset, int(t.asking), int(t.unsure), t.requests, step_name(step),
						)
					}
				}
			}
		}
	}
	resources()
}

// The rows of the two resource bounds, after those of the steps.
resources :: proc() {
	for stalls in ([]int{1, 2}) {
		for offset in ([]int{0, 1}) {
			for unsure in ([]bool{false, true}) {
				for have in ([]int{offset, offset + 1}) {
					u := gmailwrite.Upload{total = 3, offset = offset, requests = 1, unsure = unsure, stalls = stalls}
					t, step := gmailwrite.upload_next(u, {kind = .Incomplete, have = have})
					fmt.printfln("stall %d %d %d %d -> %d %d %d %s", offset, int(unsure), stalls, have, t.offset, t.stalls, t.requests, step_name(step))
				}
			}
		}
	}
	// requests, bytes, total, piece. MOST is the longest message whose three
	// copies fit an int.
	MOST :: max(int) / 3
	for row in ([][4]int {
		{0, 0, 3, 0}, {15, 0, 3, 3}, {16, 0, 3, 0}, {0, 6, 3, 3}, {0, 7, 3, 3}, {0, 9, 3, 0}, {0, 9, 3, 1}, {1, 0, 0, 0},
		{0, 0, MOST, 1}, {0, 0, MOST + 1, 0}, {0, 3 * MOST, MOST, 1}, {0, 3 * MOST, MOST, 0},
	}) {
		b, fits := gmailwrite.budget_admit({requests = row[0], bytes = row[1], total = row[2]}, row[3])
		if fits {
			fmt.printfln("budget %d %d %d %d -> %d %d", row[0], row[1], row[2], row[3], b.requests, b.bytes)
		} else {
			fmt.printfln("budget %d %d %d %d -> no", row[0], row[1], row[2], row[3])
		}
	}
}
