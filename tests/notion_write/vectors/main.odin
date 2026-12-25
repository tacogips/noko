// Prints the production decisions for the table that
// odin/connectors/notion/proofs/Publish.lean prints from the model.
package main

import "core:fmt"
import notion "../../../odin/connectors/notion"

main :: proc() {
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
