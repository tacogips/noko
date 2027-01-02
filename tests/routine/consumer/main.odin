package main

// A public consumer of the routine API. It uses only exported names over one
// private directory that it creates and removes. Nothing is scheduled.

import "core:fmt"
import "core:os"
import "core:sys/posix"
import routine "../../../odin/routine"
import routinestore "../../../odin/routine/store"

expect :: proc(condition: bool, what: string) {
	if !condition {
		fmt.eprintfln("routine consumer: %s", what)
		os.exit(1)
	}
}

// Darwin confstr name of the canonical per-user temporary directory.
USER_TEMP_DIR :: 65537

// The store needs ancestors that are closed to other writers. The build root
// cannot promise that, so the store lives in its own per-user temporary
// directory. The argument names the run that owns this consumer.
private_root :: proc(out: []u8) -> string {
	base: [1024]u8
	length := posix.confstr(posix.CS(USER_TEMP_DIR), raw_data(base[:]), len(base))
	expect(length > 1 && length <= len(base), "no user temporary directory")
	resolved: [1024]u8
	real := posix.realpath(cstring(raw_data(base[:])), raw_data(resolved[:]))
	expect(real != nil, "unresolved user temporary directory")
	template := fmt.bprintf(out, "%s/routine-consumer.XXXXXXXX\x00", string(real))
	made := posix.mkdtemp(raw_data(transmute([]u8)template))
	expect(made != nil, "no private directory")
	return string(made)
}

// Removes only the two files the store may create and the directory itself.
remove_root :: proc(root: string) {
	buf: [1100]u8
	for leaf in ([]string{"/routines.db", "/routines.db-journal"}) {
		_ = posix.unlink(cstring(raw_data(fmt.bprintf(buf[:], "%s%s\x00", root, leaf))))
	}
	_ = posix.rmdir(cstring(raw_data(fmt.bprintf(buf[:], "%s\x00", root))))
}

main :: proc() {
	expect(len(os.args) == 2, "usage: consumer RUN")
	root_buf: [1100]u8
	root := private_root(root_buf[:])
	defer remove_root(root)
	command := routine.Command{action = .Create, name = "consumer", task = "synthetic task", workflow = "example", step_minutes = 30, sequence = 1}
	link := routine.Link{sequence = 1}
	request := "0000000000000000000000000000000a"

	made, err := routinestore.apply(root, "consumer", request, command, 1000, &link)
	expect(err == .None, "create")
	defer routinestore.destroy(&made)

	replayed, found, rerr := routinestore.replay(root, "consumer", request, command)
	expect(found && rerr == .None && replayed.record.id == made.record.id, "replay")
	defer routinestore.destroy(&replayed)

	got, gerr := routinestore.get(root, "consumer", made.record.id)
	expect(gerr == .None && got.record.revision == 1, "get")
	defer routinestore.destroy(&got)

	_, other_owner := routinestore.get(root, "other", made.record.id)
	expect(other_owner == .Missing, "foreign owner")

	page, lerr := routinestore.list(root, "consumer", {limit = 10})
	expect(lerr == .None && len(page.items) == 1, "list")
	routinestore.destroy_page(&page)

	verdict, _ := routine.project(made.record, 1800000, true, {})
	expect(verdict == .Start, "due")
	bound_consumer(root, made.record)
}
