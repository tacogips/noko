#+build !darwin
package pluginregistry_local

import "core:fmt"

// Private storage checks are implemented for Darwin only.
process_main :: proc(args: []string) -> int {
	fmt.eprintln("noko plugin: error: unsupported plugin storage on this platform")
	return 1
}
