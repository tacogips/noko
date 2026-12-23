// An external consumer of the public record version API on one private
// directory, with tracked result memory.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import mr "../../../odin/memoryrecords"
import store "../../../odin/memoryrecords/store"

check :: proc(ok: bool, what: string) {
	if !ok {
		fmt.eprintln("consumer failed:", what)
		os.exit(1)
	}
}

serve :: proc(cmd: mr.Command) -> (string, store.Error) {
	request := cmd
	out, err := store.execute(&request)
	if err != .None {
		check(out == nil, "a refusal returned bytes")
		return "", err
	}
	defer store.destroy_output(out)
	return strings.clone(string(out), context.temp_allocator), .None
}

starved :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	return nil, .Out_Of_Memory
}

main :: proc() {
	check(len(os.args) == 2, "expected one private directory")
	root := os.args[1]
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)

	save := mr.Command{verb = .Save, memory_id = "consumer", root = root, workflow = "w", node = "n", has_node = true, tags = {"a", "b"}, files_mode = .Replace, payload = "1"}
	_, err := serve(save)
	check(err == .None, "save")
	change := mr.Command{verb = .Update, memory_id = "consumer", root = root, workflow = "w", record_id = 1, tags = {"a", "b"}, payload = "2"}
	_, err = serve(change)
	check(err == .None, "update")

	undo := mr.Command{verb = .Undo, memory_id = "consumer", root = root, record_id = 1, expected_head = 2}
	foreign_undo := undo
	foreign_undo.workflow = "other"
	_, err = serve(foreign_undo)
	check(err == .Owner, "foreign workflow")
	foreign_undo.workflow, foreign_undo.node, foreign_undo.has_node = "w", "other", true
	_, err = serve(foreign_undo)
	check(err == .Owner, "foreign node")

	request := undo
	out, serr := store.execute(&request, mem.Allocator{starved, nil})
	check(serr == .Resource && out == nil, "starved undo")

	line: string
	line, err = serve(undo)
	check(err == .None && strings.has_prefix(line, `{"version":1,"revision":3,`), "undo after refusals")
	_, err = serve(undo)
	check(err == .Conflict, "stale undo")
	redo := undo
	redo.verb, redo.expected_head = .Redo, 1
	line, err = serve(redo)
	check(err == .None && strings.has_prefix(line, `{"version":2,"revision":4,`), "redo")

	retire := mr.Command{verb = .Retire_History, memory_id = "consumer", root = root, record_id = 1, workflow = "other", node = "n", has_node = true, tags = {"a"}, expected_head = 2, through_version = 2, dry_run = true}
	_, err = serve(retire)
	check(err == .Scope, "foreign retirement")
	retire.workflow = "w"
	line, err = serve(retire)
	check(err == .None && line == "{\"retired\":1}\n", "preview")
	history := mr.Command{verb = .History, memory_id = "consumer", root = root, record_id = 1, limit = 1000}
	line, err = serve(history)
	check(err == .None && strings.contains(line, `"version":1}`), "preview removed history")
	retire.dry_run = false
	line, err = serve(retire)
	check(err == .None && line == "{\"retired\":1}\n", "retire")
	show := mr.Command{verb = .Show_Version, memory_id = "consumer", root = root, record_id = 1, version = 1}
	_, err = serve(show)
	check(err == .Not_Found, "retired version")

	check(len(track.allocation_map) == 0, "leaked result memory")
	check(len(track.bad_free_array) == 0, "bad free")
	mem.tracking_allocator_destroy(&track)
	fmt.println("memory versions consumer ok")
}
