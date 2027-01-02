// Separate consumer of the public board API on real private directories under
// the scratch root given as the first argument. Faults come from the store's
// publication cut points and its confirming read. Nothing is mocked.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:sys/posix"
import wb "../../../odin/workboard"
import store "../../../odin/workboard/store"
import wv "../../../odin/workview"

root: string

check :: proc(ok: bool, name: string, loc := #caller_location) {
	if !ok {
		fmt.eprintln("board link consumer failed:", name, "line", loc.line)
		os.exit(1)
	}
}

T :: proc(s: string) -> wb.Topic_ID {
	t, ok := wb.topic_make(s)
	check(ok, "topic")
	return t
}

// A new private 0700 directory.
fresh_dir :: proc(name: string) -> i32 {
	path := fmt.ctprintf("%s/%s", root, name)
	check(posix.mkdir(path, transmute(posix.mode_t)u16(0o700)) == .OK, "mkdir")
	fd := i32(posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	check(fd >= 0, "open dir")
	return fd
}

open_store :: proc(dir: i32) -> ^store.Store {
	h, why := store.open(dir)
	check(why == .None, "open")
	return h
}

snapshot :: proc(dir: i32) -> wb.State {
	h := open_store(dir)
	defer store.close(h)
	st, why := store.snapshot(h)
	check(why == .None, "snapshot")
	return st
}

Image :: struct {
	inode: u64,
	magic: [8]u8,
	size:  i64,
}

image_of :: proc(dir: i32) -> (out: Image) {
	fd := i32(posix.openat(posix.FD(dir), "board.img", {.NOFOLLOW, .CLOEXEC}))
	check(fd >= 0, "image open")
	defer posix.close(posix.FD(fd))
	st: posix.stat_t
	check(posix.fstat(posix.FD(fd), &st) == .OK, "image stat")
	out.inode, out.size = u64(st.st_ino), i64(st.st_size)
	check(posix.read(posix.FD(fd), raw_data(out.magic[:]), 8) == 8, "image magic")
	return
}

// One topic with one item and a committed internal edge, schema one.
seed :: proc(dir: i32) -> (task: wb.Task_ID, version: u64) {
	h := open_store(dir)
	defer store.close(h)
	a := store.apply(h, 0, wb.Create{T("topic:a"), .Task, "first", 0})
	check(a.reason == .None, "create")
	b := store.apply(h, a.version, wb.Create{T("topic:a"), .Task, "second", 0})
	check(b.reason == .None, "create second")
	e := store.apply(h, b.version, wb.Add_Link{T("topic:a"), a.task, b.task})
	check(e.reason == .None, "edge")
	return a.task, e.version
}

reference :: proc(task: wb.Task_ID, target: string, kind := wb.Target_Kind.Drone) -> wb.Command {
	return wb.Add_External{T("topic:a"), task, kind, target}
}

case_upgrade_and_reopen :: proc() {
	dir := fresh_dir("upgrade")
	task, version := seed(dir)
	legacy := image_of(dir)
	check(string(legacy.magic[:]) == "NKWB0001", "legacy schema")
	h := open_store(dir)
	r := store.apply(h, version, reference(task, "target"))
	check(r.reason == .None && r.changed && r.version == version + 1, "first reference")
	store.close(h)
	wrapped := image_of(dir)
	check(string(wrapped.magic[:]) == "NKWB0004", "wrapped schema")

	h = open_store(dir)
	again := store.apply(h, r.version, reference(task, "target"))
	check(again.reason == .None && !again.changed && again.version == r.version, "duplicate after reopen")
	check(image_of(dir) == wrapped, "duplicate rewrote the image")
	missing := store.apply(h, r.version, reference(999, "target"))
	check(missing.reason == .Missing_Task && !missing.changed, "missing item")
	stale := store.apply(h, version, reference(task, "target"))
	check(stale.reason == .Stale_Version, "stale duplicate")
	check(image_of(dir) == wrapped, "refusal rewrote the image")
	later := store.apply(h, r.version, wb.Add_Comment{task, "after", 0})
	check(later.reason == .None && later.changed, "later ordinary write")
	store.close(h)

	st := snapshot(dir)
	defer wb.state_release(&st)
	refs := wb.externals_of(&st, task)
	check(len(refs) == 1 && refs[0].target == "target" && refs[0].kind == .Drone, "reference kept")
	check(len(st.links) == 1 && len(st.comments) == 1 && st.version == later.version, "old data kept")
	view := wv.project(&st, wv.Query{kind = .List, topic = T("topic:a"), children = true})
	defer wv.view_release(&view)
	check(view.status == .Ok && len(view.rows) == 2 && len(wv.row_externals(&view, 0)) == 1, "projection")
	check(len(wv.row_externals(&view, 1)) == 0, "other row has no reference")
	posix.close(posix.FD(dir))
}

// Cuts one to four keep the old image. Cuts five to seven are indeterminate
// and the whole new image is committed.
case_cuts :: proc() {
	for cut in 1 ..= store.CUT_POINTS {
		dir := fresh_dir(fmt.tprintf("cut-%d", cut))
		task, version := seed(dir)
		h := open_store(dir)
		h.cut = cut
		r := store.apply(h, version, reference(task, "target"))
		before_rename := cut <= 4
		check(r.reason == (before_rename ? wb.Reason.IO : wb.Reason.Indeterminate), "cut reason")
		check(r.changed == !before_rename, "cut claim")
		if !before_rename {
			check(store.apply(h, version + 1, reference(task, "more")).reason == .Indeterminate, "reload required")
		}
		store.close(h)
		st := snapshot(dir)
		check(st.version == (before_rename ? version : version + 1), "cut version")
		check(len(wb.externals_of(&st, task)) == (before_rename ? 0 : 1), "partial reference")
		wb.state_release(&st)
		// A clean retry from a fresh read converges without a second entry.
		h = open_store(dir)
		retry := store.apply(h, before_rename ? version : version + 1, reference(task, "target"))
		check(retry.reason == .None && retry.changed == before_rename, "retry")
		store.close(h)
		posix.close(posix.FD(dir))
	}
}

case_readback :: proc() {
	dir := fresh_dir("readback")
	task, version := seed(dir)
	h := open_store(dir)
	h.readback_fault = true
	r := store.apply(h, version, reference(task, "target"))
	check(r.reason == .Indeterminate && r.changed, "readback failure is indeterminate")
	check(store.apply(h, version + 1, reference(task, "x")).reason == .Indeterminate, "reload required")
	h.readback_fault = false
	st, why := store.snapshot(h)
	check(why == .None && st.version == version + 1 && len(wb.externals_of(&st, task)) == 1, "committed image")
	wb.state_release(&st)
	ok := store.apply(h, version + 1, reference(task, "x", .Note))
	check(ok.reason == .None && ok.changed, "confirmed after reload")
	store.close(h)
	posix.close(posix.FD(dir))
}

// Two handles read one version. Exactly one edit lands.
case_writers :: proc() {
	dir := fresh_dir("writers")
	task, version := seed(dir)
	first, second := open_store(dir), open_store(dir)
	a := store.apply(first, version, reference(task, "from-first"))
	b := store.apply(second, version, reference(task, "from-second"))
	check(a.reason == .None && a.changed && b.reason == .Stale_Version && !b.changed, "one writer wins")
	store.close(first)
	store.close(second)
	st := snapshot(dir)
	defer wb.state_release(&st)
	refs := wb.externals_of(&st, task)
	check(len(refs) == 1 && refs[0].target == "from-first", "winner only")
	posix.close(posix.FD(dir))
}

main :: proc() {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)
	check(len(os.args) == 2, "usage")
	root = os.args[1]
	case_upgrade_and_reopen()
	case_cuts()
	case_readback()
	case_writers()
	free_all(context.temp_allocator)
	check(len(track.allocation_map) == 0, "leak")
	check(len(track.bad_free_array) == 0, "bad free")
	mem.tracking_allocator_destroy(&track)
	fmt.println("board link consumer ok")
}
