// Test-only crash harness for the memory store. Built with
// -define:MEMORY_FAULTS=true, it applies one mutation and exits the whole
// process at the named publication barrier, leaving any hot journal on disk.
// Real CLI processes then reopen the same private store.
//
// usage: harness STORE POINT SCOPE KEY VERB EXPECTED DELIVERY < VALUE
//   POINT is after_blob, after_row, after_commit or none.
package main

import memory "../../../odin/memory"
import store "../../../odin/memory/store"
import "core:c"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:sys/posix"

point: store.Fault_Point

exit_at :: proc(p: store.Fault_Point) -> store.Error {
	if p == point {
		posix._exit(77)
	}
	return .None
}

main :: proc() {
	args := os.args
	if len(args) != 8 {
		fmt.eprintln("usage: harness STORE POINT SCOPE KEY VERB EXPECTED DELIVERY")
		os.exit(2)
	}
	switch args[2] {
	case "after_blob":
		point = .After_Blob
		store.hook = exit_at
	case "after_row":
		point = .After_Row
		store.hook = exit_at
	case "after_commit":
		point = .After_Commit
		store.hook = exit_at
	case "none":
	case:
		os.exit(2)
	}
	verb: memory.Verb
	switch args[5] {
	case "put":
		verb = .Put
	case "update":
		verb = .Update
	case "delete":
		verb = .Delete
	case:
		os.exit(2)
	}
	expected, ok := strconv.parse_u64(args[6])
	if !ok {
		os.exit(2)
	}
	buf: [memory.MAX_VALUE + 1]u8
	n := 0
	for n < len(buf) {
		got := posix.read(0, raw_data(buf[n:]), c.size_t(uint(len(buf) - n)))
		if got <= 0 {
			break
		}
		n += int(got)
	}
	req := memory.Request{scope = args[3], key = args[4], delivery = args[7], verb = verb, expected = expected}
	rev, replayed, err := store.mutate(args[1], req, buf[:n])
	if err != .None {
		fmt.eprintln("harness error", err)
		os.exit(1)
	}
	fmt.printf("%d\t%d\t%v\t%v\n", rev.version, rev.parent, rev.state, replayed)
}
