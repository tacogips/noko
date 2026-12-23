// An external consumer of the public record API on one private directory.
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
		return "", err
	}
	defer store.destroy_output(out)
	line := strings.clone(string(out), context.temp_allocator)
	return line, .None
}

// Refuses every request, so the caller-owned result cannot be allocated.
starved :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	return nil, .Out_Of_Memory
}

refused_output :: proc(cmd: mr.Command) -> bool {
	request := cmd
	out, err := store.execute(&request, mem.Allocator{starved, nil})
	return err == .Resource && out == nil
}

main :: proc() {
	check(len(os.args) == 2, "expected one private directory")
	root := os.args[1]
	save := mr.Command{verb = .Save, memory_id = "consumer", root = root, workflow = "w", files_mode = .Replace, payload = `{"n":1}`}
	line, err := serve(save)
	check(err == .None && strings.has_prefix(line, `{"recordId":1,"memoryId":"consumer"`), "save")

	bad := save
	bad.payload = `{ "n":1}`
	_, refused := serve(bad)
	check(refused == .Invalid, "noncanonical direct payload")

	foreign_update := mr.Command{verb = .Update, memory_id = "consumer", root = root, workflow = "other", record_id = 1, payload = "2"}
	_, owner := serve(foreign_update)
	check(owner == .Owner, "foreign workflow")

	node_update := foreign_update
	node_update.workflow, node_update.node, node_update.has_node = "w", "n", true
	_, node := serve(node_update)
	check(node == .Owner, "node constraint")

	// The result is allocated before commit, so its failure changes nothing.
	absent := save
	absent.memory_id = "starved"
	check(refused_output(absent), "starved creation")
	path := strings.concatenate({root, "/starved.sqlite"}, context.temp_allocator)
	check(!os.exists(path), "starved creation published a database")
	check(refused_output(save), "starved save")
	starved_update := foreign_update
	starved_update.workflow = "w"
	check(refused_output(starved_update), "starved update")

	load := mr.Command{verb = .Load, memory_id = "consumer", root = root, workflow = "w", limit = 30, max_payload = mr.MAX_PAYLOAD_BYTES}
	check(refused_output(load), "starved load")
	page, lerr := serve(load)
	check(lerr == .None && strings.contains(page, `"payload":{"n":1}`), "load")
	check(!strings.contains(page, `"recordId":2`), "a starved write was committed")
	fmt.println("memory records consumer ok")
}
