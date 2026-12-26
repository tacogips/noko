// Exercise the typed host entry before a store or definition can be opened.
#+build darwin
package main

import fr "../../../odin/flowrun"
import host "../../../odin/runhost"
import store "../../../odin/runstore"
import "core:fmt"
import "core:mem"
import "core:os"

snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot {
	count := (^int)(ctx)
	count^ += 1
	data, err := os.read_entire_file(path, a)
	if err != nil {return {status = .Io}}
	return {status = .Ok, bytes = data, backing = data}
}

run :: proc(which: string, tail: []string) -> int {
	count := 0
	out, err := new(host.Report)
	if err != nil || out == nil {return 3}
	defer free(out)
	store.probe_begin()
	defer store.probe_end()
	req, kind := host.parse("run", tail)
	if which == "grammar" {
		if kind == .Ok {return 4}
		fmt.println("snapshots 0 grammar")
		return 0
	}
	if kind != .Ok {return 4}
	switch which {
	case "valid":
	case "grant": req.has_grant = false
	case "window": req.durable_window = true
	case "profile": req.profile_mode = true
	case "progress": req.progress = {}
	case "operation": req.op = .Status
	case "limit": req.prompt.limit = 0
	case: return 4
	}
	platform := host.Platform{ctx = &count, snapshot = snapshot}
	status := host.execute_with_turns(req, platform, nil, {}, nil, context.allocator, out)
	fmt.printf("snapshots %d kind %v\n", count, out.kind)
	if which == "valid" {return 0 if out.kind == .View_Report else 5}
	return 0 if status == 2 && host.report_code(out) == "usage" else 6
}

main :: proc() {
	if len(os.args) < 3 {os.exit(2)}
	os.exit(run(os.args[1], os.args[2:]))
}
