#+build darwin
package main

import memoryrecordcli "../../memoryrecordcli"
import "core:sys/posix"

// The only place that reads HOME for memory records. An unset HOME is empty,
// which the ambient root refuses.
memory_record_main :: proc(args: []string) -> int {
	return memoryrecordcli.run_with_home(args, string(posix.getenv("HOME")), 1, 2)
}
