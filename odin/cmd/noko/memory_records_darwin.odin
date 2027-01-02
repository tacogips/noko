#+build darwin
package main

import "../../topicmemory"
import memoryrecordcli "../../memoryrecordcli"
import "core:sys/posix"

// The only place that reads HOME for memory records. An unset HOME is empty,
// which the ambient root refuses.
memory_record_main :: proc(args: []string) -> int {
	if len(args) > 0 && args[0] == "topic" {return topicmemory.run(args[1:], 0, 1, 2)}
	return memoryrecordcli.run_with_home(args, string(posix.getenv("HOME")), 1, 2)
}
