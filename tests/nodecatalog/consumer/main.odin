// Independent public consumer of the node catalog with allocation tracking.
// Usage: consumer list|search SCOPE CWD HOME [REGISTRY]
package main

import nc "../../../odin/nodecatalog"
import nl "../../../odin/nodecatalog/local"
import "core:fmt"
import "core:mem"
import "core:os"

run :: proc(args: []string) -> int {
	request := nc.Request{action = args[1] == "list" ? nc.Action.List : nc.Action.Search}
	switch args[2] {
	case "user":    request.scope = .User
	case "project": request.scope = .Project
	}
	if len(args) > 5 {
		request.registry, request.has_registry = args[5], true
	}
	c: nc.Collector
	defer nc.destroy(&c)
	if !nl.load(&c, request, {cwd = args[3], home = args[4]}) {
		fmt.printfln("error %v rows=%d", c.error, len(c.rows))
		return 1
	}
	for row in c.rows {
		fmt.printfln("%s\t%v\t%v\t%v\t%v\t%v\t%v", row.id, .Builtin in row.sources, .User_Workflow in row.sources,
			.Project_Workflow in row.sources, .Store in row.sources, .Registry in row.sources, nc.support(row.sources))
	}
	return 0
}

main :: proc() {
	if len(os.args) < 5 {
		os.exit(2)
	}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)
	code := run(os.args)
	if len(track.allocation_map) != 0 || len(track.bad_free_array) != 0 {
		code = 3
	}
	mem.tracking_allocator_destroy(&track)
	os.exit(code)
}
