// Public-API consumer of the R5 hierarchy and prerequisite contract in a
// separate package. It imports only the public workboard domain and its store.
// Every case uses real private directories under the scratch root given as the
// first argument. Synthetic identities only. Nothing here uses the network, a
// provider or user state. Allocation is tracked and failures are injected.
package main

import libc "core:c"
import "core:crypto/ed25519"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:sys/posix"
import wb "../../../odin/workboard"
import store "../../../odin/workboard/store"

root: string
cases: int
passes: int

check :: proc(ok: bool, name: string, loc := #caller_location) {
	passes += 1
	if !ok {
		fmt.eprintln("worktree consumer failed:", name, "line", loc.line)
		os.exit(1)
	}
}

expect :: proc(got, want: wb.Reason, name: string, loc := #caller_location) {
	passes += 1
	if got != want {
		fmt.eprintln("worktree consumer failed:", name, "got", got, "want", want, "line", loc.line)
		os.exit(1)
	}
}

topic_of :: proc(text: string) -> wb.Topic_ID {
	t, ok := wb.topic_make(text)
	check(ok, "topic")
	return t
}

fresh_dir :: proc(name: string) -> i32 {
	cases += 1
	path := fmt.ctprintf("%s/%s", root, name)
	check(posix.mkdir(path, transmute(posix.mode_t)u16(0o700)) == .OK, "mkdir")
	fd := i32(posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	check(fd >= 0, "open dir")
	return fd
}

read_image :: proc(dir: i32) -> []u8 {
	fd := i32(posix.openat(posix.FD(dir), "board.img", {.NOFOLLOW, .CLOEXEC}))
	check(fd >= 0, "read open")
	defer posix.close(posix.FD(fd))
	st: posix.stat_t
	check(posix.fstat(posix.FD(fd), &st) == .OK, "fstat")
	buf := make([]u8, int(st.st_size))
	n := posix.read(posix.FD(fd), raw_data(buf), libc.size_t(len(buf)))
	check(int(n) == len(buf), "read")
	return buf
}

magic_is :: proc(dir: i32, want: string) -> bool {
	img := read_image(dir)
	defer delete(img)
	return len(img) >= 8 && string(img[:8]) == want
}

Actor :: struct {
	priv: ed25519.Private_Key,
	key:  wb.Key,
}

actor_make :: proc(seed: u8) -> Actor {
	a: Actor
	raw: [32]u8
	for i in 0 ..< 32 {raw[i] = seed + u8(i)}
	check(ed25519.private_key_set_bytes(&a.priv, raw[:]), "private key")
	pub: ed25519.Public_Key
	ed25519.public_key_set_priv(&pub, &a.priv)
	ed25519.public_key_bytes(&pub, a.key[:])
	return a
}

NONCE :: [16]u8{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16}

sign_submit :: proc(h: ^store.Store, who: ^Actor, action: wb.Action, topic: wb.Topic_ID, task: wb.Task_ID, worker, reviewer: wb.Key) -> wb.Result {
	st, why := store.snapshot(h)
	check(why == .None, "snapshot")
	defer wb.state_release(&st)
	dev, ino := store.identity(h)
	ti := wb.find_task(&st, task)
	req := wb.Request {
		action   = action,
		topic    = topic,
		task     = task,
		actor    = who.key,
		nonce    = NONCE,
		device   = dev,
		inode    = ino,
		version  = st.version,
		revision = st.tasks[ti].revision,
		content  = wb.task_content(&st.tasks[ti]),
		worker   = worker,
		reviewer = reviewer,
	}
	if mi := wb.managed_index(&st.handover, task); mi >= 0 {
		m := st.handover.tasks[mi]
		req.generation, req.attempt, req.prev = m.generation, m.attempt, m.head
		if action == .Accept {req.ref = m.delivery}
	}
	if action == .Deliver {req.payload = []u8{1, 2, 3}}
	canon := wb.request_canonical(&req)
	defer delete(canon)
	sig: wb.Signature
	ed25519.sign(&who.priv, canon, sig[:])
	return store.handover_apply(h, st.version, req, sig)
}

// Create one Task and return its identifier.
add :: proc(h: ^store.Store, topic: wb.Topic_ID, title: string, parent: wb.Task_ID = 0) -> wb.Task_ID {
	st, why := store.snapshot(h)
	check(why == .None, "snapshot")
	v := st.version
	wb.state_release(&st)
	r := store.apply(h, v, wb.Create{topic, .Task, title, parent})
	expect(r.reason, .None, "create")
	return r.task
}

edit :: proc(h: ^store.Store, cmd: wb.Command) -> wb.Result {
	st, why := store.snapshot(h)
	check(why == .None, "snapshot")
	v := st.version
	wb.state_release(&st)
	return store.apply(h, v, cmd)
}

reopen :: proc(dir: i32, h: ^store.Store) -> ^store.Store {
	store.close(h)
	n, why := store.open(dir)
	check(why == .None, "reopen")
	return n
}

// ---- formats and persisted reopen ------------------------------------------

case_formats :: proc() {
	dir := fresh_dir("formats")
	defer posix.close(posix.FD(dir))
	h, why := store.open(dir)
	expect(why, .None, "open")
	tp := topic_of("topic:tree")
	a, b, c := add(h, tp, "a"), add(h, tp, "b"), add(h, tp, "c")
	check(magic_is(dir, "NKWB0001"),"old unmanaged format stays when no prerequisite exists")
	old_image := read_image(dir)
	defer delete(old_image)
	// A reader of the old format sees an empty prerequisite table.
	old_state, owhy := store.decode(old_image)
	expect(owhy, .None, "decode old")
	check(len(old_state.deps) == 0, "old image has no prerequisites")
	wb.state_release(&old_state)

	expect(edit(h, wb.Add_Dependency{tp, a, b}).reason, .None, "depend")
	expect(edit(h, wb.Add_Dependency{tp, a, c}).reason, .None, "depend two")
	expect(edit(h, wb.Add_Dependency{tp, b, c}).reason, .None, "depend three")
	check(magic_is(dir, "NKWB0008"),"prerequisites use the extended unmanaged format")
	h = reopen(dir, h)
	st, swhy := store.snapshot(h)
	expect(swhy, .None, "snapshot after reopen")
	check(len(st.deps) == 3 && st.deps[0] == wb.Dependency{a, b} && st.deps[2] == wb.Dependency{b, c}, "persisted prerequisites")
	d, dwhy := wb.dependencies(&st, a)
	expect(dwhy, .None, "dependencies")
	check(len(d.direct) == 2 && len(d.blockers) == 2 && !d.ready, "persisted readiness")
	wb.dependencies_release(&d)
	wb.state_release(&st)

	// Generic links and prerequisites persist independently.
	expect(edit(h, wb.Add_Link{tp, a, b}).reason, .None, "link")
	expect(edit(h, wb.Remove_Link{tp, a, b}).reason, .None, "unlink")
	h = reopen(dir, h)
	st, swhy = store.snapshot(h)
	expect(swhy, .None, "snapshot links")
	check(len(st.links) == 0 && len(st.deps) == 3 && st.next_link == 2, "unlink keeps prerequisites and the counter")
	wb.state_release(&st)

	for pair in ([][2]wb.Task_ID{{a, b}, {a, c}, {b, c}}) {
		expect(edit(h, wb.Remove_Dependency{tp, pair[0], pair[1]}).reason, .None, "undepend")
	}
	check(magic_is(dir, "NKWB0001"), "an empty table returns to the old format")
	store.close(h)
}

case_managed_formats :: proc() {
	dir := fresh_dir("managed")
	defer posix.close(posix.FD(dir))
	h, why := store.open(dir)
	expect(why, .None, "open")
	tp := topic_of("topic:tree")
	t, open_req, gate := add(h, tp, "task"), add(h, tp, "open"), add(h, tp, "gated")
	r := edit(h, wb.Set_Status{t, .Todo, 0})
	expect(r.reason, .None, "todo")
	r = edit(h, wb.Set_Status{gate, .Todo, 0})
	expect(r.reason, .None, "todo gated")
	owner, worker, reviewer := actor_make(10), actor_make(50), actor_make(90)
	// A prerequisite before assignment blocks the signed action with no effect.
	expect(edit(h, wb.Add_Dependency{tp, gate, open_req}).reason, .None, "gate dependency")
	before := read_image(dir)
	defer delete(before)
	expect(sign_submit(h, &owner, .Assign, tp, gate, worker.key, reviewer.key).reason, .Unsatisfied_Dependency, "assign gated")
	after := read_image(dir)
	defer delete(after)
	check(string(before) == string(after), "a refused signed action leaves the image")
	expect(sign_submit(h, &owner, .Assign, tp, t, worker.key, reviewer.key).reason, .None, "assign")
	check(magic_is(dir, "NKWB0010"),"managed board with prerequisites")
	// Managed endpoints take dependency edits as board metadata only.
	st, swhy := store.snapshot(h)
	expect(swhy, .None, "snapshot")
	rev := st.tasks[wb.find_task(&st, t)].revision
	wb.state_release(&st)
	expect(edit(h, wb.Add_Dependency{tp, t, open_req}).reason, .None, "managed depend")
	h = reopen(dir, h)
	st, swhy = store.snapshot(h)
	expect(swhy, .None, "snapshot managed")
	check(st.handover.bound && len(st.deps) == 2 && st.tasks[wb.find_task(&st, t)].revision == rev, "managed reopen keeps history and revision")
	wb.state_release(&st)
	expect(edit(h, wb.Unblock{t, rev}).reason, .Managed_Task, "unblock stays closed for managed tasks")
	expect(edit(h, wb.Remove_Dependency{tp, t, open_req}).reason, .None, "managed undepend")
	expect(edit(h, wb.Remove_Dependency{tp, gate, open_req}).reason, .None, "remove gate")
	check(magic_is(dir, "NKWB0002"),"managed board without prerequisites keeps the old managed format")
	store.close(h)
}

// ---- damaged images --------------------------------------------------------

put_u64 :: proc(out: ^[dynamic]u8, v: u64) {
	for i in 0 ..< 8 {append(out, u8(v >> (8 * u64(i))))}
}

put_u32 :: proc(out: ^[dynamic]u8, v: u32) {
	for i in 0 ..< 4 {append(out, u8(v >> (8 * u32(i))))}
}

// An old image with the extension appended to it.
extend :: proc(old: []u8, magic: string, count: u32, pairs: [][2]u64) -> []u8 {
	out := make([dynamic]u8)
	append(&out, magic)
	append(&out, ..old[8:])
	put_u32(&out, count)
	for p in pairs {
		put_u64(&out, p[0])
		put_u64(&out, p[1])
	}
	return out[:]
}

case_damaged :: proc() {
	tp := topic_of("topic:tree")
	s := wb.state_init()
	a := wb.apply(&s, 0, wb.Create{tp, .Task, "a", 0}).task
	b := wb.apply(&s, s.version, wb.Create{tp, .Task, "b", 0}).task
	c := wb.apply(&s, s.version, wb.Create{tp, .Task, "c", 0}).task
	check(wb.apply(&s, s.version, wb.Add_Dependency{tp, a, b}).reason == .None, "depend")
	check(wb.apply(&s, s.version, wb.Add_Dependency{tp, b, c}).reason == .None, "depend 2")
	good, ewhy := store.encode(&s)
	expect(ewhy, .None, "encode")
	defer delete(good)
	check(string(good[:8]) == "NKWB0008", "extended magic")
	back, dwhy := store.decode(good)
	expect(dwhy, .None, "decode")
	check(wb.state_digest(&back) == wb.state_digest(&s), "round trip")
	wb.state_release(&back)

	// Every proper prefix is corrupt.
	for n in 0 ..< len(good) {
		_, why := store.decode(good[:n])
		expect(why, .Corrupt, "truncation")
	}
	// Trailing bytes.
	longer := make([]u8, len(good) + 1)
	defer delete(longer)
	copy(longer, good)
	_, why := store.decode(longer)
	expect(why, .Corrupt, "trailing byte")

	plain := wb.state_init()
	defer wb.state_release(&plain)
	wb.apply(&plain, 0, wb.Create{tp, .Task, "a", 0})
	wb.apply(&plain, plain.version, wb.Create{tp, .Task, "b", 0})
	old, owhy := store.encode(&plain)
	expect(owhy, .None, "encode old")
	defer delete(old)
	check(string(old[:8]) == "NKWB0001", "old magic")
	x, y := u64(a), u64(b)
	bad_cases := [?]struct {
		name:  string,
		image: []u8,
	} {
		{"empty table under the extension", extend(old, "NKWB0008", 0, nil)},
		{"count above the bound", extend(old, "NKWB0008", 4097, nil)},
		{"count beyond the bytes", extend(old, "NKWB0008", 3, [][2]u64{{x, y}})},
		{"unsorted", extend(old, "NKWB0008", 2, [][2]u64{{y, x}, {x, y}})},
		{"duplicate", extend(old, "NKWB0008", 2, [][2]u64{{x, y}, {x, y}})},
		{"zero task", extend(old, "NKWB0008", 1, [][2]u64{{0, y}})},
		{"zero required", extend(old, "NKWB0008", 1, [][2]u64{{x, 0}})},
		{"unknown format", extend(old, "NKWB0009", 1, [][2]u64{{x, y}})},
		{"managed format through the public decoder", extend(old, "NKWB0010", 1, [][2]u64{{x, y}})},
		{"extension on the old magic", extend(old, "NKWB0001", 1, [][2]u64{{x, y}})},
	}
	for bc in bad_cases {
		_, w := store.decode(bc.image)
		expect(w, .Corrupt, bc.name)
		delete(bc.image)
	}
	// Structurally valid but malformed graphs open for diagnostics and fail strict reads.
	dangling := extend(old, "NKWB0008", 1, [][2]u64{{x, 99}})
	defer delete(dangling)
	ds, dw := store.decode(dangling)
	expect(dw, .None, "dangling decodes")
	_, sw := wb.dependencies(&ds, a)
	expect(sw, .Corrupt_Graph, "dangling strict read")
	expect(wb.apply(&ds, ds.version, wb.Retitle{a, "z"}).reason, .Corrupt_Graph, "dangling edit")
	rows, lw := wb.list(&ds, nil, nil)
	expect(lw, .None, "diagnostic list")
	wb.rows_release(&rows)
	wb.state_release(&ds)
	cycle := extend(old, "NKWB0008", 2, [][2]u64{{x, y}, {y, x}})
	defer delete(cycle)
	cs, cw := store.decode(cycle)
	expect(cw, .None, "cycle decodes")
	_, sw2 := wb.dependencies(&cs, a)
	expect(sw2, .Corrupt_Graph, "cycle strict read")
	wb.state_release(&cs)
	wb.state_release(&s)
}

// ---- full tables -----------------------------------------------------------

case_full_table :: proc() {
	tp := topic_of("topic:tree")
	s := wb.state_init()
	defer wb.state_release(&s)
	ids: [92]wb.Task_ID
	for i in 0 ..< len(ids) {ids[i] = wb.apply(&s, s.version, wb.Create{tp, .Task, "n", 0}).task}
	for i in 0 ..< len(ids) {
		for j in i + 1 ..< len(ids) {
			if len(s.deps) < wb.MAX_DEPS {append(&s.deps, wb.Dependency{ids[i], ids[j]})}
		}
	}
	check(len(s.deps) == wb.MAX_DEPS, "table filled")
	img, why := store.encode(&s)
	expect(why, .None, "encode full")
	defer delete(img)
	back, dwhy := store.decode(img)
	expect(dwhy, .None, "decode full")
	check(wb.state_digest(&back) == wb.state_digest(&s), "full table round trip")
	wb.state_release(&back)
	expect(wb.apply(&s, s.version, wb.Add_Dependency{tp, ids[90], ids[91]}).reason, .Table_Full, "full table refuses")
	append(&s.deps, wb.Dependency{ids[90], ids[91]})
	_, ow := store.encode(&s)
	expect(ow, .Overflow, "over the bound is not encoded")
	_ = pop(&s.deps)
}

// ---- allocation failures ---------------------------------------------------

Fail :: struct {
	backing: mem.Allocator,
	left:    int,
	failed:  bool,
}

fail_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := (^Fail)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if f.left <= 0 {
			f.failed = true
			return nil, .Out_Of_Memory
		}
		f.left -= 1
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

case_allocation_failures :: proc() {
	tp := topic_of("topic:tree")
	s := wb.state_init()
	defer wb.state_release(&s)
	p := wb.apply(&s, 0, wb.Create{tp, .Project, "root", 0}).task
	a := wb.apply(&s, s.version, wb.Create{tp, .Task, "a", p}).task
	b := wb.apply(&s, s.version, wb.Create{tp, .Task, "b", p}).task
	g := wb.apply(&s, s.version, wb.Create{tp, .Task, "g", p}).task
	wb.apply(&s, s.version, wb.Locate{b, a})
	wb.apply(&s, s.version, wb.Add_Dependency{tp, a, b})
	image, ewhy := store.encode(&s)
	expect(ewhy, .None, "encode")
	defer delete(image)

	for budget in 0 ..< 400 {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		f := Fail{mem.tracking_allocator(&track), budget, false}
		failing := mem.Allocator{fail_proc, &f}

		// decode
		d, dwhy := store.decode(image, failing)
		if f.failed {
			expect(dwhy, .Out_Of_Memory, "decode failure reason")
		} else {
			expect(dwhy, .None, "decode success")
			wb.state_release(&d)
		}
		// clone
		f.left, f.failed = budget, false
		c, cok := wb.state_clone(&s, failing)
		if f.failed {
			check(!cok, "clone failure")
		} else {
			check(cok && wb.state_digest(&c) == wb.state_digest(&s), "clone success")
			wb.state_release(&c)
		}
		// strict reads
		f.left, f.failed = budget, false
		tr, twhy := wb.tree(&s, p, 5, failing)
		if f.failed {
			expect(twhy, .Out_Of_Memory, "tree failure reason")
		} else {
			expect(twhy, .None, "tree success")
			wb.tree_release(&tr)
		}
		f.left, f.failed = budget, false
		dep, dpwhy := wb.dependencies(&s, a, failing)
		if f.failed {
			check(dpwhy == .Out_Of_Memory, "dependencies failure is never ready")
		} else {
			expect(dpwhy, .None, "dependencies success")
			wb.dependencies_release(&dep)
		}
		check(len(track.allocation_map) == 0 && len(track.bad_free_array) == 0, "no leak after an injected failure")
		mem.tracking_allocator_destroy(&track)
	}

	// Edits on a state whose allocator fails leave it unchanged.
	for budget in 0 ..< 40 {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		f := Fail{mem.tracking_allocator(&track), 1000, false}
		failing := mem.Allocator{fail_proc, &f}
		cl, ok := wb.state_clone(&s, failing)
		check(ok, "clone for edits")
		f.left, f.failed = budget, false
		before := wb.state_digest(&cl)
		r := wb.apply(&cl, cl.version, wb.Add_Dependency{tp, b, g})
		if r.reason != .None {
			check(wb.state_digest(&cl) == before, "refused edit leaves the state")
		}
		wb.state_release(&cl)
		check(len(track.allocation_map) == 0, "no leak after edits")
		mem.tracking_allocator_destroy(&track)
	}
}

// ---- rollback and uncertain publication ------------------------------------

case_publication :: proc() {
	dir := fresh_dir("publication")
	defer posix.close(posix.FD(dir))
	h, why := store.open(dir)
	expect(why, .None, "open")
	tp := topic_of("topic:tree")
	a, b := add(h, tp, "a"), add(h, tp, "b")
	st, _ := store.snapshot(h)
	v := st.version
	wb.state_release(&st)
	before := read_image(dir)
	defer delete(before)
	// A failure before the rename changes nothing on disk.
	h.cut = 3
	r := store.apply(h, v, wb.Add_Dependency{tp, a, b})
	h.cut = 0
	expect(r.reason, .IO, "pre-rename failure")
	now := read_image(dir)
	check(string(now) == string(before), "image intact after rollback")
	delete(now)
	// A failure after the rename is uncertain and must be inspected.
	h.cut = 6
	r = store.apply(h, v, wb.Add_Dependency{tp, a, b})
	h.cut = 0
	expect(r.reason, .Indeterminate, "post-rename failure")
	h = reopen(dir, h)
	st, _ = store.snapshot(h)
	check(len(st.deps) == 1 && st.version == v + 1, "the uncertain edit is durable")
	wb.state_release(&st)
	// A blind retry is refused, an informed one finds the edge present.
	expect(store.apply(h, v, wb.Add_Dependency{tp, a, b}).reason, .Stale_Version, "stale retry")
	expect(store.apply(h, v + 1, wb.Add_Dependency{tp, a, b}).reason, .Duplicate_Dependency, "duplicate after inspection")
	store.close(h)
}

main :: proc() {
	if len(os.args) < 2 {
		fmt.eprintln("usage: consumer <private scratch directory>")
		os.exit(2)
	}
	root = os.args[1]
	tracking: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracking, context.allocator)
	context.allocator = mem.tracking_allocator(&tracking)

	case_formats()
	case_managed_formats()
	case_damaged()
	case_full_table()
	case_allocation_failures()
	case_publication()

	for _, leak in tracking.allocation_map {
		fmt.eprintln("leak", leak.size, "bytes at", leak.location)
	}
	check(len(tracking.allocation_map) == 0 && len(tracking.bad_free_array) == 0, "leaks or bad frees")
	fmt.println("worktree consumer ok cases", cases, "checks", passes)
}
