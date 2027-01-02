#+build !darwin
package containercli

import "core:fmt"

// The private registry store is admitted on macOS only.
process_main :: proc(args: []string) -> int {
	fmt.eprintln("container profile management is unsupported on this platform")
	return 1
}
