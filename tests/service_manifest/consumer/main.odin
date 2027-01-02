package main

// External consumer of odin/servicemanifest. It uses only the public surface:
// compile, discover, select, recheck and close. It exits 0 on success and prints the
// reason to stderr and exits 1 on any failure. Memory is tracked and a leak fails.

import sm "../../../odin/servicemanifest"
import "core:fmt"
import "core:mem"
import "core:os"

fail :: proc(msg: string) -> ! {
	fmt.eprintln("service consumer:", msg)
	os.exit(1)
}

CHILD := [1]string{"shared"}
OPS := [1]sm.External_Op{{kind = .Action, name = "fetch", input = "in", output = "out", scopes = {.Read}}}

run :: proc() {
	sources := [3]sm.Source {
		{key = "p", kind = .Package, id = "acme", version = "1.0.0", content = transmute([]byte)string("p"), children = CHILD[:]},
		{key = "l", kind = .Local, id = "local", version = "1.0.0", content = transmute([]byte)string("l"), children = CHILD[:]},
		{key = "shared", kind = .Package, id = "shared", version = "2.0.0", content = transmute([]byte)string("s"), ops = OPS[:]},
	}
	pins: [2]sm.Pin
	pins[0] = {key = "p", kind = .Package, id = "acme", version = "1.0.0"}
	pins[1] = {key = "shared", kind = .Package, id = "shared", version = "2.0.0"}
	ok: bool
	if pins[0].digest, ok = sm.source_digest_of(sources[:], "p"); !ok {fail("digest p")}
	if pins[1].digest, ok = sm.source_digest_of(sources[:], "shared"); !ok {fail("digest shared")}

	input := sm.Input{platform = .Darwin, package_root = "p", local_root = "l", sources = sources[:], pins = pins[:]}
	cat, err := sm.compile(input)
	if err != .None {fail("compile")}
	defer sm.close(&cat)
	ceiling, _ := sm.profile_ceiling("reader")

	rows, derr := sm.discover(&cat, ceiling, {})
	if derr != .None || len(rows) != 3 {fail("discover count")}
	want := [3]string{"noko.document.convert", "noko.document.detect", "shared/action/fetch"}
	for ri, i in rows {
		if cat.rows[ri].id != want[i] {fail("row order")}
	}
	delete(rows)

	sel, serr := sm.select(&cat, "noko.document.detect", ceiling)
	if serr != .None {fail("select")}
	defer sm.release(&sel)
	if sm.recheck(sel, &cat, ceiling) != .Eligible {fail("recheck eligible")}

	ext, eerr := sm.select(&cat, "shared/action/fetch", ceiling)
	if eerr != .None {fail("select external")}
	defer sm.release(&ext)
	if sm.recheck(ext, &cat, ceiling) != .External {fail("external must stay declared")}

	// Same size, different shared bytes. A stale pin is refused before anything else.
	sources[2].content = transmute([]byte)string("t")
	if _, e := sm.compile(input); e != .Pin_Mismatch {fail("stale pin accepted")}
	pins[1].digest, _ = sm.source_digest_of(sources[:], "shared")
	pins[0].digest, _ = sm.source_digest_of(sources[:], "p")
	fresh, ferr := sm.compile(input)
	if ferr != .None {fail("recompile")}
	defer sm.close(&fresh)
	if sm.recheck(sel, &fresh, ceiling) != .Stale {fail("changed child must be stale")}
}

main :: proc() {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)
	run()
	if len(track.allocation_map) != 0 || len(track.bad_free_array) != 0 {fail("leak or bad free")}
	fmt.println("service consumer ok")
}
