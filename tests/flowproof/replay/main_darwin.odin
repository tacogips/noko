package main

import "core:fmt"
import "core:io"
import "core:mem"
import "core:os"
import "core:strings"
import "publication"
import "selection"

main :: proc() {
	os.exit(replay(os.args[1:], io.to_writer(os.to_stream(os.stdout))))
}

@(private)
replay :: proc(args: []string, output: io.Writer) -> int {
	if !(len(args) == 2 && args[0] == "selection" ||
	     len(args) == 3 && args[0] == "publication") {
		fmt.eprintln("usage: flowproof-replay selection ABSOLUTE_INPUT_ITF")
		fmt.eprintln("       flowproof-replay publication ABSOLUTE_INPUT_ITF ABSOLUTE_OBSERVATION")
		return 2
	}
	for path, index in args[1:] {
		if !strings.has_prefix(path, "/") || strings.index_byte(path, 0) >= 0 {
			operand := "input ITF" if index == 0 else "observation"
			fmt.eprintfln("flowproof %s: %s must be an absolute path: %q", args[0], operand, path)
			return 2
		}
	}

	// Keep implicit temporary allocations scoped to this invocation as well
	// as the decoded records and filesystem fixtures owned by the comparators.
	a := context.allocator
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, a, a)
	defer mem.dynamic_arena_destroy(&scratch)
	context.temp_allocator = mem.dynamic_arena_allocator(&scratch)

	summary: string
	switch args[0] {
	case "selection":
		if !selection.check_trace(args[1], a) do return 1
		summary = "flowproof selection: 1 trace passed\n"
	case "publication":
		if !publication.check_trace(args[1], args[2], a) do return 1
		summary = "flowproof publication: 1 trace passed\n"
	}
	written, err := io.write_full(output, transmute([]byte)summary)
	if err != nil || written != len(summary) {
		fmt.eprintfln("flowproof %s: could not write replay summary: %v", args[0], err)
		return 1
	}
	return 0
}
