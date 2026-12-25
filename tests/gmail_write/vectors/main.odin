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
}
