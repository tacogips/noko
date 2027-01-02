// An independent importer of the public package: denied grants, failed
// allocation, release and borrowed lifetimes under a tracking allocator.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import wd "../../../odin/workflowdescription"

SOURCE :: `{"format":"noko-local-v1","id":"w","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"v"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

refuse_all :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	if mode == .Free || mode == .Free_All {return nil, .None}
	return nil, .Out_Of_Memory
}

check :: proc(condition: bool, what: string) {
	if !condition {
		fmt.eprintln("consumer failed:", what)
		os.exit(1)
	}
}

main :: proc() {
	if len(os.args) > 1 {
		replay_effective(os.args[1:])
		return
	}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	a := mem.tracking_allocator(&track)

	id := strings.clone("w")
	source := make([]u8, len(SOURCE))
	copy(source, SOURCE)
	request, parsed := wd.parse({"usage", id, "--structure", "--output", "json"}, a)
	check(parsed == .Ok, "parse")
	subject := wd.Subject{found = true, current = true, active = true, id = id, sequence = 1, source = source}

	denied, refusal := wd.describe(request, {read = true}, subject, a)
	check(refusal == .Unauthorized && len(denied.bytes) == 0, "denied grant")
	wd.release(&denied)

	starved, out_of_memory := wd.describe(request, {read = true, source = true}, subject, {refuse_all, nil})
	check(out_of_memory == .Out_Of_Memory && len(starved.bytes) == 0, "failed allocation")
	wd.release(&starved)

	report, ok := wd.describe(request, {read = true, source = true}, subject, a)
	check(ok == .None, "describe")
	// The report owns its bytes. Every borrowed input may now die.
	mem.zero_slice(source)
	delete(source)
	delete(id)
	want := `{"id":"w","nodes":[{"id":"n","kind":"literal","text":"v"}],"steps":[{"id":"s","nodeId":"n"}]}` + "\n"
	check(string(report.bytes[:]) == want, "owned report")
	wd.release(&report)
	check_effective(a)
	check(len(track.allocation_map) == 0 && len(track.bad_free_array) == 0, "balanced memory")
	fmt.println("consumer ok")
}
