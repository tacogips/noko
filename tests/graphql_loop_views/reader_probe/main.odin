// An external consumer of the findings reader. It loads one run with its
// finding sets, waits for one line on stdin while the parent may replace
// evidence, then prints the answer of the final confirmation.
//
//   reader_probe ROOT RUN_ID REVISION DEFINITION [exhaust]
//
// With exhaust it instead fails each reader allocation in turn until one load
// of the two finding sets succeeds. No failed load may expose a set.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:sys/posix"
import runhost "../../../odin/runhost"

fail :: proc(why: string) {
	fmt.eprintln("reader probe:", why)
	os.exit(1)
}

// Refuses every allocation after left of them.
Budget :: struct {
	backing: mem.Allocator,
	left:    int,
}

budget_proc :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location,
) -> ([]u8, mem.Allocator_Error) {
	b := (^Budget)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if b.left == 0 { return nil, .Out_Of_Memory }
		b.left -= 1
	}
	return b.backing.procedure(b.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

exhaust :: proc(root: string, id, revision: u64, definition: [32]u8) {
	facts := new(runhost.Loop_Facts)
	defer free(facts)
	for allowance in 0 ..< 4096 {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		budget := Budget{mem.tracking_allocator(&track), allowance}
		succeeded := false
		reader, opened := runhost.loop_reader_open(root, mem.Allocator{budget_proc, &budget})
		if opened == .None {
			reason := runhost.loop_reader_load(reader, id, revision, definition, facts, true)
			groups, held := runhost.loop_reader_findings(reader, id)
			if reason == .None {
				if !held || len(groups) != 2 { fail("a load without both sets") }
				succeeded = true
				// No memory for the final fence drops the loaded sets.
				budget.left = 0
				if runhost.loop_reader_confirm(reader) == .None { fail("confirmed without memory") }
				_, held = runhost.loop_reader_findings(reader, id)
				if held { fail("sets after a refused confirmation") }
			} else if held {
				fail("sets after a refused load")
			}
			if !runhost.loop_reader_close(reader) { fail("close") }
		}
		if len(track.allocation_map) != 0 || len(track.bad_free_array) != 0 { fail("memory") }
		mem.tracking_allocator_destroy(&track)
		if succeeded {
			if allowance == 0 { fail("no allocation was refused") }
			fmt.println("exhausted")
			return
		}
	}
	fail("no load succeeded")
}

main :: proc() {
	if len(os.args) < 5 || len(os.args) > 6 || len(os.args[4]) != 64 { fail("usage") }
	id, id_ok := strconv.parse_u64_of_base(os.args[2], 10)
	revision, revision_ok := strconv.parse_u64_of_base(os.args[3], 10)
	if !id_ok || !revision_ok { fail("usage") }
	definition: [32]u8
	for &b, i in definition {
		value, ok := strconv.parse_u64_of_base(os.args[4][2 * i:2 * i + 2], 16)
		if !ok { fail("usage") }
		b = u8(value)
	}
	if len(os.args) == 6 {
		if os.args[5] != "exhaust" { fail("usage") }
		exhaust(os.args[1], id, revision, definition)
		return
	}

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	allocator := mem.tracking_allocator(&track)

	reader, opened := runhost.loop_reader_open(os.args[1], allocator)
	if opened != .None { fail("open") }
	facts := new(runhost.Loop_Facts)
	defer free(facts)
	if runhost.loop_reader_load(reader, id, revision, definition, facts, true) != .None { fail("load") }
	groups, loaded := runhost.loop_reader_findings(reader, id)
	if !loaded { fail("no findings") }
	fmt.printf("loaded %d\n", len(groups))

	line: [1]u8
	for {
		n := posix.read(0, raw_data(line[:]), 1)
		if n <= 0 { fail("input ended") }
		if line[0] == '\n' { break }
	}
	confirmed := runhost.loop_reader_confirm(reader)
	_, held := runhost.loop_reader_findings(reader, id)
	fmt.printf("confirm %v findings=%v\n", confirmed, held)

	if !runhost.loop_reader_close(reader) { fail("close") }
	if len(track.allocation_map) != 0 || len(track.bad_free_array) != 0 { fail("memory") }
	mem.tracking_allocator_destroy(&track)
}
