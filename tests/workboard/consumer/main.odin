// Typed consumer of the public workboard API in a separate package. Every
// case works on real files in private directories under the scratch root
// given as the first argument. There are no storage mocks: faults come from
// the store's own publication cut points and from real unsafe files.
package main

import "base:runtime"
import libc "core:c"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:sys/posix"
import wb "../../../odin/workboard"
import store "../../../odin/workboard/store"

foreign import consumer_libc "system:c"

@(default_calling_convention = "c")
foreign consumer_libc {
	@(link_name = "flock")
	c_flock :: proc(fd: i32, op: i32) -> i32 ---
}

root: string
cases: int
passes: int

check :: proc(ok: bool, name: string, loc := #caller_location) {
	passes += 1
	if !ok {
		fmt.eprintln("workboard consumer failed:", name, "line", loc.line)
		os.exit(1)
	}
}

T :: proc(s: string) -> wb.Topic_ID {
	t, ok := wb.topic_make(s)
	check(ok, "topic")
	return t
}

// Directory descriptors this process holds. Every case must give back its own.
open_directories :: proc() -> (held: int) {
	for fd in 0 ..< 1024 {
		st: posix.stat_t
		if posix.fstat(posix.FD(fd), &st) == .OK && u32(transmute(posix._mode_t)st.st_mode) & 0o170000 == 0o040000 {
			held += 1
		}
	}
	return
}

drop_dir :: proc(dir: i32) {
	check(posix.close(posix.FD(dir)) == .OK, "close dir")
}

// A new private 0700 directory. The caller defers drop_dir before it opens a
// store on it, so the store closes first.
fresh_dir :: proc(name: string) -> i32 {
	cases += 1
	path := fmt.ctprintf("%s/%s", root, name)
	check(posix.mkdir(path, transmute(posix.mode_t)u16(0o700)) == .OK, "mkdir")
	fd := i32(posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	check(fd >= 0, "open dir")
	return fd
}

dir_path :: proc(name: string) -> string {
	return fmt.tprintf("%s/%s", root, name)
}

entries :: proc(dir: i32) -> int {
	fd := i32(posix.openat(posix.FD(dir), ".", {.DIRECTORY, .CLOEXEC}))
	check(fd >= 0, "reopen dir")
	d := posix.fdopendir(posix.FD(fd))
	check(d != nil, "fdopendir")
	n := 0
	for {
		e := posix.readdir(d)
		if e == nil {break}
		name := string(cstring(&e.d_name[0]))
		if name != "." && name != ".." {n += 1}
	}
	posix.closedir(d)
	return n
}

Ctx :: struct {
	h:   ^store.Store,
	ver: u64,
}

open_ctx :: proc(dir: i32) -> Ctx {
	h, why := store.open(dir)
	check(why == .None, "open")
	snap, sw := store.snapshot(h)
	check(sw == .None, "first snapshot")
	v := snap.version
	wb.state_release(&snap)
	return Ctx{h, v}
}

run :: proc(c: ^Ctx, cmd: wb.Command) -> wb.Result {
	r := store.apply(c.h, c.ver, cmd)
	if r.reason == .None {c.ver = r.version}
	return r
}

must :: proc(c: ^Ctx, cmd: wb.Command, name: string) -> wb.Result {
	r := run(c, cmd)
	check(r.reason == .None, name)
	return r
}

digest_of :: proc(dir: i32) -> u64 {
	h, why := store.open(dir)
	check(why == .None, "digest open")
	defer store.close(h)
	st, sw := store.snapshot(h)
	check(sw == .None, "digest snapshot")
	defer wb.state_release(&st)
	return wb.state_digest(&st)
}

version_of :: proc(dir: i32) -> u64 {
	h, _ := store.open(dir)
	defer store.close(h)
	st, sw := store.snapshot(h)
	check(sw == .None, "version snapshot")
	defer wb.state_release(&st)
	return st.version
}

write_file :: proc(dir: i32, name: cstring, data: []u8, mode: u16) {
	fd := i32(posix.openat(posix.FD(dir), name, {.CREAT, .TRUNC, .WRONLY, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600)))
	check(fd >= 0, "write open")
	if len(data) > 0 {
		n := posix.write(posix.FD(fd), raw_data(data), libc.size_t(len(data)))
		check(int(n) == len(data), "write")
	}
	check(posix.fchmod(posix.FD(fd), transmute(posix.mode_t)mode) == .OK, "chmod")
	posix.close(posix.FD(fd))
}

// ---------------------------------------------------------------------------

case_missing_read :: proc() {
	dir := fresh_dir("missing")
	defer drop_dir(dir)
	h, why := store.open(dir)
	check(why == .None, "open")
	defer store.close(h)
	r := store.read(h, store.Lookup_Query{T("topic:general")})
	check(r.reason == .None && r.lookup == .Missing_Topic && r.version == 0, "missing lookup")
	store.reply_release(&r)
	r = store.read(h, store.List_Query{T("topic:general"), nil})
	check(r.reason == .Missing_Topic, "missing list")
	store.reply_release(&r)
	r = store.read(h, store.Lanes_Query{T("topic:general")})
	check(r.reason == .Missing_Topic, "missing view")
	store.reply_release(&r)
	r = store.read(h, store.List_Query{nil, nil})
	check(r.reason == .None && len(r.rows.rows) == 0, "empty global list")
	store.reply_release(&r)
	check(entries(dir) == 0, "reads created files")
	c := Ctx{h, 0}
	must(&c, wb.Register_Topic{T("topic:general")}, "register")
	r = store.read(h, store.Lookup_Query{T("topic:general")})
	check(r.lookup == .No_Anchor, "registered without anchor")
	store.reply_release(&r)
	r = store.read(h, store.Lanes_Query{T("topic:general")})
	check(r.reason == .No_Anchor, "no anchor view")
	store.reply_release(&r)
}

case_roundtrip :: proc() {
	dir := fresh_dir("roundtrip")
	defer drop_dir(dir)
	c := open_ctx(dir)
	defer store.close(c.h)
	a := must(&c, wb.Create{T("topic:general"), .Task, "alpha", 0}, "create")
	check(a.task == 2 && a.revision == 0 && a.version == 1, "create ids")
	b := must(&c, wb.Create{T("topic:general"), .Task, "beta", 0}, "second create")
	check(b.task == 3, "anchor reused")
	r := store.read(c.h, store.List_Query{T("topic:general"), nil})
	check(len(r.rows.rows) == 3 && r.rows.rows[0].kind == .Topic && r.rows.rows[1].id == 2, "list order with anchor")
	store.reply_release(&r)
	r = store.read(c.h, store.Detail_Query{2})
	check(r.reason == .None && r.detail.row.status == .Backlog && r.detail.row.revision == 0, "detail")
	store.reply_release(&r)
	r = store.read(c.h, store.Board_Query{1})
	check(r.reason == .None && r.rows.lane_counts[wb.Status.Backlog] == 2 && len(wb.Status) == 11, "board lanes")
	store.reply_release(&r)
	r = store.read(c.h, store.Detail_Query{77})
	check(r.reason == .Missing_Task, "unknown item")
	store.reply_release(&r)
	// status roundtrip and stale revision
	must(&c, wb.Set_Status{2, .In_Progress, 0}, "in progress")
	check(run(&c, wb.Set_Status{2, .Done, 0}).reason == .Stale_Revision, "stale revision")
	s, ok := wb.status_parse(wb.status_names[wb.Status.In_Progress])
	check(ok && s == .In_Progress, "canonical spelling")
	must(&c, wb.Set_Status{2, s, 1}, "reassert")
	check(run(&c, wb.Set_Status{2, .Pending_Review, 2}).reason == .Illegal_Transition, "forged review")
	check(run(&c, wb.Set_Status{2, .Approved_For_Merge, 2}).reason == .Illegal_Transition, "forged approval")
	must(&c, wb.Set_Status{2, .Done, 2}, "done")
	check(run(&c, wb.Set_Status{2, .In_Progress, 3}).reason == .Illegal_Transition, "terminal escape")
	// reopen parity
	before := digest_of(dir)
	store.close(c.h)
	c = open_ctx(dir)
	check(digest_of(dir) == before, "reopen parity")
}

case_hierarchy :: proc() {
	dir := fresh_dir("hierarchy")
	defer drop_dir(dir)
	c := open_ctx(dir)
	defer store.close(c.h)
	top := T("topic:general")
	a := must(&c, wb.Create{top, .Folder, "a", 0}, "a").task
	b := must(&c, wb.Create{top, .Folder, "b", a}, "b").task
	check(run(&c, wb.Move{a, b}).reason == .Cycle, "cycle")
	check(run(&c, wb.Move{a, a}).reason == .Invalid_Parent, "self")
	check(run(&c, wb.Move{a, 999}).reason == .Invalid_Parent, "missing parent")
	other := must(&c, wb.Create{T("topic:other"), .Task, "x", 0}, "other").task
	check(run(&c, wb.Move{a, other}).reason == .Invalid_Parent, "foreign parent")
	check(run(&c, wb.Move{1, a}).reason == .Invalid_Kind, "topic as child")
	// Location cap: twenty distinct locations, the twenty-first is refused.
	item := must(&c, wb.Create{top, .Task, "item", 0}, "item").task
	for n in 1 ..< wb.MAX_LOCATIONS {
		p := must(&c, wb.Create{top, .Folder, "p", 0}, "parent").task
		check(run(&c, wb.Locate{item, p}).reason == .None, "locate within cap")
		_ = n
	}
	extra := must(&c, wb.Create{top, .Folder, "extra", 0}, "extra").task
	before := digest_of(dir)
	check(run(&c, wb.Locate{item, extra}).reason == .Location_Cap, "cap")
	check(digest_of(dir) == before, "cap preserved bytes")
	v := c.ver
	dup := run(&c, wb.Locate{item, 1})
	check(dup.reason == .None && !dup.changed && c.ver == v, "duplicate at capacity")
	// Secondary placement visible once; primary unlocate elects the least.
	check(run(&c, wb.Unlocate{item, 1}).reason == .None, "unlocate primary")
	r := store.read(c.h, store.Detail_Query{item})
	check(len(r.detail.placements) == wb.MAX_LOCATIONS - 1, "placements after unlocate")
	primaries := 0
	for l in r.detail.placements {if l.primary {primaries += 1}}
	check(primaries == 1, "one primary")
	store.reply_release(&r)
	// Indented grouped lanes: parent immediately before its child.
	r = store.read(c.h, store.Lanes_Query{top})
	check(r.reason == .None, "lanes")
	parent_at, child_at := -1, -1
	for row, i in r.rows.rows {
		if row.id == a {parent_at = i}
		if row.id == b {child_at = i}
	}
	check(parent_at >= 0 && child_at == parent_at + 1 && r.rows.rows[child_at].depth == 1 && wb.indent_width(r.rows.rows[child_at].depth) == 2, "indent")
	store.reply_release(&r)
}

case_stale_writers :: proc() {
	dir := fresh_dir("writers")
	defer drop_dir(dir)
	one := open_ctx(dir)
	two := open_ctx(dir)
	defer store.close(one.h)
	defer store.close(two.h)
	top := T("topic:general")
	must(&one, wb.Create{top, .Task, "first", 0}, "first")
	before := digest_of(dir)
	// The second writer still holds version zero.
	check(run(&two, wb.Create{top, .Task, "late", 0}).reason == .Stale_Version, "stale writer")
	check(digest_of(dir) == before, "stale preserved")
	two.ver = 1
	must(&two, wb.Create{top, .Task, "late", 0}, "current writer")
	check(version_of(dir) == 2, "serialized versions")
	// Writer lock contention is Busy and changes nothing.
	lock_fd := i32(posix.openat(posix.FD(dir), ".", {.DIRECTORY, .CLOEXEC}))
	check(lock_fd >= 0 && c_flock(lock_fd, 2 | 4) == 0, "hold lock")
	locked := digest_of(dir)
	check(run(&one, wb.Create{top, .Task, "blocked", 0}).reason == .Busy, "busy")
	check(digest_of(dir) == locked, "busy preserved")
	c_flock(lock_fd, 8)
	posix.close(posix.FD(lock_fd))
	one.ver = 2
	must(&one, wb.Create{top, .Task, "after", 0}, "after release")
}

case_promotion :: proc() {
	dir := fresh_dir("promotion")
	defer drop_dir(dir)
	c := open_ctx(dir)
	top := T("topic:general")
	item := must(&c, wb.Create{top, .Task, "item", 0}, "item").task
	cm := must(&c, wb.Add_Comment{item, "subtask", 0}, "comment").comment
	check(run(&c, wb.Promote{T("topic:other"), item, cm}).reason == .Scope_Mismatch, "wrong topic")
	check(run(&c, wb.Promote{top, item + 1, cm}).reason == .Missing_Task, "wrong task")
	before := digest_of(dir)
	p := must(&c, wb.Promote{top, item, cm}, "promote")
	check(p.task != 0 && p.task != item, "promoted task")
	after := digest_of(dir)
	check(before != after, "promotion changed state")
	store.close(c.h)
	// After reopen the marker is durable, including after the child reopens.
	c = open_ctx(dir)
	defer store.close(c.h)
	must(&c, wb.Set_Status{p.task, .Blocked, 0}, "block child")
	must(&c, wb.Set_Status{p.task, .Todo, 1}, "reopen child")
	kept := digest_of(dir)
	check(run(&c, wb.Promote{top, item, cm}).reason == .Already_Promoted, "second promotion")
	check(digest_of(dir) == kept, "promotion retry added nothing")
	stale := store.apply(c.h, c.ver - 1, wb.Promote{top, item, cm})
	check(stale.reason == .Stale_Version, "stale retry")
	check(digest_of(dir) == kept, "stale retry added nothing")
}

case_faults :: proc() {
	for cut in 1 ..= store.CUT_POINTS {
		name := fmt.tprintf("fault-%d", cut)
		held := open_directories()
		defer check(open_directories() == held, "fault case left a directory open")
		dir := fresh_dir(name)
		defer drop_dir(dir)
		c := open_ctx(dir)
		top := T("topic:general")
		must(&c, wb.Create{top, .Task, "first", 0}, "first")
		before := digest_of(dir)
		c.h.cut = cut
		r := run(&c, wb.Create{top, .Task, "second", 0})
		c.h.cut = 0
		if cut <= 4 {
			check(r.reason == .IO, "prepublish fault")
			check(digest_of(dir) == before && version_of(dir) == 1, "old image after prepublish cut")
			c.ver = 1
			must(&c, wb.Create{top, .Task, "second", 0}, "retry after prepublish")
		} else {
			check(r.reason == .Indeterminate, "postrename fault")
			check(version_of(dir) == 2, "new image after postrename cut")
			check(run(&c, wb.Create{top, .Task, "third", 0}).reason == .Indeterminate, "reload required")
			snap, why := store.snapshot(c.h)
			check(why == .None && snap.version == 2, "reload")
			wb.state_release(&snap)
			c.ver = 2
			must(&c, wb.Create{top, .Task, "third", 0}, "after reload")
		}
		// Abandoned stages never disturb readers.
		check(version_of(dir) >= 2, "fresh read")
		store.close(c.h)
	}
}

// Failed writes across many handles, beside stages that earlier processes left
// under the names a fresh handle once chose. One retry publishes one task and
// every foreign stage stays.
case_stale_stages :: proc() {
	dir := fresh_dir("stages")
	defer drop_dir(dir)
	top := T("topic:general")
	{
		c := open_ctx(dir)
		must(&c, wb.Create{top, .Task, "first", 0}, "first")
		store.close(c.h)
	}
	orphan := [?]u8{'o', 'r', 'p', 'h', 'a', 'n'}
	for n in 1 ..= 32 {
		write_file(dir, fmt.ctprintf("board.stage.2.%d", n), orphan[:], 0o600)
	}
	before := digest_of(dir)
	tasks_before := 0
	{
		c := open_ctx(dir)
		defer store.close(c.h)
		snap, why := store.snapshot(c.h)
		check(why == .None, "count")
		tasks_before = len(snap.tasks)
		wb.state_release(&snap)
	}
	held := open_directories()
	for attempt in 0 ..< 16 {
		defer check(open_directories() == held, "a failed writer left a directory open")
		c := open_ctx(dir)
		c.h.cut = 1 + attempt % 4
		check(run(&c, wb.Create{top, .Task, "second", 0}).reason == .IO, "prepublish fault beside orphans")
		store.close(c.h)
		check(digest_of(dir) == before && version_of(dir) == 1, "old image kept")
		check(entries(dir) == 33, "a failed writer removes its own stage only")
	}
	c := open_ctx(dir)
	defer store.close(c.h)
	must(&c, wb.Create{top, .Task, "second", 0}, "retry beside orphans")
	check(version_of(dir) == 2 && entries(dir) == 33, "one publication, orphans intact")
	snap, why := store.snapshot(c.h)
	check(why == .None && len(snap.tasks) == tasks_before + 1, "one new task")
	wb.state_release(&snap)
	for n in 1 ..= 32 {
		st: posix.stat_t
		check(posix.fstatat(posix.FD(dir), fmt.ctprintf("board.stage.2.%d", n), &st, {}) == .OK && st.st_size == len(orphan), "orphan intact")
	}
}

case_unsafe :: proc() {
	// Build a valid image to damage.
	st := wb.state_init()
	wb.apply(&st, 0, wb.Create{T("topic:general"), .Task, "alpha", 0})
	image, why := store.encode(&st)
	check(why == .None, "encode")
	defer delete(image)
	wb.state_release(&st)

	{
		dir := fresh_dir("unsafe-mode")
		defer drop_dir(dir)
		write_file(dir, "board.img", image, 0o644)
		h, _ := store.open(dir)
		defer store.close(h)
		r := store.read(h, store.List_Query{nil, nil})
		check(r.reason == .Unsafe_Path, "group readable file")
		store.reply_release(&r)
		c := Ctx{h, 0}
		check(run(&c, wb.Register_Topic{T("topic:x")}).reason == .Unsafe_Path, "write over unsafe file")
	}
	{
		dir := fresh_dir("unsafe-link")
		defer drop_dir(dir)
		write_file(dir, "target", image, 0o600)
		check(posix.symlink("target", fmt.ctprintf("%s/board.img", dir_path("unsafe-link"))) == .OK, "symlink")
		h, _ := store.open(dir)
		defer store.close(h)
		r := store.read(h, store.List_Query{nil, nil})
		check(r.reason == .Unsafe_Path, "symlink image")
		store.reply_release(&r)
	}
	{
		dir := fresh_dir("unsafe-hardlink")
		defer drop_dir(dir)
		write_file(dir, "board.img", image, 0o600)
		check(posix.link(fmt.ctprintf("%s/board.img", dir_path("unsafe-hardlink")), fmt.ctprintf("%s/other", dir_path("unsafe-hardlink"))) == .OK, "hardlink")
		h, _ := store.open(dir)
		defer store.close(h)
		r := store.read(h, store.List_Query{nil, nil})
		check(r.reason == .Unsafe_Path, "multi-link image")
		store.reply_release(&r)
	}

	// A group-readable directory is refused at open.
	loose := fresh_dir("unsafe-dir")
	defer drop_dir(loose)
	check(posix.fchmod(posix.FD(loose), transmute(posix.mode_t)u16(0o750)) == .OK, "chmod dir")
	_, why = store.open(loose)
	check(why == .Unsafe_Path, "loose directory")

	// Every truncation of a valid image is corrupt, never a crash or a success.
	dir := fresh_dir("truncated")
	defer drop_dir(dir)
	h, _ := store.open(dir)
	defer store.close(h)
	r: store.Reply
	for n in 0 ..< len(image) {
		write_file(dir, "board.img", image[:n], 0o600)
		r = store.read(h, store.List_Query{nil, nil})
		check(r.reason == .Corrupt, "truncated image")
		store.reply_release(&r)
	}
	write_file(dir, "board.img", image, 0o600)
	r = store.read(h, store.List_Query{nil, nil})
	check(r.reason == .None && len(r.rows.rows) == 2, "whole image")
	store.reply_release(&r)
	// Trailing bytes and unknown schema.
	extended := make([]u8, len(image) + 1)
	defer delete(extended)
	copy(extended, image)
	write_file(dir, "board.img", extended, 0o600)
	r = store.read(h, store.List_Query{nil, nil})
	check(r.reason == .Corrupt, "trailing bytes")
	store.reply_release(&r)
	schema := make([]u8, len(image))
	defer delete(schema)
	copy(schema, image)
	schema[7] = '9'
	write_file(dir, "board.img", schema, 0o600)
	r = store.read(h, store.List_Query{nil, nil})
	check(r.reason == .Corrupt, "unknown schema")
	store.reply_release(&r)
}

case_corrupt_graph :: proc() {
	st := wb.state_init()
	top := T("topic:general")
	wb.apply(&st, 0, wb.Create{top, .Folder, "a", 0}) // 2
	wb.apply(&st, 1, wb.Create{top, .Folder, "b", 2}) // 3 under 2
	wb.apply(&st, 2, wb.Create{top, .Task, "orphan", 0}) // 4
	// Corrupt history: a under b closes a cycle; the orphan names no parent.
	st.tasks[1].locations[0] = wb.Location{3, 0, true}
	st.tasks[1].count = 1
	st.tasks[3].locations[0].parent = 99
	image, why := store.encode(&st)
	check(why == .None, "encode corrupt")
	defer delete(image)
	wb.state_release(&st)

	dir := fresh_dir("corrupt-graph")
	defer drop_dir(dir)
	write_file(dir, "board.img", image, 0o600)
	h, _ := store.open(dir)
	defer store.close(h)
	before := digest_of(dir)
	r := store.read(h, store.Lanes_Query{top})
	check(r.reason == .None, "grouped read of corrupt graph")
	cyc, missing := 0, 0
	for row in r.rows.rows {
		if .Cycle in row.anomalies {cyc += 1}
		if .Missing_Parent in row.anomalies {missing += 1}
	}
	check(len(r.rows.rows) == 3 && cyc == 2 && missing == 1, "anomalies flagged once each")
	store.reply_release(&r)
	r = store.read(h, store.Detail_Query{2})
	check(r.reason == .None && .Cycle in r.detail.row.anomalies && len(r.detail.ancestors) <= 4, "detail bounded")
	store.reply_release(&r)
	c := Ctx{h, 1 + 1 + 1}
	check(run(&c, wb.Create{top, .Task, "more", 0}).reason == .Corrupt_Graph, "edit on corrupt graph")
	check(digest_of(dir) == before, "corrupt bytes unchanged")
}

case_limits :: proc() {
	dir := fresh_dir("limits")
	defer drop_dir(dir)
	c := open_ctx(dir)
	top := T("topic:general")
	long := make([]u8, wb.MAX_TEXT + 1)
	defer delete(long)
	for i in 0 ..< len(long) {long[i] = 'x'}
	check(run(&c, wb.Create{top, .Task, string(long[:wb.MAX_TEXT]), 0}).reason == .None, "text at limit")
	check(run(&c, wb.Create{top, .Task, string(long), 0}).reason == .Invalid_Text, "text over limit")
	check(run(&c, wb.Create{top, .Task, "   ", 0}).reason == .Invalid_Text, "blank text")
	check(run(&c, wb.Create{top, .Task, "a\x00b", 0}).reason == .Invalid_Text, "NUL text")
	store.close(c.h)
	_, ok := wb.topic_make("topic:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
	check(!ok, "slug over limit")

	// A full table is refused on disk and leaves it unchanged.
	st := wb.state_init()
	for i in 0 ..< wb.MAX_ROWS - 1 {
		r := wb.apply(&st, st.version, wb.Create{top, .Task, "row", 0})
		check(r.reason == .None, "fill table")
		_ = i
	}
	check(len(st.tasks) == wb.MAX_ROWS, "full table")
	image, why := store.encode(&st)
	check(why == .None, "encode full table")
	defer delete(image)
	wb.state_release(&st)
	full := fresh_dir("limits-full")
	defer drop_dir(full)
	write_file(full, "board.img", image, 0o600)
	f := open_ctx(full)
	defer store.close(f.h)
	before := digest_of(full)
	check(run(&f, wb.Create{top, .Task, "one more", 0}).reason == .Table_Full, "table full")
	check(digest_of(full) == before, "table full preserved")
}

Fail_State :: struct {
	backing: mem.Allocator,
	limit:   int,
	count:   int,
}

fail_alloc :: proc(allocator_data: rawptr, mode: mem.Allocator_Mode, old_size: int, alignment: int, old_memory: rawptr, new_size: int, location: runtime.Source_Code_Location) -> ([]byte, mem.Allocator_Error) {
	st := cast(^Fail_State)allocator_data
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		st.count += 1
		if st.count > st.limit {return nil, .Out_Of_Memory}
	}
	return st.backing.procedure(st.backing.data, mode, old_size, alignment, old_memory, new_size, location)
}

case_allocation_failure :: proc() {
	dir := fresh_dir("allocfail")
	defer drop_dir(dir)
	c := open_ctx(dir)
	defer store.close(c.h)
	top := T("topic:general")
	item := must(&c, wb.Create{top, .Task, "item", 0}, "item").task
	// Same-lane hierarchy with more children than the initial kids capacity,
	// so grouped reads allocate and grow per-parent child lists.
	folder := must(&c, wb.Create{top, .Folder, "folder", 0}, "folder").task
	for name in ([?]string{"k1", "k2", "k3", "k4", "k5", "k6"}) {
		must(&c, wb.Create{top, .Task, name, folder}, "child")
	}
	commands := [?]wb.Command{
		wb.Create{top, .Task, "grow", 0},
		wb.Add_Comment{item, "note", 0},
		wb.Retitle{item, "renamed"},
	}
	for cmd in commands {
		before := digest_of(dir)
		state := Fail_State{backing = context.allocator}
		failing := mem.Allocator{data = &state, procedure = fail_alloc}
		first_ok := -1
		for limit in 0 ..< 256 {
			state.limit, state.count = limit, 0
			r := store.apply(c.h, c.ver, cmd, failing)
			if r.reason == .None {
				first_ok = limit
				c.ver = r.version
				break
			}
			check(r.reason == .Out_Of_Memory, "allocation failure reason")
			check(digest_of(dir) == before, "allocation failure preserved image")
		}
		check(first_ok > 0, "allocation failure then success")
		// Reads too.
		for limit in 0 ..< 256 {
			state.limit, state.count = limit, 0
			r := store.read(c.h, store.Lanes_Query{top}, failing)
			if r.reason == .None {
				// A successful grouped read must be fully nested: no child may
				// have been flattened to depth 0 by a swallowed failure.
				nested := 0
				for row in r.rows.rows {
					is_child := len(row.title) == 2 && row.title[0] == 'k'
					check(is_child == (row.depth == 1), "only folder children are nested")
					if is_child {nested += 1}
				}
				check(nested == 6, "all children nested under folder")
				store.reply_release(&r)
				break
			}
			check(r.reason == .Out_Of_Memory, "read allocation failure")
			store.reply_release(&r)
		}
	}
}

case_ordering :: proc() {
	dir := fresh_dir("ordering")
	defer drop_dir(dir)
	c := open_ctx(dir)
	defer store.close(c.h)
	top := T("topic:general")
	first := must(&c, wb.Create{top, .Task, "one", 0}, "one").task
	second := must(&c, wb.Create{top, .Task, "two", 0}, "two").task
	third := must(&c, wb.Create{top, .Task, "three", 0}, "three").task
	r := store.read(c.h, store.Children_Query{1})
	check(len(r.rows.rows) == 3 && r.rows.rows[0].id == first && r.rows.rows[1].id == second && r.rows.rows[2].id == third, "append order")
	store.reply_release(&r)
	folder := must(&c, wb.Create{top, .Folder, "folder", 0}, "folder").task
	must(&c, wb.Locate{first, folder}, "secondary")
	r = store.read(c.h, store.Children_Query{folder})
	check(len(r.rows.rows) == 1 && r.rows.rows[0].id == first, "secondary child once")
	store.reply_release(&r)
	must(&c, wb.Set_Status{second, .Todo, 0}, "todo")
	r = store.read(c.h, store.Board_Query{1})
	statuses := make([dynamic]wb.Status, context.temp_allocator)
	for row in r.rows.rows {append(&statuses, row.status)}
	sorted := true
	for i in 1 ..< len(statuses) {
		if statuses[i] < statuses[i - 1] {sorted = false}
	}
	check(sorted && r.rows.lane_counts[wb.Status.Todo] == 1, "lane partition")
	store.reply_release(&r)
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

	for scenario in ([?]proc(){
		case_missing_read, case_roundtrip, case_hierarchy, case_stale_writers, case_promotion, case_faults,
		case_stale_stages, case_unsafe, case_corrupt_graph, case_limits, case_allocation_failure, case_ordering,
	}) {
		held := open_directories()
		scenario()
		check(open_directories() == held, "a case left a directory open")
	}

	leaks, bad := len(tracking.allocation_map), len(tracking.bad_free_array)
	for _, leak in tracking.allocation_map {
		fmt.eprintln("leak", leak.size, "bytes at", leak.location)
	}
	check(leaks == 0 && bad == 0, "leaks or bad frees")
	fmt.println("workboard consumer ok cases", cases, "checks", passes)
}
