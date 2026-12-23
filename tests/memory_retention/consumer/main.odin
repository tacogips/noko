// External consumer of the public memory retention API. It imports only the
// exported names, runs against the private store directory named by argv[1]
// and destroys every result it receives.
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
	one := transmute([]u8)string("one")
	_, _, perr := store.mutate(root, memory.Request{scope = "a", key = "k", delivery = "d1", verb = .Put, expected = 0}, one)
	if perr != .None {
		fail("put")
	}
	count, seal, replayed, serr := store.snapshot(root, "a", "s")
	if serr != .None || count != 1 || replayed {
		fail("snapshot")
	}
	frame := memory.seal_start("a", "s", 1)
	memory.seal_member(&frame, memory.Member{key = "k", version = 1, state = .Live, digest = memory.digest_of(one)})
	if memory.frame_final(&frame) != seal {
		fail("independent seal")
	}
	_, _, again, aerr := store.snapshot(root, "a", "s")
	if aerr != .None || !again {
		fail("snapshot replay")
	}
	_, _, _, cerr := store.snapshot(root, "b", "s")
	if cerr != .None {
		fail("empty scope snapshot")
	}
	_, _, uerr := store.mutate(root, memory.Request{scope = "a", key = "k", delivery = "d2", verb = .Update, expected = 1}, transmute([]u8)string("two"))
	if uerr != .None {
		fail("update")
	}
	_, _, _, changed := store.snapshot(root, "a", "s")
	if changed != .Conflict {
		fail("changed capture")
	}
	old, gerr := store.snapshot_get(root, "a", "s", "k")
	if gerr != .None || string(old) != "one" {
		fail("snapshot get")
	}
	store.destroy_bytes(old)
	if store.set_pin(root, "a", "s", true) != .None || store.set_pin(root, "a", "s", false) != .None || store.set_pin(root, "a", "s", false) != .None {
		fail("pin")
	}
	if store.set_pin(root, "a", "missing", true) != .Not_Found {
		fail("unknown pin")
	}
	_, qerr := store.query(root, "a", "", 10)
	if qerr != .Stale {
		fail("query before rebuild")
	}
	mark, rerr := store.rebuild(root)
	if rerr != .None || mark.count != 2 {
		fail("rebuild")
	}
	rows, kerr := store.query(root, "a", "", 10)
	if kerr != .None || len(rows) != 1 || store.key_of(&rows[0]) != "k" || rows[0].version != 2 {
		fail("query")
	}
	store.destroy_keys(rows)
	payload := transmute([]u8)string("staged payload")
	digest, terr := store.stage(root, "a", "o", payload)
	if terr != .None || digest != memory.digest_of(payload) {
		fail("stage")
	}
	plan, derr := store.gc_dry_run(root, {}, false, 10)
	if derr != .None || len(plan.candidates) != 0 || plan.scanned != 3 {
		fail("active output is protected")
	}
	store.destroy_plan(plan)
	if store.release(root, "a", "o") != .None || store.release(root, "a", "o") != .None {
		fail("release")
	}
	plan, derr = store.gc_dry_run(root, {}, false, 10)
	if derr != .None || len(plan.candidates) != 1 || plan.candidates[0] != digest {
		fail("released output is a candidate")
	}
	token := plan.token
	store.destroy_plan(plan)
	applied, xerr := store.gc_apply(root, token, {}, false, 10)
	if xerr != .None || applied.deleted != 1 {
		fail("apply")
	}
	store.destroy_plan(applied)
	_, again2 := store.gc_apply(root, token, {}, false, 10)
	if again2 != .Conflict {
		fail("a used token")
	}
	gone, oerr := store.get(root, "a", "k", 1)
	if oerr != .None || string(gone) != "one" {
		fail("history survives collection")
	}
	store.destroy_bytes(gone)
	fmt.println("memory retention consumer ok")
}
