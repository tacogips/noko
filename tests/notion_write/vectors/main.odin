// Prints the production decisions for the table that
// odin/connectors/notion/proofs/Publish.lean prints from the model.
package main

import "core:fmt"
import "core:os"
import notion "../../../odin/connectors/notion"

checkpoint_vectors :: proc() {
	for op in 0 ..< 5 {
		for phase in 1 ..= 3 {
			for owner in 0 ..= 2 {
				for fact in 0 ..= 6 {
					state := notion.Checkpoint_State{
						phase = notion.Checkpoint_Phase(phase), chunks = 3,
						owner = owner, live = fact != 1, sent = fact == 2,
					}
					allowed := notion.checkpoint_step(&state, notion.Checkpoint_Operation(op), 1,
						fact != 3, fact != 4, fact != 5, fact == 6)
					fmt.printfln("checkpoint %d %d %d %d %d", op, phase, owner, fact, allowed ? 1 : 0)
				}
			}
		}
	}
}

main :: proc() {
	if len(os.args) == 2 && os.args[1] == "checkpoint" {
		checkpoint_vectors()
		return
	}
	for count in ([]int{0, 1, 99, 100}) {
		for nested in ([]int{0, 899, 900}) {
			for bytes in ([]int{2, 399486, 399487, 399488}) {
				for n in ([]int{0, 1}) {
					for b in ([]int{0, 1}) {
						fits := notion.append_fits(count, nested, bytes, n, b)
						fmt.printfln("fits %d %d %d %d %d %d", count, nested, bytes, n, b, fits ? 1 : 0)
					}
				}
			}
		}
	}
}
