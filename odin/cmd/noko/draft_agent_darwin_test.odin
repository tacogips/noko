#+test
#+build darwin
package main

import draftagent "../../webhost/draftagent"

// The private folders of a draft turn: what is removed, what is left, and that a
// left folder is reported and never answers. No agent is started.
//
// The fixture builds every path in a buffer of its caller, so no lookup or join
// can lose a prefix to a refused allocation, and it stops at the first refused
// step. It writes, descends and removes only below a folder that it made.

import delegateagent "../../delegate/agent"
import flowrun "../../flowrun"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

// Writes "parent/name" and its terminator into buf. An empty part or a buffer
// without room for both is refused and writes nothing.
@(private = "file")
draft_path :: proc(buf: []u8, parent, name: string) -> (path: string, ok: bool) {
	if parent == "" || name == "" || len(parent) + len(name) + 2 > len(buf) {return "", false}
	n := copy(buf, parent)
	buf[n] = '/'
	n += 1
	n += copy(buf[n:], name)
	buf[n] = 0
	// lifetime: borrows buf, which the caller owns.
	return string(buf[:n]), true
}

// A private canonical folder below TMPDIR, made in buf. The caller owns both
// the buffer and, from a true result on, the folder.
@(private = "file")
draft_scratch :: proc(t: ^testing.T, buf: []u8) -> (root: string, ok: bool) {
	tmp := posix.getenv("TMPDIR")
	if !testing.expect(t, tmp != nil && len(tmp) > 0, "TMPDIR must name a private folder") {return "", false}
	real: [posix.PATH_MAX]u8
	if !testing.expect(t, posix.realpath(tmp, raw_data(real[:])) != nil, "TMPDIR cannot be resolved") {return "", false}
	// lifetime: template borrows buf; mkdtemp replaces the Xs in place.
	template, fits := draft_path(buf, string(cstring(raw_data(real[:]))), "noko-draft-XXXXXX")
	if !testing.expect(t, fits, "TMPDIR is too long") {return "", false}
	if !testing.expect(t, posix.mkdtemp(raw_data(buf)) != nil, "cannot create the fixture") {return "", false}
	return template, true
}

@(private = "file")
Presence :: enum u8 {
	Unknown, // the probe itself failed
	Present,
	Absent,
}

@(private = "file")
draft_presence :: proc(path: string) -> Presence {
	buf: [posix.PATH_MAX]u8
	if path == "" || len(path) >= len(buf) {return .Unknown}
	copy(buf[:], path)
	st: posix.stat_t
	if posix.lstat(cstring(raw_data(buf[:])), &st) == .OK {return .Present}
	return .Absent if posix.errno() == .ENOENT else .Unknown
}

@(private = "file")
Tree_Calls :: struct {
	data:         rawptr, // borrowed for the life of the tree
	make, remove: proc(data: rawptr, path: cstring) -> bool,
}

@(private = "file")
real_make :: proc(data: rawptr, path: cstring) -> bool {
	return flowrun.create_child(string(path))
}

@(private = "file")
real_remove :: proc(data: rawptr, path: cstring) -> bool {
	return posix.rmdir(path) == .OK
}

// A chain of folders that is deeper than the remover walks, so it is taken down
// from the leaf. It allocates nothing.
@(private = "file")
Draft_Tree :: struct {
	calls:     Tree_Calls,
	buf:       [posix.PATH_MAX]u8, // buf[:len], terminated, is the deepest folder made
	base, len: int, // the first folder made and the deepest; 0 when none is
}

@(private = "file")
tree_open :: proc(tree: ^Draft_Tree, parent, name: string) -> bool {
	if tree.len != 0 {return false}
	path := draft_path(tree.buf[:], parent, name) or_return
	if !tree.calls.make(tree.calls.data, cstring(raw_data(tree.buf[:]))) {return false}
	tree.base, tree.len = len(path), len(path)
	return true
}

@(private = "file")
tree_descend :: proc(tree: ^Draft_Tree) -> bool {
	if tree.len == 0 || tree.len + 3 > len(tree.buf) {return false}
	tree.buf[tree.len], tree.buf[tree.len + 1], tree.buf[tree.len + 2] = '/', 'd', 0
	if !tree.calls.make(tree.calls.data, cstring(raw_data(tree.buf[:]))) {
		tree.buf[tree.len] = 0
		return false
	}
	tree.len += 2
	return true
}

// Removes what the tree made, leaf first, and stops at a refusal.
@(private = "file")
tree_close :: proc(tree: ^Draft_Tree) -> bool {
	for tree.len > 0 {
		tree.buf[tree.len] = 0
		if !tree.calls.remove(tree.calls.data, cstring(raw_data(tree.buf[:]))) {return false}
		if tree.len == tree.base {
			tree.base, tree.len = 0, 0
		} else {
			tree.len -= 2
		}
	}
	return true
}

@(private = "file")
Fake_Files :: struct {
	prefix:         string, // every call must name a path below it
	refused_make:   int, // the 1-based make that fails; 0 fails none
	refused_remove: bool,
	makes, removes: int,
	removed:        [8]int, // the length of each removed path, in call order
	outside:        bool,
}

@(private = "file")
fake_calls :: proc(files: ^Fake_Files) -> Tree_Calls {
	make_one :: proc(data: rawptr, path: cstring) -> bool {
		f := (^Fake_Files)(data)
		f.makes += 1
		if !strings.has_prefix(string(path), f.prefix) {f.outside = true}
		return f.makes != f.refused_make
	}
	remove_one :: proc(data: rawptr, path: cstring) -> bool {
		f := (^Fake_Files)(data)
		if !strings.has_prefix(string(path), f.prefix) {f.outside = true}
		if f.removes < len(f.removed) {f.removed[f.removes] = len(path)}
		f.removes += 1
		return !f.refused_remove
	}
	return {data = files, make = make_one, remove = remove_one}
}

// The fixture's own refusals, on recorded calls that touch no filesystem.
@(private = "file")
draft_fixture_controls :: proc(t: ^testing.T) {
	long: [posix.PATH_MAX]u8
	for &b in long {b = 'a'}
	long[0] = '/'

	// No room for the parent, then room for the text but not its terminator.
	for parent_len in ([]int{posix.PATH_MAX - 3, posix.PATH_MAX - 5}) {
		files := Fake_Files{prefix = "/"}
		tree := Draft_Tree{calls = fake_calls(&files)}
		testing.expect(t, !tree_open(&tree, string(long[:parent_len]), "deep"))
		testing.expect(t, !tree_descend(&tree))
		testing.expect(t, tree_close(&tree))
		testing.expect_value(t, files.makes + files.removes, 0)
	}

	// The longest path that fits is made; one more level is refused unasked.
	{
		files := Fake_Files{prefix = "/"}
		tree := Draft_Tree{calls = fake_calls(&files)}
		testing.expect(t, tree_open(&tree, string(long[:posix.PATH_MAX - 6]), "deep"))
		testing.expect(t, !tree_descend(&tree))
		testing.expect_value(t, files.makes, 1)
		testing.expect(t, tree_close(&tree))
		testing.expect_value(t, files.removes, 1)
	}

	// An empty parent, as a failed lookup gives, and a refused first folder.
	{
		files := Fake_Files{prefix = "/scripted/", refused_make = 1}
		tree := Draft_Tree{calls = fake_calls(&files)}
		testing.expect(t, !tree_open(&tree, "", "deep"))
		testing.expect_value(t, files.makes, 0)
		testing.expect(t, !tree_open(&tree, "/scripted", "deep"))
		testing.expect(t, !tree_descend(&tree))
		testing.expect(t, tree_close(&tree))
		testing.expect_value(t, files.makes, 1)
		testing.expect_value(t, files.removes, 0)
		testing.expect(t, !files.outside)
	}

	// A refused level in the middle: no descent, and only what was made goes.
	{
		files := Fake_Files{prefix = "/scripted/", refused_make = 3}
		tree := Draft_Tree{calls = fake_calls(&files)}
		testing.expect(t, tree_open(&tree, "/scripted", "deep"))
		testing.expect(t, tree_descend(&tree))
		testing.expect(t, !tree_descend(&tree))
		testing.expect_value(t, files.makes, 3)
		testing.expect_value(t, tree.len, len("/scripted/deep/d"))
		testing.expect(t, tree_close(&tree))
		testing.expect_value(t, files.removes, 2)
		testing.expect_value(t, files.removed[0], len("/scripted/deep/d"))
		testing.expect_value(t, files.removed[1], len("/scripted/deep"))
		testing.expect(t, !files.outside)
	}

	// A refused removal is reported and nothing above it is tried.
	{
		files := Fake_Files{prefix = "/scripted/", refused_remove = true}
		tree := Draft_Tree{calls = fake_calls(&files)}
		testing.expect(t, tree_open(&tree, "/scripted", "deep") && tree_descend(&tree))
		testing.expect(t, !tree_close(&tree))
		testing.expect_value(t, files.removes, 1)
	}
}

@(private = "file")
refuse_removal :: proc(path: string) -> bool {
	return false
}

@(private = "file")
refuse_work_folder :: proc(path: string) -> bool {
	return !strings.has_suffix(path, "/work") && flowrun.create_child(path)
}

@(private = "file")
ID :: "0123456789abcdef0123456789abcdef"

@(private = "file")
draft_fixture_agent :: proc(base: string) -> draftagent.Draft_Agent {
	return draftagent.Draft_Agent {
		base = base,
		home = base,
		executable = "/usr/bin/true",
		agent = .Claude_Code,
		level = .Danger_Full_Access,
		allocator = context.allocator,
		create = flowrun.create_child,
		remove = flowrun.remove_child,
	}
}

@(test)
draft_folders_keep_what_they_did_not_make :: proc(t: ^testing.T) {
	draft_fixture_controls(t)

	root_buf, folder_buf, marker_buf, under_buf: [posix.PATH_MAX]u8
	base, scratch := draft_scratch(t, root_buf[:])
	if !scratch {return}
	defer testing.expect(t, flowrun.remove_child(base), "the fixture is left")
	folder, folder_fits := draft_path(folder_buf[:], base, ID)
	if !testing.expect(t, folder_fits) {return}
	marker, marker_fits := draft_path(marker_buf[:], folder, "marker")
	if !testing.expect(t, marker_fits) {return}
	if !testing.expect(t, flowrun.create_child(folder)) {return}
	if !testing.expect(t, os.write_entire_file(marker, "kept") == nil) {return}
	// A probe through a file fails; that is no proof of absence.
	under, under_fits := draft_path(under_buf[:], marker, "x")
	if !testing.expect(t, under_fits) {return}
	testing.expect_value(t, draft_presence(under), Presence.Unknown)

	d := draft_fixture_agent(base)
	s := draftagent.Draft_Slot{allocator = context.allocator}
	defer draftagent.draft_slot_free(&s)
	testing.expect_value(t, draftagent.draft_folders(&d, &s, ID), draftagent.Draft_Folders.Unavailable)
	testing.expect_value(t, draft_presence(marker), Presence.Present)
}

@(test)
draft_folders_report_a_failed_removal :: proc(t: ^testing.T) {
	root_buf, folder_buf: [posix.PATH_MAX]u8
	base, scratch := draft_scratch(t, root_buf[:])
	if !scratch {return}
	defer testing.expect(t, flowrun.remove_child(base), "the fixture is left")
	folder, fits := draft_path(folder_buf[:], base, ID)
	if !testing.expect(t, fits) {return}

	d := draft_fixture_agent(base)
	d.create = refuse_work_folder
	clean := draftagent.Draft_Slot{allocator = context.allocator}
	defer draftagent.draft_slot_free(&clean)
	testing.expect_value(t, draftagent.draft_folders(&d, &clean, ID), draftagent.Draft_Folders.Unavailable)
	if !testing.expect_value(t, draft_presence(folder), Presence.Absent) {return}

	d.remove = refuse_removal
	left := draftagent.Draft_Slot{allocator = context.allocator}
	defer draftagent.draft_slot_free(&left)
	testing.expect_value(t, draftagent.draft_folders(&d, &left, ID), draftagent.Draft_Folders.Retained)
	testing.expect_value(t, draft_presence(folder), Presence.Present)
}

@(test)
draft_probe_reports_a_retained_folder :: proc(t: ^testing.T) {
	root_buf, folder_buf: [posix.PATH_MAX]u8
	base, scratch := draft_scratch(t, root_buf[:])
	if !scratch {return}
	defer testing.expect(t, flowrun.remove_child(base), "the fixture is left")
	folder, fits := draft_path(folder_buf[:], base, ID)
	if !testing.expect(t, fits) {return}
	d := draft_fixture_agent(base)

	message, exit := draftagent.draft_probe(&d, ID)
	testing.expect_value(t, message, "")
	testing.expect_value(t, exit, 0)
	if !testing.expect_value(t, draft_presence(folder), Presence.Absent) {return}

	d.remove = refuse_removal
	message, exit = draftagent.draft_probe(&d, ID)
	testing.expect_value(t, message, draftagent.DRAFT_RETAINED)
	testing.expect_value(t, exit, 1)
	testing.expect_value(t, draft_presence(folder), Presence.Present)
}

@(test)
draft_turn_that_keeps_its_folder_never_answers :: proc(t: ^testing.T) {
	root_buf, clean_buf, refused_buf, busy_buf: [posix.PATH_MAX]u8
	base, scratch := draft_scratch(t, root_buf[:])
	if !scratch {return}
	defer testing.expect(t, flowrun.remove_child(base), "the fixture is left")

	answered :: proc() -> delegateagent.Result {
		return {facts = {succeeded = true, full_evidence = true}, answer = "{}"}
	}
	// Clean success: the folder goes and the answer is returned.
	clean, clean_fits := draft_path(clean_buf[:], base, "clean")
	if !testing.expect(t, clean_fits && flowrun.create_child(clean)) {return}
	s := draftagent.Draft_Slot{folder = clean, remove = flowrun.remove_child}
	s.turn.result = answered()
	draftagent.draft_settle(&s)
	testing.expect(t, !s.retained)
	testing.expect_value(t, draft_presence(s.folder), Presence.Absent)
	outcome, answer, reason := draftagent.draft_outcome(&s.turn.result, s.retained, context.allocator)
	testing.expect_value(t, answer, "{}")
	testing.expect(t, outcome == .Answered && reason == "")
	delete(answer)

	// A tree deeper than the remover walks. Its defer runs before the root's.
	tree := Draft_Tree{calls = {make = real_make, remove = real_remove}}
	defer testing.expect(t, tree_close(&tree), "the deep fixture is left")
	if !testing.expect(t, tree_open(&tree, base, "deep")) {return}
	// lifetime: the deep slot borrows the first tree.base bytes of tree.buf,
	// which no descent or removal changes while the slot is used.
	deep := draftagent.Draft_Slot{folder = string(tree.buf[:tree.base]), remove = flowrun.remove_child}
	for _ in 0 ..< 18 {
		if !testing.expect(t, tree_descend(&tree)) {return}
	}

	refused_folder, refused_fits := draft_path(refused_buf[:], base, "refused")
	if !testing.expect(t, refused_fits && flowrun.create_child(refused_folder)) {return}
	refused := draftagent.Draft_Slot{folder = refused_folder, remove = refuse_removal}
	// A process cleanup that failed leaves even a removable folder alone.
	busy_folder, busy_fits := draft_path(busy_buf[:], base, "busy")
	if !testing.expect(t, busy_fits && flowrun.create_child(busy_folder)) {return}
	busy := draftagent.Draft_Slot{folder = busy_folder, remove = flowrun.remove_child}

	for slot in ([]^draftagent.Draft_Slot{&deep, &refused, &busy}) {
		slot.turn.result = answered()
		if slot == &busy {slot.turn.result.facts.cleanup_failed = true}
		draftagent.draft_settle(slot)
		testing.expect(t, slot.retained, slot.folder)
		testing.expect_value(t, draft_presence(slot.folder), Presence.Present)
		got, text, why := draftagent.draft_outcome(&slot.turn.result, slot.retained, context.allocator)
		testing.expect(t, got == .Failed && text == "")
		testing.expect_value(t, why, "cleanup_failed")
	}
}

// Every release is made for real and counted; `fail` reports the first or the
// second as failed.
@(private = "file")
Draft_Releases :: struct {
	fail:   [2]bool,
	calls:  int,
	seen:   [2]u64, // the inode behind each released descriptor
	unmade: bool, // a real close failed, so a descriptor was not open
}

@(private = "file")
draft_inode :: proc(path: string) -> u64 {
	buf: [posix.PATH_MAX]u8
	if path == "" || len(path) >= len(buf) {return 0}
	copy(buf[:], path)
	st: posix.stat_t
	if posix.lstat(cstring(raw_data(buf[:])), &st) != .OK {return 0}
	return u64(st.st_ino)
}

@(private = "file")
draft_faulted_release :: proc(data: rawptr, fd: posix.FD) -> bool {
	r := (^Draft_Releases)(data)
	st: posix.stat_t
	known := posix.fstat(fd, &st) == .OK
	if posix.close(fd) != .OK {r.unmade = true}
	at := r.calls
	r.calls += 1
	if at >= len(r.seen) {return false}
	if known {r.seen[at] = u64(st.st_ino)}
	return !r.fail[at]
}

@(test)
draft_base_publishes_only_after_both_releases :: proc(t: ^testing.T) {
	root_buf, app_buf, want_buf: [posix.PATH_MAX]u8
	home, scratch := draft_scratch(t, root_buf[:])
	if !scratch {return}
	defer testing.expect(t, flowrun.remove_child(home), "the fixture is left")
	app, app_fits := draft_path(app_buf[:], home, ".noko/nokoapp")
	if !testing.expect(t, app_fits) {return}
	want, want_fits := draft_path(want_buf[:], app, "drafts")
	if !testing.expect(t, want_fits) {return}

	// Made on the first call and reused by the later ones.
	for fail in ([][2]bool{{false, false}, {true, false}, {false, true}, {true, true}, {false, false}}) {
		releases := Draft_Releases{fail = fail}
		path, ok := draftagent.draft_base(home, context.allocator, draft_faulted_release, &releases)
		clean := !fail[0] && !fail[1]
		testing.expectf(t, ok == clean, "ok %v with %v", ok, fail)
		testing.expect_value(t, path, want if clean else "")
		delete(path)
		testing.expect_value(t, releases.calls, 2)
		// The child goes first and each descriptor once.
		testing.expect_value(t, releases.seen[0], draft_inode(want))
		testing.expect_value(t, releases.seen[1], draft_inode(app))
		testing.expect(t, releases.seen[0] != 0 && releases.seen[0] != releases.seen[1])
		testing.expect(t, !releases.unmade)
		testing.expect_value(t, draft_presence(want), Presence.Present)
	}
}

@(test)
draft_base_releases_what_it_opened :: proc(t: ^testing.T) {
	root_buf, app_buf, drafts_buf: [posix.PATH_MAX]u8
	home, scratch := draft_scratch(t, root_buf[:])
	if !scratch {return}
	defer testing.expect(t, flowrun.remove_child(home), "the fixture is left")
	app, app_fits := draft_path(app_buf[:], home, ".noko/nokoapp")
	if !testing.expect(t, app_fits) {return}
	drafts, drafts_fits := draft_path(drafts_buf[:], app, "drafts")
	if !testing.expect(t, drafts_fits) {return}
	noko_buf: [posix.PATH_MAX]u8
	noko, noko_fits := draft_path(noko_buf[:], home, ".noko")
	if !testing.expect(t, noko_fits && flowrun.create_child(noko) && flowrun.create_child(app)) {return}

	// A file in the way: only the root was acquired.
	if !testing.expect(t, os.write_entire_file(drafts, "in the way") == nil) {return}
	for fail in ([]bool{false, true}) {
		releases := Draft_Releases{fail = {fail, false}}
		path, ok := draftagent.draft_base(home, context.allocator, draft_faulted_release, &releases)
		testing.expect(t, !ok && path == "")
		delete(path)
		testing.expect_value(t, releases.calls, 1)
		testing.expect(t, !releases.unmade)
	}
	if !testing.expect(t, os.remove(drafts) == nil) {return}

	// A folder that others may read: both were acquired and both are released.
	if !testing.expect(t, flowrun.create_child(drafts)) {return}
	// lifetime: draft_path terminated drafts inside drafts_buf.
	if !testing.expect(t, posix.chmod(cstring(raw_data(drafts_buf[:])), {.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IXGRP}) == .OK) {return}
	releases := Draft_Releases{}
	path, ok := draftagent.draft_base(home, context.allocator, draft_faulted_release, &releases)
	testing.expect(t, !ok && path == "")
	delete(path)
	testing.expect_value(t, releases.calls, 2)
	testing.expect(t, !releases.unmade)
}
