// Typed consumer of the public knowledge API in a separate package. Every case
// works on real files in private directories under the scratch root given as
// the first argument. There are no storage mocks: faults come from the store's
// own publication cut points and from real unsafe files. Reader and writer
// roles use independent handles, as separate processes would.
package main

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import kn "../../../odin/knowledge"
import store "../../../odin/knowledge/store"

root: string
cases: int
passes: int
open_dirs: int // directories given out by fresh_dir and not yet closed

check :: proc(ok: bool, name: string, loc := #caller_location) {
	passes += 1
	if !ok {
		fmt.eprintln("knowledge consumer failed:", name, "line", loc.line)
		os.exit(1)
	}
}

SCOPES := [2]kn.Scope{{library = "lib", notebook = "book"}, {library = "lib", notebook = "book", topic = "東京"}}

// Full user authority over both scopes plus the store-wide feed.
user :: proc() -> kn.Grant {
	return kn.Grant {
		actor = .User,
		ops = {.List, .Read, .Read_Content, .Create, .Edit, .Delete, .Attach, .Link},
		scopes = SCOPES[:],
		indexing = true,
	}
}

// The caller owns the descriptor and gives it back with close_dir.
fresh_dir :: proc(name: string) -> i32 {
	cases += 1
	path := fmt.ctprintf("%s/%s", root, name)
	check(posix.mkdir(path, transmute(posix.mode_t)u16(0o700)) == .OK, "mkdir")
	fd := i32(posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	check(fd >= 0, "open dir")
	open_dirs += 1
	return fd
}

close_dir :: proc(dir: i32) {
	check(posix.close(posix.FD(dir)) == .OK, "close dir")
	open_dirs -= 1
}

open_store :: proc(dir: i32) -> ^store.Store {
	h, why := store.open(dir)
	check(why == .None, "open store")
	return h
}

Listing_Fault :: enum u8 {
	None,
	Late_Error, // the listing fails after its last entry
}

// Count the entries of the directory fd, which this call takes over. ok is true
// only for a listing read to a clean end and closed; the count means nothing
// without it.
list_entries :: proc(fd: i32, fault: Listing_Fault) -> (count: int, ok: bool) {
	d := posix.fdopendir(posix.FD(fd))
	if d == nil {
		posix.close(posix.FD(fd))
		return 0, false
	}
	for {
		posix.errno(.NONE)
		e := posix.readdir(d)
		if e == nil {break}
		name := string(cstring(&e.d_name[0]))
		if name != "." && name != ".." {count += 1}
	}
	if fault == .Late_Error {posix.errno(.EIO)}
	clean := posix.errno() == .NONE
	closed := posix.closedir(d) == .OK
	return count, clean && closed
}

entries :: proc(dir: i32) -> (count: int, ok: bool) {
	fd := i32(posix.openat(posix.FD(dir), ".", {.DIRECTORY, .CLOEXEC}))
	if fd < 0 {return 0, false}
	return list_entries(fd, .None)
}

// Physical objects under objects/. A missing directory, and only that, is zero.
object_count :: proc(dir: i32, fault := Listing_Fault.None) -> (count: int, ok: bool) {
	od := i32(posix.openat(posix.FD(dir), "objects", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if od < 0 {return 0, posix.errno() == .ENOENT}
	return list_entries(od, fault)
}

expect_entries :: proc(dir: i32, want: int, name: string, loc := #caller_location) {
	count, ok := entries(dir)
	check(ok && count == want, name, loc)
}

expect_objects :: proc(dir: i32, want: int, name: string, loc := #caller_location) {
	count, ok := object_count(dir)
	check(ok && count == want, name, loc)
}

object_name :: proc(digest: kn.Content_ID) -> cstring {
	hex := kn.content_hex(digest)
	return fmt.ctprintf("%s", string(hex[:]))
}

slurp :: proc(dir: i32, name: cstring) -> []u8 {
	fd := i32(posix.openat(posix.FD(dir), name, {.NOFOLLOW, .CLOEXEC}))
	check(fd >= 0, "slurp open")
	defer posix.close(posix.FD(fd))
	st: posix.stat_t
	check(posix.fstat(posix.FD(fd), &st) == .OK, "slurp stat")
	buf := make([]u8, int(st.st_size))
	got := 0
	for got < len(buf) {
		remaining: int = len(buf)
		remaining -= got
		n := posix.read(posix.FD(fd), raw_data(buf[got:]), c.size_t(remaining))
		check(n > 0, "slurp read")
		got += int(n)
	}
	return buf
}

// Replace bytes in place without changing the file's identity.
poke :: proc(dir: i32, name: cstring, offset: int, data: []u8) {
	fd := i32(posix.openat(posix.FD(dir), name, {.RDWR, .NOFOLLOW, .CLOEXEC}))
	check(fd >= 0, "poke open")
	defer posix.close(posix.FD(fd))
	check(int(posix.pwrite(posix.FD(fd), raw_data(data), uint(len(data)), posix.off_t(offset))) == len(data), "poke write")
}

resize_file :: proc(dir: i32, name: cstring, size: int) {
	fd := i32(posix.openat(posix.FD(dir), name, {.RDWR, .NOFOLLOW, .CLOEXEC}))
	check(fd >= 0, "resize open")
	defer posix.close(posix.FD(fd))
	check(posix.ftruncate(posix.FD(fd), posix.off_t(size)) == .OK, "resize")
}

chmod_file :: proc(dir: i32, name: cstring, mode: u16) {
	fd := i32(posix.openat(posix.FD(dir), name, {.NOFOLLOW, .CLOEXEC}))
	check(fd >= 0, "chmod open")
	defer posix.close(posix.FD(fd))
	check(posix.fchmod(posix.FD(fd), transmute(posix.mode_t)mode) == .OK, "chmod")
}

IMAGE :: cstring("knowledge.img")

image_id :: proc(dir: i32) -> kn.Content_ID {
	data := slurp(dir, IMAGE)
	defer delete(data)
	return kn.content_id_of(data)
}

W :: struct {
	h:   ^store.Store,
	ver: u64,
}

version_of :: proc(h: ^store.Store) -> u64 {
	st, why := store.snapshot(h)
	check(why == .None, "snapshot")
	defer kn.state_release(&st)
	return st.version
}

open_w :: proc(dir: i32) -> W {
	h, why := store.open(dir)
	check(why == .None, "open")
	return W{h, version_of(h)}
}

run :: proc(w: ^W, cmd: kn.Command) -> kn.Result {
	r := store.apply(w.h, w.ver, user(), cmd)
	if r.reason == .None && r.changed {w.ver = r.version}
	return r
}

must :: proc(w: ^W, cmd: kn.Command, name: string) -> kn.Result {
	r := run(w, cmd)
	check(r.reason == .None, name)
	return r
}

make_note :: proc(w: ^W, id: kn.Note_ID, md: string, topic: Maybe(string) = nil) -> kn.Result {
	return must(w, kn.Create{id = id, library = "lib", notebook = "book", topic = topic, category = .Knowledge, markdown = md}, "create")
}

attach :: proc(w: ^W, id: kn.Note_ID, rev: u64, data: []u8) -> kn.Result {
	r := store.attach(w.h, w.ver, user(), id, rev, "application/octet-stream", data)
	if r.reason == .None && r.changed {w.ver = r.version}
	return r
}

title_of :: proc(h: ^store.Store, id: kn.Note_ID) -> (title: string, rev: u64, why: kn.Reason) {
	d, w := store.detail(h, user(), id)
	if w != .None {return "", 0, w}
	defer kn.summary_release(&d, context.allocator)
	t := fmt.aprintf("%s", d.title)
	return t, d.revision, .None
}

// ---- Cases -----------------------------------------------------------------

// The listing helpers that judge the other cases report what they could not see.
case_observations :: proc() {
	dir := fresh_dir("observations")
	defer close_dir(dir)
	expect_objects(dir, 0, "genuine absence")
	check(posix.mkdirat(posix.FD(dir), "objects", transmute(posix.mode_t)u16(0o700)) == .OK, "objects dir")
	expect_objects(dir, 0, "a clean empty directory")
	one := posix.openat(posix.FD(dir), "objects/one", {.CREAT, .EXCL, .WRONLY, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
	check(one >= 0 && posix.close(one) == .OK, "plant one")
	expect_objects(dir, 1, "one object")
	late, late_ok := object_count(dir, .Late_Error)
	check(late == 1 && !late_ok, "an error after the expected entries is not an observation")

	// A file where the directory belongs fails the open with another error.
	bad := fresh_dir("observations-file")
	defer close_dir(bad)
	file := posix.openat(posix.FD(bad), "objects", {.CREAT, .EXCL, .WRONLY, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
	check(file >= 0 && posix.close(file) == .OK, "plant a file")
	_, counted := object_count(bad)
	check(!counted, "a failed open counted zero objects")
	_, listed := entries(-1)
	check(!listed, "a failed open listed a directory")
}

// Writes that fail before the rename leave no stage, however often one version
// is tried from a fresh handle. Stages that others left are never touched.
case_image_stages :: proc() {
	dir := fresh_dir("stages")
	defer close_dir(dir)
	w := open_w(dir)
	make_note(&w, 1, "# before")
	store.close(w.h)
	before := image_id(dir)
	edit := kn.Edit{id = 1, expected_revision = 1, markdown = "# after"}
	for i in 0 ..< 16 {
		h := open_w(dir)
		h.h.cut = 1 + i % 4
		r := store.apply(h.h, h.ver, user(), edit)
		h.h.cut = 0
		store.close(h.h)
		check(r == kn.Result{reason = .IO}, "cut before the rename")
		expect_entries(dir, 1, "the failed stage is gone")
		check(image_id(dir) == before, "the old image stays")
	}
	w = open_w(dir)
	must(&w, edit, "the next edit of the same version")
	store.close(w.h)

	// The sixteen names that a handle counting from one would take for version 2.
	old := fresh_dir("stages-old")
	defer close_dir(old)
	w = open_w(old)
	make_note(&w, 1, "# before")
	store.close(w.h)
	for n in 1 ..= 16 {
		fd := posix.openat(posix.FD(old), fmt.ctprintf("knowledge.stage.2.%d", n), {.CREAT, .EXCL, .WRONLY, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
		check(fd >= 0, "plant a stage")
		text := "old"
		check(posix.write(fd, raw_data(text), uint(len(text))) == len(text) && posix.close(fd) == .OK, "write a stage")
	}
	w = open_w(old) // a fresh handle, which has taken no name yet
	must(&w, edit, "an edit beside abandoned stages")
	store.close(w.h)
	expect_entries(old, 17, "the image and the sixteen old stages")
	for n in 1 ..= 16 {
		left := slurp(old, fmt.ctprintf("knowledge.stage.2.%d", n))
		check(string(left) == "old", "an old stage is preserved")
		delete(left)
	}
}

case_missing_read :: proc() {
	dir := fresh_dir("missing")
	defer close_dir(dir)
	h, why := store.open(dir)
	check(why == .None, "open empty")
	defer store.close(h)
	_, drc := store.detail(h, user(), 1)
	check(drc == .Missing, "missing note")
	p, lrc := store.list(h, user(), kn.Filter{}, 0, 10)
	check(lrc == .None && len(p.rows) == 0, "empty list")
	kn.page_release(&p, context.allocator)
	_, orc := store.read_attachment(h, user(), 1, 1, kn.Content_ID{})
	check(orc == .Missing, "missing attachment")
	expect_entries(dir, 0, "reads create nothing")
}

case_roundtrip :: proc() {
	dir := fresh_dir("roundtrip")
	defer close_dir(dir)
	w := open_w(dir)
	secret := "sk-abcdefgh12345"
	one := make_note(&w, 1, fmt.tprintf("# 東京\n本文 %s\n", secret))
	two := make_note(&w, 2, "# Two\n")
	blob := transmute([]u8)string("shared bytes 東京 \x00\x01")
	a1 := attach(&w, 1, one.revision, blob)
	a2 := attach(&w, 2, two.revision, blob)
	check(a1.reason == .None && a2.reason == .None && a1.revision == 2, "attach twice")
	expect_objects(dir, 1, "identical bytes are one physical object")
	l := must(&w, kn.Link{src = 1, src_revision = a1.revision, dst = 2, dst_revision = a2.revision}, "link")
	check(l.revision == 3, "link bumps source")
	store.close(w.h)

	reader, why := store.open(dir)
	check(why == .None, "reader open")
	d1, rc1 := store.detail(reader, user(), 1)
	check(rc1 == .None && d1.title == "東京" && !d1.has_topic && d1.revision == 3, "title and topicless scope")
	d2, rc2 := store.detail(reader, user(), 2)
	check(rc2 == .None && len(d1.bindings) == 1 && len(d2.bindings) == 1, "bindings on both notes")
	want := kn.content_id_of(blob)
	check(d1.bindings[0].digest == want && d2.bindings[0].digest == want, "content IDs match")
	text, trc := store.read_markdown(reader, user(), 1, d1.revision)
	check(trc == .None && len(text) > 0, "explicit markdown")
	check(!contains(text, "sk-abcdefgh") && contains(text, kn.REDACTED), "redaction")
	delete(text)
	att, arc := store.read_attachment(reader, user(), 1, d1.revision, want)
	check(arc == .None && string(att.bytes) == string(blob) && att.media == "application/octet-stream", "attachment bytes")
	store.attachment_release(&att, context.allocator)
	_, stale := store.read_attachment(reader, user(), 1, 2, want)
	check(stale == .Stale_Revision, "attachment needs the current revision")
	out1, o1 := store.outgoing(reader, user(), 1)
	check(o1 == .None && len(out1) == 1 && out1[0].dst == 2 && out1[0].kind == .Link, "directed link")
	delete(out1)
	out2, o2 := store.outgoing(reader, user(), 2)
	check(o2 == .None && len(out2) == 0, "no reverse edge")
	kn.summary_release(&d1, context.allocator)
	kn.summary_release(&d2, context.allocator)
	store.close(reader)

	w = open_w(dir)
	del := must(&w, kn.Delete{id = 2, expected_revision = 2}, "delete B")
	check(del.revision == 3, "tombstone successor revision")
	store.close(w.h)

	// Size-one pages across reopen concatenate to the whole feed.
	h := open_store(dir)
	full, frc := store.changes_since(h, user(), 0, 100)
	check(frc == .None && len(full.rows) > 0, "full feed")
	store.close(h)
	cursor := kn.Cursor(0)
	for i in 0 ..< len(full.rows) {
		page_h, prc := store.open(dir)
		check(prc == .None, "reopen per page")
		page, crc := store.changes_since(page_h, user(), cursor, 1)
		check(crc == .None && len(page.rows) == 1, "page of one")
		check(page.rows[0].change == full.rows[i].change, "page row equals feed row")
		cursor = page.next
		kn.change_page_release(&page, context.allocator)
		store.close(page_h)
	}
	h = open_store(dir)
	last, lrc := store.changes_since(h, user(), cursor, 1)
	check(lrc == .None && len(last.rows) == 0 && last.next == cursor, "end of feed keeps cursor")
	tomb, trc2 := store.tombstone(h, user(), 2)
	check(trc2 == .None && tomb.library == "lib" && !tomb.has_topic, "tombstone scope")
	kn.tombstone_release(&tomb, context.allocator)
	_, gone := store.detail(h, user(), 2)
	check(gone == .Missing, "deleted note is gone")
	d, drc := store.detail(h, user(), 1)
	check(drc == .None && len(d.bindings) == 1, "survivor keeps its binding")
	kn.summary_release(&d, context.allocator)
	kn.change_page_release(&full, context.allocator)
	store.close(h)
}

contains :: proc(hay, needle: string) -> bool {
	if len(needle) == 0 {return true}
	for i in 0 ..= len(hay) - len(needle) {
		if hay[i:i + len(needle)] == needle {return true}
	}
	return false
}

case_policy :: proc() {
	dir := fresh_dir("policy")
	defer close_dir(dir)
	w := open_w(dir)
	defer store.close(w.h)
	ok := make_note(&w, 1, "# 日本語 title\nbody")
	check(ok.revision == 1, "first note")
	check(run(&w, kn.Create{id = 2, library = "lib", notebook = "book", category = .Chat_Log, markdown = "x"}).reason == .Protected, "regular chat log")
	check(run(&w, kn.Create{id = 2, library = "lib", notebook = "book", category = kn.Category(7), markdown = "x"}).reason == .Invalid_Category, "unknown category")
	aliases := [?]string{"chat-log", "ChatLog", "chat_log", "CHAT LOG", "chat log"}
	for alias in aliases {
		tags := []kn.Tag{{class = .Custom, custom = alias, value = "v"}}
		check(run(&w, kn.Create{id = 2, library = "lib", notebook = "book", tags = tags, markdown = "x"}).reason == .Reserved_Marker, "custom alias")
		cat := []kn.Tag{{class = .Category, value = alias}}
		check(run(&w, kn.Create{id = 2, library = "lib", notebook = "book", tags = cat, markdown = "x"}).reason == .Reserved_Marker, "category alias")
	}
	bad := []u8{'a', 0xff, 'b'}
	check(run(&w, kn.Create{id = 2, library = "lib", notebook = "book", markdown = string(bad)}).reason == .Invalid_Text, "malformed utf-8")
	check(run(&w, kn.Create{id = 2, library = "lib", notebook = "book", markdown = "nul\x00"}).reason == .Invalid_Text, "nul byte")
	tags := make([]kn.Tag, kn.MAX_TAGS + 1)
	defer delete(tags)
	for i in 0 ..< len(tags) {tags[i] = kn.Tag{class = .Custom, custom = "t", value = fmt.tprintf("v%d", i)}}
	check(run(&w, kn.Create{id = 2, library = "lib", notebook = "book", tags = tags, markdown = "x"}).reason == .Too_Large, "tags beyond limit")
	check(run(&w, kn.Create{id = 2, library = "lib", notebook = "book", tags = tags[:kn.MAX_TAGS], markdown = "x"}).reason == .None, "tags at limit")
	check(w.ver == 2, "only effective commands advanced the version")

	// Borrowed input and returned data are independent of the store.
	buf := []u8{'#', ' ', 'a', 'b', '\n'}
	make_note(&w, 3, string(buf))
	buf[2] = 'Z'
	text, trc := store.read_markdown(w.h, user(), 3, 1)
	check(trc == .None && text == "# ab\n", "borrowed input copied")
	raw := transmute([]u8)text
	raw[2] = 'Q'
	again, _ := store.read_markdown(w.h, user(), 3, 1)
	check(again == "# ab\n", "returned data is a copy")
	delete(text)
	delete(again)

	// Exact scopes: topicless access never sees topical notes and the reverse.
	make_note(&w, 4, "# topical", "東京")
	topical := kn.Grant{actor = .User, ops = user().ops, scopes = []kn.Scope{{library = "lib", notebook = "book", topic = "東京"}}}
	plain := kn.Grant{actor = .User, ops = user().ops, scopes = []kn.Scope{{library = "lib", notebook = "book"}}}
	p, _ := store.list(w.h, topical, kn.Filter{}, 0, 10)
	check(len(p.rows) == 1 && p.rows[0].id == 4 && p.rows[0].topic == "東京", "topical scope")
	kn.page_release(&p, context.allocator)
	p, _ = store.list(w.h, plain, kn.Filter{topic = {.Exact, "東京"}}, 0, 10)
	check(len(p.rows) == 0, "filter cannot widen the grant")
	kn.page_release(&p, context.allocator)
	_, hidden := store.detail(w.h, plain, 4)
	check(hidden == .Missing, "out-of-scope note is absent")
	revoked := kn.Grant{actor = .User, ops = {.List, .Read}, scopes = plain.scopes}
	_, rr := store.read_markdown(w.h, revoked, 1, 1)
	check(rr == .Denied, "content needs its permission")
	check(store.apply(w.h, w.ver, kn.Grant{}, kn.Delete{id = 1, expected_revision = 1}).reason == .Denied, "empty grant denies")
	_, nf := store.changes_since(w.h, plain, 0, 10)
	check(nf == .Denied, "feed needs the indexing grant")
	idp, irc := store.find_by_title(w.h, plain, "lib", "book", kn.Topic_Filter{kind = .Any}, "日本語  TITLE!")
	check(irc == .None && idp == 1, "slug lookup keeps Japanese")

	// Trusted ingest is separate and immutable afterwards.
	ing := store.ingest(w.h, w.ver, kn.System_Grant{trusted = true}, kn.Ingest{id = 9, library = "lib", notebook = "book", category = .Chat_Log, markdown = "# log"})
	check(ing.reason == .None, "system ingest")
	w.ver = ing.version
	check(run(&w, kn.Edit{id = 9, expected_revision = 1, markdown = "x"}).reason == .Protected, "immutable edit")
	check(run(&w, kn.Delete{id = 9, expected_revision = 1}).reason == .Protected, "immutable delete")
	ai := kn.Grant{actor = .AI, ops = user().ops, scopes = SCOPES[:]}
	check(store.apply(w.h, w.ver, ai, kn.Edit{id = 1, expected_revision = 1, markdown = "x"}).reason == .Denied, "AI cannot edit User notes")
}

// Holds the winner inside store.apply, under the directory lock: the first
// allocation of a gated apply is made by the reload after the lock is taken.
Gate :: struct {
	passed:  bool, // only the gated worker uses it
	held:    bool, // read by the controller after holding
	holding: sync.Sema,
	release: sync.Sema,
}

gate_alloc :: proc(allocator_data: rawptr, mode: mem.Allocator_Mode, size: int, alignment: int, old_memory: rawptr, old_size: int, location: runtime.Source_Code_Location) -> ([]byte, mem.Allocator_Error) {
	g := cast(^Gate)allocator_data
	if !g.passed && (mode == .Alloc || mode == .Alloc_Non_Zeroed) {
		g.passed, g.held = true, true
		sync.sema_post(&g.holding)
		sync.sema_wait(&g.release)
	}
	backing := runtime.heap_allocator()
	return backing.procedure(backing.data, mode, size, alignment, old_memory, old_size, location)
}

// One contender with its own handle. The controller sets the inputs before the
// thread starts, reads an outcome only after the post that follows it, and owns
// the struct until the join.
Race :: struct {
	dir:       i32,
	id:        kn.Note_ID,
	ver:       u64,
	budget:    int, // first attempt repeats while Busy, up to this many calls
	gate:      ^Gate, // lifetime: owned by race(), which joins the worker first
	ready:     sync.Sema,
	start:     sync.Sema,
	reported:  sync.Sema,
	resume:    sync.Sema,
	cancelled: bool, // set before start and resume are posted
	retry:     bool, // set before resume is posted
	open:      kn.Reason,
	first:     kn.Reason,
	final:     kn.Reason,
	attempts:  int,
}

race_apply :: proc(r: ^Race, h: ^store.Store) -> kn.Reason {
	a := runtime.heap_allocator()
	if r.gate != nil {a = mem.Allocator{data = r.gate, procedure = gate_alloc}}
	r.attempts += 1
	return store.apply(h, r.ver, user(), kn.Create{id = r.id, library = "lib", notebook = "book", markdown = "# race"}, a).reason
}

race_worker :: proc(r: ^Race) {
	h, why := store.open(r.dir, runtime.heap_allocator())
	r.open = why
	sync.sema_post(&r.ready)
	sync.sema_wait(&r.start)
	if why == .None && !r.cancelled {
		for _ in 0 ..< r.budget {
			r.first = race_apply(r, h)
			if r.first != .Busy {break}
			posix.sched_yield()
		}
		r.final = r.first
	}
	// A gated worker that never reached the gate must not strand the controller.
	if r.gate != nil {sync.sema_post(&r.gate.holding)}
	sync.sema_post(&r.reported)
	sync.sema_wait(&r.resume)
	if r.retry {r.final = race_apply(r, h)}
	if why == .None {store.close(h)}
}

SPIN_BUDGET :: 100000

// Two concurrent first attempts at one version on independent handles. A Busy
// contender tries once more, only after its peer reported success: that call
// has returned, so its lock is released. With forced set, the first contender
// is held under the lock while the second exhausts the spin budget.
race :: proc(dir: i32, forced: bool) -> (winner: kn.Note_ID) {
	gate: Gate
	races := [2]Race{{dir = dir, id = 10, ver = 2, budget = 1}, {dir = dir, id = 11, ver = 2, budget = 1}}
	if forced {
		races[0].gate = &gate
		races[1].budget = SPIN_BUDGET
	}
	threads: [2]^thread.Thread
	started := true
	for &r, i in races {
		// lifetime: races and gate outlive both threads, joined below
		threads[i] = thread.create_and_start_with_poly_data(&r, race_worker)
		if threads[i] == nil {
			started = false
			break
		}
	}
	for &r, i in races {
		if threads[i] == nil {continue}
		sync.sema_wait(&r.ready)
		r.cancelled = !started
	}
	if started && forced {
		sync.sema_post(&races[0].start)
		sync.sema_wait(&gate.holding)
		sync.sema_post(&races[1].start)
		sync.sema_wait(&races[1].reported) // the winner is still held
		sync.sema_post(&gate.release)
		sync.sema_wait(&races[0].reported)
	} else {
		for &r, i in races {
			if threads[i] != nil {sync.sema_post(&r.start)}
		}
		for &r, i in races {
			if threads[i] != nil {sync.sema_wait(&r.reported)}
		}
	}
	// Contention is retried, never counted: the peer's success is confirmed first.
	for &r, i in races {
		if threads[i] == nil {continue}
		r.retry = r.first == .Busy && races[1 - i].first == .None
		sync.sema_post(&r.resume)
	}
	for t in threads {
		if t == nil {continue}
		thread.join(t)
		thread.destroy(t)
	}
	check(started, "race threads start")
	for r in races {
		fmt.println("race forced", forced, "id", r.id, "open", r.open, "first", r.first, "final", r.final, "attempts", r.attempts)
	}
	for r in races {
		check(r.open == .None, "contender opens")
		check(r.first == .None || r.first == .Stale_Version || r.first == .Busy, "expected first outcome")
	}
	if forced {
		check(gate.held, "winner held inside apply")
		check(races[1].first == .Busy && races[1].attempts >= SPIN_BUDGET, "busy through the whole spin budget under exclusion")
		check(races[0].first == .None, "held writer succeeds")
	}
	wins, stale := 0, 0
	for r in races {
		if r.final == .None {
			wins += 1
			winner = r.id
		}
		if r.final == .Stale_Version {stale += 1}
	}
	check(wins == 1 && stale == 1, "one winner, one stale")
	return
}

case_stale_writers :: proc() {
	stale_writer_case("writers", false)
	stale_writer_case("writers-contended", true)
}

stale_writer_case :: proc(name: string, forced: bool) {
	dir := fresh_dir(name)
	defer close_dir(dir)
	one := open_w(dir)
	two := open_w(dir)
	defer store.close(one.h)
	defer store.close(two.h)
	make_note(&one, 1, "# first")
	before := image_id(dir)
	check(run(&two, kn.Create{id = 2, library = "lib", notebook = "book", markdown = "# late"}).reason == .Stale_Version, "stale writer")
	check(image_id(dir) == before, "stale preserved the image")
	two.ver = 1
	make_note(&two, 2, "# late")
	check(version_of(one.h) == 2, "serialized versions")
	// Edits need the exact revision even for duplicates.
	check(run(&one, kn.Edit{id = 1, expected_revision = 7, markdown = "# x"}).reason == .Stale_Version, "stale version beats revision")
	one.ver = 2
	check(run(&one, kn.Edit{id = 1, expected_revision = 7, markdown = "# x"}).reason == .Stale_Revision, "stale revision")

	// Two racing writers from one version: exactly one wins.
	winner := race(dir, forced)
	check(version_of(one.h) == 3, "exactly one more version")
	reopened, why := store.open(dir)
	check(why == .None, "reopen after race")
	defer store.close(reopened)
	listed, lrc := store.list(reopened, user(), kn.Filter{}, 0, 10)
	check(lrc == .None && len(listed.rows) == 3, "two original notes and one racer")
	kn.page_release(&listed, context.allocator)
	for id in ([?]kn.Note_ID{1, 2, 10, 11}) {
		title, _, trc := title_of(reopened, id)
		if id == 1 {check(trc == .None && title == "first", "first note kept")}
		if id == 2 {check(trc == .None && title == "late", "second note kept")}
		if id >= 10 {check(trc == (kn.Reason.None if id == winner else .Missing), "only the winner is stored")}
		delete(title)
	}
}

case_faults :: proc() {
	blob := transmute([]u8)string("fault bytes 東京")
	digest := kn.content_id_of(blob)
	// An attachment crosses thirteen boundaries: six for a new object, seven
	// for the image. Boundaries 1-10 leave the old image; 11-13 are durable.
	for cut in 1 ..= store.CUT_POINTS {
		dir := fresh_dir(fmt.tprintf("cut%d", cut))
		defer close_dir(dir)
		w := open_w(dir)
		make_note(&w, 1, "# note")
		w.h.cut = cut
		r := store.attach(w.h, w.ver, user(), 1, 1, "application/octet-stream", blob)
		w.h.cut = 0
		durable := cut >= 11
		check(r == kn.Result{reason = .IO} || r == kn.Result{reason = .Indeterminate}, "no receipt on a fault")
		want := kn.Reason.IO
		if durable {want = .Indeterminate}
		check(r.reason == want, "fault class")
		fresh := open_store(dir)
		expect_entries(dir, 2, "the image and objects/, no image stage")
		d, drc := store.detail(fresh, user(), 1)
		check(drc == .None, "reader never sees a broken note")
		check(len(d.bindings) == (1 if durable else 0) && d.revision == (2 if durable else 1), "durable state matches the cut")
		kn.summary_release(&d, context.allocator)
		count, counted := object_count(dir)
		check(counted && count <= 1, "at most one object")
		// The existing handle and the fresh one agree on what is durable.
		listed, erc := store.list(w.h, user(), kn.Filter{}, 0, 10)
		check(erc == .None && len(listed.rows) == 1 && listed.rows[0].revision == (2 if durable else 1), "existing handle agrees")
		kn.page_release(&listed, context.allocator)
		if durable {
			check(store.apply(w.h, 2, user(), kn.Edit{id = 1, expected_revision = 2, markdown = "# x"}).reason == .Indeterminate, "handle refuses until reconciled")
			// Reopen, then recover by exact content ID: the retry changes nothing.
			store.close(w.h)
			w = open_w(dir)
			check(w.ver == 2, "reconciled version")
			again := attach(&w, 1, 2, blob)
			check(again.reason == .None && !again.changed && again.version == 2, "duplicate after commit")
		} else {
			again := attach(&w, 1, 1, blob)
			check(again.reason == .None && again.changed && again.revision == 2, "retry after interruption")
		}
		expect_objects(dir, 1, "one object after recovery")
		att, arc := store.read_attachment(fresh, user(), 1, 2, digest)
		check(arc == .None && string(att.bytes) == string(blob), "bytes after recovery")
		store.attachment_release(&att, context.allocator)
		store.close(fresh)
		store.close(w.h)
	}
	// Image-only boundaries on an edit.
	for cut in 1 ..= 7 {
		dir := fresh_dir(fmt.tprintf("edit%d", cut))
		defer close_dir(dir)
		w := open_w(dir)
		make_note(&w, 1, "# before")
		w.h.cut = cut
		r := store.apply(w.h, w.ver, user(), kn.Edit{id = 1, expected_revision = 1, markdown = "# after"})
		w.h.cut = 0
		check(r.version == 0 && !r.changed, "no receipt")
		expect_entries(dir, 1, "no image stage is left")
		fresh := open_store(dir)
		title, rev, why := title_of(fresh, 1)
		check(why == .None, "readable")
		if cut <= 4 {
			check(r.reason == .IO && title == "before" && rev == 1, "old image after prepublish fault")
			again := run(&w, kn.Edit{id = 1, expected_revision = 1, markdown = "# after"})
			check(again.reason == .None, "retry")
		} else {
			check(r.reason == .Indeterminate && title == "after" && rev == 2, "committed after replacement")
			check(run(&w, kn.Edit{id = 1, expected_revision = 2, markdown = "# again"}).reason == .Indeterminate, "blocked until reopen")
		}
		delete(title)
		store.close(fresh)
		store.close(w.h)
	}
}

case_unsafe :: proc() {
	// Wrong mode, a closed descriptor and descriptor reuse are refused.
	loose := fresh_dir("loose")
	defer close_dir(loose)
	check(posix.fchmod(posix.FD(loose), transmute(posix.mode_t)u16(0o755)) == .OK, "loosen")
	_, lrc := store.open(loose)
	check(lrc == .Unsafe_Path, "loose directory")
	_, irc := store.open(-1)
	check(irc == .Invalid, "invalid descriptor")
	spare := fresh_dir("spare")
	close_dir(spare)
	reused := i32(posix.open(fmt.ctprintf("%s/reused-file", root), {.CREAT, .RDWR, .CLOEXEC}, transmute(posix.mode_t)u16(0o600)))
	check(reused == spare, "the closed descriptor number is reused")
	_, rrc := store.open(reused)
	check(rrc == .Unsafe_Path || rrc == .Invalid, "reused descriptor is not a private directory")
	check(posix.close(posix.FD(reused)) == .OK, "close reused")
	// The caller's descriptor survives close.
	own := fresh_dir("borrowed")
	defer close_dir(own)
	h := open_store(own)
	store.close(h)
	st: posix.stat_t
	check(posix.fstat(posix.FD(own), &st) == .OK, "borrowed descriptor still open")

	dir := fresh_dir("unsafe")
	defer close_dir(dir)
	w := open_w(dir)
	blob := transmute([]u8)string("object bytes!")
	n := make_note(&w, 1, "# keep")
	a := attach(&w, 1, n.revision, blob)
	check(a.reason == .None, "attach")
	store.close(w.h)
	digest := kn.content_id_of(blob)
	oname := object_name(digest)
	od := i32(posix.openat(posix.FD(dir), "objects", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	check(od >= 0, "objects dir")
	good := image_id(dir)
	reader := open_store(dir)
	ok_read :: proc(h: ^store.Store) -> kn.Reason {
		d, why := store.detail(h, user(), 1)
		if why == .None {kn.summary_release(&d, context.allocator)}
		return why
	}
	check(ok_read(reader) == .None, "baseline read")

	// Image damage fails closed and never modifies valid data.
	image := slurp(dir, IMAGE)
	defer delete(image)
	for offset in ([?]int{0, 9, len(image) / 2, len(image) - 1}) {
		orig := image[offset]
		poke(dir, IMAGE, offset, []u8{orig ~ 0x01})
		check(ok_read(reader) == .Corrupt, "flipped byte")
		p, prc := store.list(reader, user(), kn.Filter{}, 0, 10)
		check(prc == .Corrupt && len(p.rows) == 0, "list fails closed")
		check(store.apply(reader, 1 + 1, user(), kn.Edit{id = 1, expected_revision = 2, markdown = "x"}).reason == .Corrupt, "write fails closed")
		poke(dir, IMAGE, offset, []u8{orig})
		check(image_id(dir) == good && ok_read(reader) == .None, "restored")
	}
	resize_file(dir, IMAGE, len(image) - 1)
	check(ok_read(reader) == .Corrupt, "truncated")
	resize_file(dir, IMAGE, len(image) + 3)
	check(ok_read(reader) == .Corrupt, "trailing bytes")
	resize_file(dir, IMAGE, len(image))
	poke(dir, IMAGE, 0, image)
	check(image_id(dir) == good && ok_read(reader) == .None, "image restored")
	chmod_file(dir, IMAGE, 0o644)
	check(ok_read(reader) == .Unsafe_Path, "loose image mode")
	chmod_file(dir, IMAGE, 0o600)
	check(posix.linkat(posix.FD(dir), IMAGE, posix.FD(dir), "alias", {}) == .OK, "hard link")
	check(ok_read(reader) == .Unsafe_Path, "hard-linked image")
	check(posix.unlinkat(posix.FD(dir), "alias", {}) == .OK, "unlink alias")
	check(ok_read(reader) == .None, "link count restored")

	// Objects: tampering, loss and substitution are refused, never repaired
	// silently, and valid bytes are never overwritten.
	obj := slurp(od, oname)
	defer delete(obj)
	poke(od, oname, 0, []u8{obj[0] ~ 0x01})
	check(ok_read(reader) == .Object_Corrupt, "substituted bytes")
	_, arc := store.read_attachment(reader, user(), 1, 2, digest)
	check(arc == .Object_Corrupt, "attachment refuses substituted bytes")
	r := store.attach(reader, 1 + 1, user(), 1, 2, "application/octet-stream", blob)
	check(r.reason == .Object_Conflict, "conflicting object is never overwritten")
	resize_file(od, oname, len(obj) - 1)
	check(ok_read(reader) == .Object_Corrupt, "short object")
	resize_file(od, oname, len(obj))
	poke(od, oname, 0, obj)
	check(ok_read(reader) == .None, "object restored")
	check(posix.unlinkat(posix.FD(od), oname, {}) == .OK, "lose object")
	check(posix.symlinkat("elsewhere", posix.FD(od), oname) == .OK, "symlink in place of the object")
	check(ok_read(reader) == .Unsafe_Path, "symlinked object is never followed")
	check(posix.unlinkat(posix.FD(od), oname, {}) == .OK, "drop symlink")
	check(ok_read(reader) == .Object_Missing, "missing object invalidates the read")
	rec := store.attach(reader, 1 + 1, user(), 1, 2, "application/octet-stream", blob)
	check(rec.reason == .None && !rec.changed, "recover by content ID")
	check(ok_read(reader) == .None, "object recovered")
	check(image_id(dir) == good, "image untouched by recovery")
	posix.close(posix.FD(od))
	store.close(reader)

	// A symlinked image is never followed.
	sdir := fresh_dir("symlink")
	defer close_dir(sdir)
	sw := open_w(sdir)
	make_note(&sw, 1, "# s")
	store.close(sw.h)
	check(posix.renameat(posix.FD(sdir), IMAGE, posix.FD(sdir), "moved") == .OK, "move")
	check(posix.symlinkat("moved", posix.FD(sdir), IMAGE) == .OK, "symlink image")
	sh := open_store(sdir)
	check(ok_read(sh) == .Unsafe_Path, "symlinked image")
	store.close(sh)
}

case_limits :: proc() {
	dir := fresh_dir("limits")
	defer close_dir(dir)
	w := open_w(dir)
	defer store.close(w.h)
	big := make([]u8, kn.MAX_MARKDOWN + 1)
	defer delete(big)
	for i in 0 ..< len(big) {big[i] = 'a'}
	check(run(&w, kn.Create{id = 1, library = "lib", notebook = "book", markdown = string(big)}).reason == .Too_Large, "markdown beyond limit")
	at := run(&w, kn.Create{id = 1, library = "lib", notebook = "book", markdown = string(big[:kn.MAX_MARKDOWN])})
	check(at.reason == .None, "markdown at limit")
	text, trc := store.read_markdown(w.h, user(), 1, 1)
	check(trc == .None && len(text) == kn.MAX_MARKDOWN, "limit-sized markdown reads back")
	delete(text)
	// Attachment bounds: the limit-sized object round-trips, one more is refused.
	data := make([]u8, kn.MAX_ATTACHMENT + 1)
	defer delete(data)
	check(attach(&w, 1, 1, data).reason == .Too_Large, "attachment beyond limit")
	expect_objects(dir, 0, "refused attachment stored nothing")
	ok := attach(&w, 1, 1, data[:kn.MAX_ATTACHMENT])
	check(ok.reason == .None, "attachment at limit")
	d, _ := store.detail(w.h, user(), 1)
	check(len(d.bindings) == 1 && d.bindings[0].length == kn.MAX_ATTACHMENT, "limit-sized binding")
	kn.summary_release(&d, context.allocator)
	// Pages and cursors are bounded.
	_, l0 := store.list(w.h, user(), kn.Filter{}, 0, 0)
	_, l1 := store.list(w.h, user(), kn.Filter{}, 0, 101)
	check(l0 == .Invalid_Limit && l1 == .Invalid_Limit, "page limits")
	_, c1 := store.changes_since(w.h, user(), 99, 1)
	check(c1 == .Invalid_Cursor, "cursor beyond the feed")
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

Read_API :: enum u8 {
	List,
	Attachment,
	Markdown,
}

// Each read gets its own rising budget until it succeeds, except the starved
// one, which keeps an empty budget to the cap. Returns the reads that succeeded.
// Every failure must be out of memory and return nothing.
sweep_reads :: proc(h: ^store.Store, digest: kn.Content_ID, starved: Maybe(Read_API)) -> (succeeded: bit_set[Read_API]) {
	state := Fail_State{backing = context.allocator}
	failing := mem.Allocator{data = &state, procedure = fail_alloc}
	for api in Read_API {
		skip, starve := starved.?
		for limit in 0 ..< 600 {
			state.limit, state.count = 0 if starve && skip == api else limit, 0
			switch api {
			case .List:
				p, why := store.list(h, user(), kn.Filter{}, 0, 10, failing)
				if why == .None {
					check(len(p.rows) == 2 && p.rows[0].id == 1 && p.rows[0].revision == 3 && p.rows[1].id == 2, "listed notes")
					kn.page_release(&p, failing)
					succeeded += {api}
				} else {
					check(why == .Out_Of_Memory && len(p.rows) == 0, "a failed list is empty")
				}
			case .Attachment:
				att, why := store.read_attachment(h, user(), 1, 3, digest, failing)
				if why == .None {
					check(string(att.bytes) == "alloc bytes", "attachment bytes")
					store.attachment_release(&att, failing)
					succeeded += {api}
				} else {
					check(why == .Out_Of_Memory && len(att.bytes) == 0 && att.media == "", "a failed attachment is empty")
				}
			case .Markdown:
				text, why := store.read_markdown(h, user(), 1, 3, failing)
				if why == .None {
					check(text == "# edited", "markdown")
					kn.drop(text, failing)
					succeeded += {api}
				} else {
					check(why == .Out_Of_Memory && text == "", "a failed markdown read is empty")
				}
			}
			if api in succeeded {break}
		}
	}
	return
}

case_allocation_failure :: proc() {
	dir := fresh_dir("allocfail")
	defer close_dir(dir)
	w := open_w(dir)
	defer store.close(w.h)
	make_note(&w, 1, "# base", "東京")
	blob := transmute([]u8)string("alloc bytes")
	commands := [?]kn.Command{
		kn.Create{id = 2, library = "lib", notebook = "book", tags = []kn.Tag{{class = .Person, value = "ann"}, {class = .Event, value = "kickoff"}, {class = .Decision, value = "ship"}}, markdown = "# two"},
		kn.Edit{id = 1, expected_revision = 1, topic = "東京", markdown = "# edited"},
	}
	for cmd in commands {
		before := image_id(dir)
		state := Fail_State{backing = context.allocator}
		failing := mem.Allocator{data = &state, procedure = fail_alloc}
		first_ok := -1
		for limit in 0 ..< 400 {
			state.limit, state.count = limit, 0
			r := store.apply(w.h, w.ver, user(), cmd, failing)
			if r.reason == .None {
				first_ok = limit
				w.ver = r.version
				break
			}
			check(r.reason == .Out_Of_Memory, "allocation failure reason")
			check(image_id(dir) == before, "allocation failure preserved the image")
		}
		check(first_ok > 0, "allocation failure then success")
	}
	// Attach and reads also release everything on every failure path.
	state := Fail_State{backing = context.allocator}
	failing := mem.Allocator{data = &state, procedure = fail_alloc}
	before := image_id(dir)
	done := false
	for limit in 0 ..< 600 {
		state.limit, state.count = limit, 0
		r := store.attach(w.h, w.ver, user(), 1, 2, "application/octet-stream", blob, failing)
		if r.reason == .None {
			w.ver = r.version
			done = true
			break
		}
		check(r.reason == .Out_Of_Memory, "attach allocation failure reason")
		check(image_id(dir) == before, "attach failure preserved the image")
	}
	check(done, "attach eventually succeeds")
	digest := kn.content_id_of(blob)
	all := bit_set[Read_API]{.List, .Attachment, .Markdown}
	check(sweep_reads(w.h, digest, nil) == all, "every read succeeds with enough memory")
	// A read that never succeeds is seen even while the other two do.
	for api in Read_API {
		check(sweep_reads(w.h, digest, api) == all - {api}, "a starved read is missing from the sweep")
	}

	// Multi-tag notes fail at the second and later tag without a double free,
	// for both the summary copy and the detail copy.
	detail_ok := 0
	for limit in 0 ..< 600 {
		state.limit, state.count = limit, 0
		m, drc := store.detail(w.h, user(), 2, failing)
		if drc == .None {
			check(len(m.tags) == 3, "all tags copied")
			kn.summary_release(&m, failing)
			detail_ok += 1
		} else {
			check(drc == .Out_Of_Memory, "detail allocation failure reason")
		}
	}
	check(detail_ok > 0, "detail succeeds with enough memory")

	// Blank and punctuation-only titles own no storage and are invalid.
	for title in ([?]string{"", "   ", "!!!", "。。。"}) {
		slug, sok := kn.slug_of(title, context.allocator)
		check(sok && len(slug) == 0, "empty slug")
		kn.drop(slug, context.allocator)
		_, frc := store.find_by_title(w.h, user(), "lib", "book", kn.Topic_Filter{kind = .Any}, title)
		check(frc == .Invalid_Text, "empty slug lookup is refused")
	}
}

// The number the next open would take; it moves when a descriptor is kept.
next_descriptor :: proc() -> i32 {
	fd := posix.open("/dev/null", {.CLOEXEC})
	check(fd >= 0 && posix.close(fd) == .OK, "descriptor probe")
	return i32(fd)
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

	for run_case in ([]proc(){
		case_observations,
		case_missing_read,
		case_roundtrip,
		case_policy,
		case_stale_writers,
		case_faults,
		case_image_stages,
		case_unsafe,
		case_limits,
		case_allocation_failure,
	}) {
		lowest := next_descriptor()
		run_case()
		check(open_dirs == 0 && next_descriptor() == lowest, "a case kept a descriptor")
	}

	leaks, bad := len(tracking.allocation_map), len(tracking.bad_free_array)
	for _, leak in tracking.allocation_map {
		fmt.eprintln("leak", leak.size, "bytes at", leak.location)
	}
	check(leaks == 0 && bad == 0, "leaks or bad frees")
	fmt.println("knowledge consumer ok cases", cases, "checks", passes)
}
