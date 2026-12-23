package main

// Independent public consumer of the inspection read. It imports no durable
// host. Arguments are fixture parameters of this test program. The library
// receives typed values and returns a typed result.
//
// usage: inspect FILE agent|compute

import fg "../../../odin/flowgraph"
import "core:fmt"
import "core:mem"
import "core:os"

hex :: proc(digest: [32]u8) {
	for b in digest {fmt.printf("%02x", b)}
}

run :: proc(a: mem.Allocator) -> int {
	if len(os.args) != 3 {return 2}
	data, err := os.read_entire_file(os.args[1], a)
	if err != nil {return 2}
	res, res_err := new(fg.Read_Result, a)
	if res_err != nil {return 1}
	defer free(res, a)
	detail, detail_err := new(fg.Detail, a)
	if detail_err != nil {return 1}
	defer free(detail, a)
	code := fg.read_view(data, .Plain, os.args[2] == "agent", res, detail, a)
	// The result must not borrow the input.
	mem.zero_slice(data)
	delete(data, a)

	name := fg.code_text(code)
	if code == .None {name = "none"}
	fmt.printf("inspect code=%s executable=%v digests=%v entry=%d nodes=%d steps=%d edges=%d diagnostics=%d\n",
		name, res.executable, res.has_digests, res.entry, res.node_count, res.step_count, res.edge_count, res.diag_count)
	fmt.print("revision=")
	hex(res.revision)
	fmt.print("\ninstance=")
	hex(res.instance)
	fmt.print("\n")
	for i in 0 ..< res.step_count {fmt.printf("step index=%d node=%d\n", i, res.step_node[i])}
	for i in 0 ..< res.edge_count {fmt.printf("edge from=%d to=%d\n", res.edge_from[i], res.edge_to[i])}
	if code != .None {return 1}
	return 0
}

main :: proc() {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	code := run(mem.tracking_allocator(&track))
	fmt.printf("memory leaks=%d bad_frees=%d\n", len(track.allocation_map), len(track.bad_free_array))
	mem.tracking_allocator_destroy(&track)
	os.exit(code)
}
