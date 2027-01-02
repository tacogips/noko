#+build darwin
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "approval"
import "custody"
import "handoff"
import "install"
import "overlap"
import "owner"

Check :: #type proc(path: string, allocator: mem.Allocator) -> bool

main :: proc() {
	os.exit(run(os.args[1:]))
}

run :: proc(args: []string) -> int {
	if len(args) < 2 {
		fmt.eprintln("usage: deskproof MODEL TRACE.itf.json ...")
		return 2
	}
	check: Check
	switch args[0] {
	case "approval": check = approval.check_trace
	case "custody":  check = custody.check_trace
	case "handoff":  check = handoff.check_trace
	case "install":  check = install.check_trace
	case "overlap":  check = overlap.check_trace
	case "owner":    check = owner.check_trace
	case:
		fmt.eprintln("unknown deskproof model", args[0])
		return 2
	}
	seen, err := make(map[string]bool, len(args)-1)
	if err != nil do return 2
	defer delete(seen)
	for path in args[1:] {
		if path in seen || !strings.has_suffix(path, ".itf.json") {
			fmt.eprintln("duplicate or invalid deskproof trace", path)
			return 2
		}
		if _, fault := map_insert(&seen, path, true); fault != nil do return 2
	}
	for path, i in args[1:] {
		if !check(path, context.allocator) {
			fmt.eprintfln("deskproof %s: failed trace %d at %s", args[0], i, path)
			return 1
		}
	}
	fmt.printfln("deskproof %s: %d traces passed", args[0], len(args)-1)
	return 0
}
