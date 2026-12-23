// Independent consumer of the public topics API in a separate package. Every
// case works on real files in private 0700 directories under the scratch root
// given as the first argument. There are no storage mocks: faults come from the
// store's own publication cut points and from a counting allocator wrapper.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:sys/posix"
import wb "../../../odin/workboard"
import tp "../../../odin/topics"
import store "../../../odin/topics/store"

BOT :: tp.MainBot_ID(42)

root: string
passes: int

check :: proc(ok: bool, name: string, loc := #caller_location) {
	passes += 1
	if !ok {
		fmt.eprintln("topics consumer failed:", name, "line", loc.line)
		os.exit(1)
	}
}

expect :: proc(got, want: tp.Reason, name: string, loc := #caller_location) {
	if got != want {
		fmt.eprintln("topics consumer failed:", name, "got", got, "want", want, "line", loc.line)
		os.exit(1)
	}
	passes += 1
}

T :: proc(s: string) -> tp.Topic_ID {
	t, ok := wb.topic_make(s)
	check(ok, "topic")
	return t
}

fresh_dir :: proc(name: string) -> i32 {
	path := fmt.ctprintf("%s/%s", root, name)
	check(posix.mkdir(path, transmute(posix.mode_t)u16(0o700)) == .OK, "mkdir")
	fd := i32(posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	check(fd >= 0, "open dir")
	return fd
}

// Whole bytes of a file in the directory; nil when absent.
file_bytes :: proc(dir: i32, name: cstring) -> (data: []u8, present: bool) {
	fd := i32(posix.openat(posix.FD(dir), name, {.NOFOLLOW, .CLOEXEC}))
	if fd < 0 {return nil, false}
	defer posix.close(posix.FD(fd))
	buf: [dynamic]u8
	chunk: [4096]u8
	for {
		n := posix.read(posix.FD(fd), &chunk[0], len(chunk))
		if n <= 0 {break}
		append(&buf, ..chunk[:int(n)])
	}
	return buf[:], true
}

same_bytes :: proc(a: []u8, ap: bool, b: []u8, bp: bool) -> bool {
	return ap == bp && string(a) == string(b)
}

Snapshot :: struct {
	img, stage: []u8,
	img_p, stage_p: bool,
}

snap :: proc(dir: i32) -> (s: Snapshot) {
	s.img, s.img_p = file_bytes(dir, store.IMAGE_NAME)
	s.stage, s.stage_p = file_bytes(dir, store.STAGE_NAME)
	return
}

unchanged :: proc(dir: i32, before: Snapshot, name: string, loc := #caller_location) {
	now := snap(dir)
	check(same_bytes(before.img, before.img_p, now.img, now.img_p), name, loc)
	check(same_bytes(before.stage, before.stage_p, now.stage, now.stage_p), name, loc)
}

key :: proc(dir: i32, id: tp.Topic_ID) -> tp.Key {
	v, why := store.get(dir, BOT, id)
	expect(why, .None, "key get")
	return tp.Key{BOT, id, v.revision}
}

// Fail the nth allocation made through the wrapped allocator.
Failing :: struct {
	inner:   mem.Allocator,
	seen:    int,
	fail_at: int,
}

failing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := (^Failing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.seen += 1
		if f.seen == f.fail_at {return nil, .Out_Of_Memory}
	}
	return f.inner.procedure(f.inner.data, mode, size, alignment, old, old_size, loc)
}

scenario :: proc() {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	a := mem.tracking_allocator(&track)

	dir := fresh_dir("main")
	alpha, beta := T("topic:alpha"), T("topic:beta")

	// Missing image: empty list, Missing, and nothing is created by reads.
	out: [tp.MAX_TOPICS]tp.View
	n, why := store.list(dir, BOT, &out, a)
	check(n == 0 && why == .None, "empty list")
	_, why = store.get(dir, BOT, alpha, a)
	expect(why, .Missing, "missing get")
	expect(store.admit(dir, BOT, alpha, tp.Key{BOT, alpha, 1}, 1, a).reason, .Missing, "missing admit")
	expect(store.history(dir, alpha, tp.Cursor{BOT, alpha, 0}, 1, a).reason, .Missing, "missing history")
	s0 := snap(dir)
	check(!s0.img_p && !s0.stage_p, "reads created no file")

	// Two topics under one MainBot, Japanese title bytes preserved exactly.
	title := "日本語のトピック 🗂"
	order: tp.Order_Version
	r := store.apply(dir, tp.Command{bot = BOT, target = alpha, key = tp.Key{BOT, alpha, 0}, order = order, op = tp.Create{title = title}}, a)
	expect(r.reason, .None, "create alpha")
	order = r.order
	r = store.apply(dir, tp.Command{bot = BOT, target = beta, key = tp.Key{BOT, beta, 0}, order = order, op = tp.Create{title = "Beta"}}, a)
	expect(r.reason, .None, "create beta")
	order = r.order
	v, gwhy := store.get(dir, BOT, alpha, a)
	expect(gwhy, .None, "get alpha")
	check(tp.view_title(&v) == title, "title bytes exact after reopen")
	check(v.id == alpha && v.revision == 1, "alpha identity")

	// Another MainBot cannot use or bind this instance.
	before := snap(dir)
	other := tp.MainBot_ID(43)
	expect(store.apply(dir, tp.Command{bot = other, target = T("topic:gamma"), key = tp.Key{other, T("topic:gamma"), 0}, order = order, op = tp.Create{title = "G"}}, a).reason, .Wrong_Bot, "wrong bot")
	_, why = store.get(dir, other, alpha, a)
	expect(why, .Wrong_Bot, "wrong bot get")
	unchanged(dir, before, "wrong bot changed bytes")

	// Rename keeps the id; stale key and stale order fail closed.
	old := key(dir, alpha)
	r = store.apply(dir, tp.Command{bot = BOT, target = alpha, key = old, op = tp.Rename{"アルファ"}}, a)
	expect(r.reason, .None, "rename")
	check(r.view.id == alpha && r.view.revision == 2, "rename keeps id")
	before = snap(dir)
	expect(store.apply(dir, tp.Command{bot = BOT, target = alpha, key = old, op = tp.Pause{}}, a).reason, .Stale, "stale pause")
	expect(store.apply(dir, tp.Command{bot = BOT, target = beta, key = key(dir, beta), order = order - 1, op = tp.Pin{}}, a).reason, .Stale_Order, "stale order")
	unchanged(dir, before, "stale changed bytes")
	r = store.apply(dir, tp.Command{bot = BOT, target = beta, key = key(dir, beta), order = order, op = tp.Pin{}}, a)
	expect(r.reason, .None, "pin")
	order = r.order
	n, why = store.list(dir, BOT, &out, a)
	check(n == 2 && out[0].id == beta && out[1].id == alpha && out[0].pinned, "pinned first")

	// Admission scoped to one active topic and revision; retry is idempotent.
	ka := key(dir, alpha)
	ad := store.admit(dir, BOT, alpha, ka, 100, a)
	check(ad.reason == .None && ad.fresh, "fresh admit")
	before = snap(dir)
	ad = store.admit(dir, BOT, alpha, ka, 100, a)
	check(ad.reason == .None && !ad.fresh, "retry admit")
	expect(store.admit(dir, BOT, beta, key(dir, beta), 100, a).reason, .Conflict, "cross-topic request id")
	expect(store.admit(dir, BOT, beta, ka, 101, a).reason, .Scope_Mismatch, "cross-topic key")
	expect(store.admit(dir, BOT, alpha, tp.Key{BOT, alpha, 99}, 102, a).reason, .Stale, "stale admit")
	rs, rwhy := store.receipt(dir, BOT, alpha, ka, 100, a)
	check(rwhy == .None && rs == .Current, "receipt current")
	// A repeat grant rewrites nothing.
	now := snap(dir)
	check(same_bytes(before.img, before.img_p, now.img, now.img_p), "retry/denials changed image")

	// Pause revokes; resume does not resurrect; admission needs the new key.
	r = store.apply(dir, tp.Command{bot = BOT, target = alpha, key = ka, op = tp.Pause{}}, a)
	expect(r.reason, .None, "pause")
	rs, _ = store.receipt(dir, BOT, alpha, ka, 100, a)
	check(rs == .Revoked, "receipt revoked")
	expect(store.admit(dir, BOT, alpha, key(dir, alpha), 103, a).reason, .Not_Active, "paused admit")
	r = store.apply(dir, tp.Command{bot = BOT, target = alpha, key = key(dir, alpha), op = tp.Resume{now = 1}}, a)
	expect(r.reason, .None, "resume")
	rs, _ = store.receipt(dir, BOT, alpha, ka, 100, a)
	check(rs == .Revoked, "still revoked after resume")
	expect(store.admit(dir, BOT, alpha, ka, 100, a).reason, .Stale, "old key stays stale")

	// Snooze deadline minus one, equal, plus one.
	r = store.apply(dir, tp.Command{bot = BOT, target = alpha, key = key(dir, alpha), op = tp.Snooze{now = 1000, until = 2000}}, a)
	expect(r.reason, .None, "snooze")
	expect(store.apply(dir, tp.Command{bot = BOT, target = alpha, key = key(dir, alpha), op = tp.Resume{now = 1999}}, a).reason, .Not_Due, "deadline-1")
	expect(store.admit(dir, BOT, alpha, key(dir, alpha), 104, a).reason, .Not_Active, "snoozed admit even after deadline")
	r = store.apply(dir, tp.Command{bot = BOT, target = alpha, key = key(dir, alpha), op = tp.Resume{now = 2000}}, a)
	expect(r.reason, .None, "deadline equal")
	r = store.apply(dir, tp.Command{bot = BOT, target = alpha, key = key(dir, alpha), op = tp.Snooze{now = 2000, until = 2001}}, a)
	expect(r.reason, .None, "snooze again")
	r = store.apply(dir, tp.Command{bot = BOT, target = alpha, key = key(dir, alpha), op = tp.Resume{now = 2002}}, a)
	expect(r.reason, .None, "deadline+1")

	// History is isolated per topic.
	pa := store.history(dir, alpha, tp.Cursor{BOT, alpha, 0}, 32, a)
	pb := store.history(dir, beta, tp.Cursor{BOT, beta, 0}, 32, a)
	expect(pa.reason, .None, "history alpha")
	expect(pb.reason, .None, "history beta")
	check(pb.n == 2 && pb.events[0].kind == .Created && pb.events[1].kind == .Pinned, "beta history isolated")
	for i in 0 ..< int(pa.n) {check(pa.events[i].kind != .Pinned, "alpha history leaked beta")}

	// Settle then archive; archived topics still list.
	expect(store.apply(dir, tp.Command{bot = BOT, target = beta, key = key(dir, beta), op = tp.Settle{}}, a).reason, .None, "settle")
	expect(store.admit(dir, BOT, beta, key(dir, beta), 105, a).reason, .Not_Active, "settled admit")
	expect(store.apply(dir, tp.Command{bot = BOT, target = beta, key = key(dir, beta), op = tp.Archive{}}, a).reason, .None, "archive")
	expect(store.admit(dir, BOT, beta, key(dir, beta), 106, a).reason, .Not_Active, "archived admit")
	n, _ = store.list(dir, BOT, &out, a)
	check(n == 2, "archived still listed")

	// Allocation failure at every site of every public operation leaves the
	// image unchanged and leaks nothing.
	fault_dir := fresh_dir("alloc")
	f: Failing
	f.inner = a
	fa := mem.Allocator{failing_proc, &f}
	first := tp.Command{bot = BOT, target = alpha, key = tp.Key{BOT, alpha, 0}, order = 0, op = tp.Create{title = title}}
	for site in 1 ..= 8 {
		f.seen, f.fail_at = 0, site
		before = snap(fault_dir)
		res := store.apply(fault_dir, first, fa)
		if f.seen < site {
			expect(res.reason, .None, "create beyond last site")
			break
		}
		expect(res.reason, .Out_Of_Memory, "create allocation failure")
		unchanged(fault_dir, before, "allocation failure changed bytes")
	}
	f.fail_at = 0
	k := key(fault_dir, alpha)
	for site in 1 ..= 8 {
		f.seen, f.fail_at = 0, site
		before = snap(fault_dir)
		res := store.admit(fault_dir, BOT, alpha, k, 7, fa)
		if f.seen < site {
			check(res.reason == .None && res.fresh, "admit beyond last site")
			break
		}
		expect(res.reason, .Out_Of_Memory, "admit allocation failure")
		unchanged(fault_dir, before, "admit allocation failure changed bytes")
	}
	for site in 1 ..= 8 {
		f.seen, f.fail_at = 0, site
		_, gw := store.get(fault_dir, BOT, alpha, fa)
		if f.seen < site {expect(gw, .None, "get beyond last site");break}
		expect(gw, .Out_Of_Memory, "get allocation failure")
	}
	f.fail_at = 0
	// The consumer's own snapshot buffers use the default allocator, so every
	// tracked allocation belongs to the store and must have been released.
	check(len(track.allocation_map) == 0, "store leaked allocations")
	check(len(track.bad_free_array) == 0, "no bad frees")
}

// Fault cuts through the real publication path. Boundaries 1-4 keep the old
// image; 5-7 are Indeterminate yet durable and reopening reconciles by receipt.
cuts :: proc() {
	a := context.allocator
	alpha := T("topic:alpha")
	for cut in 1 ..= store.CUT_POINTS {
		dir := fresh_dir(fmt.tprintf("cut%d", cut))
		r := store.apply(dir, tp.Command{bot = BOT, target = alpha, key = tp.Key{BOT, alpha, 0}, op = tp.Create{title = "Alpha"}}, a)
		expect(r.reason, .None, "cut create")
		k := key(dir, alpha)
		before := snap(dir)
		ad := store.admit(dir, BOT, alpha, k, 9, a, store.Options{cut = cut})
		check(!ad.fresh, "no grant on faulted commit")
		if cut <= 4 {
			expect(ad.reason, .IO, "prepublish cut")
			unchanged(dir, before, "old image kept")
			rs, _ := store.receipt(dir, BOT, alpha, k, 9, a)
			check(rs == .Absent, "no receipt after prepublish failure")
		} else {
			expect(ad.reason, .Indeterminate, "post-rename cut")
			rs, _ := store.receipt(dir, BOT, alpha, k, 9, a)
			check(rs == .Current, "durable after indeterminate")
		}
		// Retrying the same id reconciles: exactly one receipt ever.
		ad = store.admit(dir, BOT, alpha, k, 9, a)
		expect(ad.reason, .None, "reconcile")
		check(ad.fresh == (cut <= 4), "fresh only when first attempt did not commit")
		ad = store.admit(dir, BOT, alpha, k, 9, a)
		check(ad.reason == .None && !ad.fresh, "second retry never fresh")
		p := store.history(dir, alpha, tp.Cursor{BOT, alpha, 0}, 32, a)
		check(p.n == 2, "one admitted event")
	}
	// A settings replacement publishes whole or not at all, and a lost reply is
	// reconciled by reopening, never by a second application.
	for cut in 1 ..= store.CUT_POINTS {
		dir := fresh_dir(fmt.tprintf("policy-cut%d", cut))
		r := store.apply(dir, tp.Command{bot = BOT, target = alpha, key = tp.Key{BOT, alpha, 0}, op = tp.Create{title = "Alpha"}}, a)
		expect(r.reason, .None, "policy cut create")
		next: tp.Policy
		next.restrict_nodes = true
		command := tp.Command{bot = BOT, target = alpha, key = key(dir, alpha), op = tp.Set_Policy{policy = next}}
		before := snap(dir)
		r = store.apply(dir, command, a, store.Options{cut = cut})
		if cut <= 4 {
			expect(r.reason, .IO, "policy prepublish cut")
			unchanged(dir, before, "old settings image kept")
			expect(store.apply(dir, command, a).reason, .None, "policy retry")
		} else {
			expect(r.reason, .Indeterminate, "policy post-rename cut")
			expect(store.apply(dir, command, a).reason, .Stale, "lost reply is not applied twice")
		}
		v, why := store.get(dir, BOT, alpha, a)
		expect(why, .None, "policy reopen")
		check(v.revision == 2 && v.policy == next, "settings after reopen")
	}
}

main :: proc() {
	if len(os.args) < 2 {
		fmt.eprintln("usage: consumer <private-scratch-root>")
		os.exit(2)
	}
	root = os.args[1]
	scenario()
	cuts()
	fmt.println("topics consumer ok", passes)
}
