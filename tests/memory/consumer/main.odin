// External consumer of the public memory API. It imports only the exported
// names and runs against the private store directory named by argv[1].
package main

import memory "../../../odin/memory"
import store "../../../odin/memory/store"
import "core:fmt"
import "core:os"

fail :: proc(what: string) -> ! {
	fmt.eprintln("consumer failure:", what)
	os.exit(1)
}

main :: proc() {
	if len(os.args) != 2 {
		fail("usage: consumer STORE")
	}
	root := os.args[1]
	value := transmute([]u8)string("alpha")
	req := memory.Request{scope = "a", key = "k", delivery = "d1", verb = .Put, expected = 0}
	first, replayed, err := store.mutate(root, req, value)
	if err != .None || replayed || first.version != 1 || first.parent != 0 || first.state != .Live {
		fail("first put")
	}
	if first.digest != memory.digest_of(value) {
		fail("digest")
	}
	next := memory.Request{scope = "a", key = "k", delivery = "d2", verb = .Update, expected = 1}
	second, _, err2 := store.mutate(root, next, transmute([]u8)string("beta"))
	if err2 != .None || second.version != 2 {
		fail("update")
	}
	again, rep, err3 := store.mutate(root, req, value)
	if err3 != .None || !rep || again != first {
		fail("replay")
	}
	_, _, stale := store.mutate(root, memory.Request{scope = "a", key = "k", delivery = "d3", verb = .Update, expected = 1}, value)
	if stale != .Conflict {
		fail("stale")
	}
	got, gerr := store.get(root, "a", "k", 0)
	if gerr != .None || string(got) != "beta" {
		fail("get")
	}
	store.destroy_bytes(got)
	rows, herr := store.history(root, "a", "k", 0, 10)
	if herr != .None || len(rows) != 2 || rows[0].version != 2 || rows[1].version != 1 {
		fail("history")
	}
	store.destroy_rows(rows)
	a, b, same, derr := store.diff(root, "a", "k", 1, 2)
	if derr != .None || same || a.version != 1 || b.version != 2 {
		fail("diff")
	}
	_, _, derr2 := store.mutate(root, memory.Request{scope = "a", key = "k", delivery = "d4", verb = .Delete, expected = 2}, nil)
	if derr2 != .None {
		fail("delete")
	}
	_, gone := store.get(root, "a", "k", 0)
	if gone != .Not_Found {
		fail("deleted get")
	}
	fmt.println("memory consumer ok")
}
