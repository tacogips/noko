#+build !darwin
package host

import nr ".."
import "core:fmt"

// Other targets fail explicitly before any effect.
process_main :: proc(spelling: nr.Spelling, tail: []string) -> int {
	fmt.eprintln("INVALID_EXECUTION: unsupported execution request")
	return 2
}
