#+test
#+build darwin
package routinestore

import "core:mem"
import "core:sys/posix"
import "core:testing"
import routine ".."

@(private = "file")
T0 :: i64(1_700_000_000_000)

// Darwin confstr name of the canonical per-user temporary directory.
@(private = "file")
USER_TEMP_DIR :: 65537

// A private directory below the per-user temporary directory. Custody needs
// every ancestor to be closed to other writers. The build root behind TMPDIR
// cannot promise that. walk refuses symlinks, so the path is resolved first.
// A missing base fails the test instead of skipping it.
@(private = "file")
fixture :: proc(t: ^testing.T) -> (string, bool) {
	base: [1024]u8
	length := posix.confstr(posix.CS(USER_TEMP_DIR), raw_data(base[:]), len(base))
	if !testing.expect(t, length > 1 && length <= len(base)) { return "", false }
	resolved: [1024]u8
	real := posix.realpath(cstring(raw_data(base[:])), raw_data(resolved[:]))
	if !testing.expect(t, real != nil) { return "", false }
	template := concat({string(real), "/routine-store.XXXXXXXX\x00"})
	made := posix.mkdtemp(raw_data(transmute([]u8)template))
	testing.expect(t, made != nil)
	return string(made), made != nil
}

@(private = "file")
concat :: proc(parts: []string) -> string {
	total := 0
	for p in parts { total += len(p) }
	out := make([]u8, total, context.temp_allocator)
	n := 0
	for p in parts { n += copy(out[n:], p) }
	return string(out)
}

@(private = "file")
cleanup :: proc(dir: string) {
	for leaf in ([]string{"/routines.db", "/routines.db-journal"}) {
		_ = posix.unlink(cstring(raw_data(concat({dir, leaf, "\x00"}))))
	}
	_ = posix.rmdir(cstring(raw_data(concat({dir, "\x00"}))))
}

@(private = "file")
admitted :: proc() -> routine.Link {
	l := routine.Link{sequence = 1}
	l.authority[0] = 9
	return l
}

@(private = "file")
request :: proc(n: u8) -> string {
	out := make([]u8, 32, context.temp_allocator)
	for &b in out { b = '0' }
	digits := "0123456789abcdef"
	out[30] = digits[n >> 4]
	out[31] = digits[n & 15]
	return string(out)
}

@(private = "file")
create_command :: proc(name: string) -> routine.Command {
	l := admitted()
	return {action = .Create, name = name, task = "synthetic task", workflow = "example", step_minutes = 30, authority = l.authority, sequence = l.sequence}
}

@(private = "file")
make_one :: proc(t: ^testing.T, root, owner: string, n: u8) -> Snapshot {
	l := admitted()
	s, e := apply(root, owner, request(n), create_command("parity"), T0, &l)
	testing.expect_value(t, e, routine.Error.None)
	return s
}

@(test)
lifecycle_survives_reopen_and_replays_receipts :: proc(t: ^testing.T) {
	root, ok := fixture(t)
	if !ok { return }
	defer cleanup(root)
	made := make_one(t, root, "local", 1)
	defer destroy(&made)
	id := made.record.id
	again := make_one(t, root, "local", 1)
	defer destroy(&again)
	testing.expect_value(t, again.record.id, id)

	changed := create_command("other")
	l := admitted()
	_, ce := apply(root, "local", request(1), changed, T0, &l)
	testing.expect_value(t, ce, routine.Error.Request_Conflict)

	done := routine.Command{action = .Complete, target = id, expected = 1, note = "ok", has_note = true}
	c, e := apply(root, "local", request(2), done, T0 + 1, nil)
	testing.expect_value(t, e, routine.Error.None)
	defer destroy(&c)
	testing.expect(t, c.record.status == .Completed && c.record.revision == 2)

	del := routine.Command{action = .Delete, target = id, expected = 2}
	_, stale := apply(root, "local", request(3), routine.Command{action = .Delete, target = id, expected = 1}, T0 + 2, nil)
	testing.expect_value(t, stale, routine.Error.Stale)
	d, de := apply(root, "local", request(4), del, T0 + 2, nil)
	testing.expect_value(t, de, routine.Error.None)
	defer destroy(&d)
	testing.expect(t, d.record.deleted && d.record.revision == 3)
	replayed, re := apply(root, "local", request(4), del, T0 + 99, nil)
	testing.expect_value(t, re, routine.Error.None)
	defer destroy(&replayed)
	testing.expect(t, replayed.record == d.record)
	_, ge := get(root, "local", id)
	testing.expect_value(t, ge, routine.Error.Missing)
	page, le := list(root, "local", {limit = 10})
	testing.expect_value(t, le, routine.Error.None)
	defer destroy_page(&page)
	testing.expect_value(t, len(page.items), 0)
	// Metadata survives a reopen, and a changed value is a request conflict.
	tagged := create_command("tagged")
	tagged.instruction, tagged.has_instruction = "quietly", true
	tagged.bot_id, tagged.has_bot_id = "bot-7", true
	m, me := apply(root, "local", request(5), tagged, T0 + 3, &l)
	testing.expect_value(t, me, routine.Error.None)
	defer destroy(&m)
	read, rde := get(root, "local", m.record.id)
	testing.expect_value(t, rde, routine.Error.None)
	defer destroy(&read)
	testing.expect(t, read.record.meta == tagged.meta)
	tagged.bot_id = "bot-8"
	_, mc := apply(root, "local", request(5), tagged, T0 + 4, &l)
	testing.expect_value(t, mc, routine.Error.Request_Conflict)
}

// The times of model.qnt terminalTest. Each call opens the store again.
@(test)
a_deleted_completion_keeps_its_time_and_replays :: proc(t: ^testing.T) {
	root, ok := fixture(t)
	if !ok { return }
	defer cleanup(root)
	l := admitted()
	made, me := apply(root, "local", request(1), create_command("terminal"), 1000, &l)
	if !testing.expect_value(t, me, routine.Error.None) { return }
	defer destroy(&made)
	id := made.record.id
	done := routine.Command{action = .Complete, target = id, expected = 1, note = "ok", has_note = true}
	c, ce := apply(root, "local", request(2), done, 2000, nil)
	if !testing.expect_value(t, ce, routine.Error.None) { return }
	defer destroy(&c)
	del := routine.Command{action = .Delete, target = id, expected = 2}
	d, de := apply(root, "local", request(3), del, 4000, nil)
	if !testing.expect_value(t, de, routine.Error.None) { return }
	defer destroy(&d)
	replayed, re := apply(root, "local", request(3), del, 5000, nil)
	if !testing.expect_value(t, re, routine.Error.None) { return }
	defer destroy(&replayed)
	testing.expect(t, replayed.record == d.record)
	testing.expect_value(t, replayed.record.revision, c.record.revision + 1)
	testing.expect(t, replayed.record.deleted && replayed.record.status == .Completed)
	testing.expect_value(t, replayed.record.completed_ms, i64(2000))
	testing.expect_value(t, replayed.record.updated_ms, i64(4000))
	testing.expect_value(t, replayed.record.note, "ok")
	_, ge := get(root, "local", id)
	testing.expect_value(t, ge, routine.Error.Missing)
	page, le := list(root, "local", {limit = 10})
	testing.expect_value(t, le, routine.Error.None)
	defer destroy_page(&page)
	testing.expect_value(t, len(page.items), 0)
}

@(test)
failed_receipt_rolls_back_the_row :: proc(t: ^testing.T) {
	root, ok := fixture(t)
	if !ok { return }
	defer cleanup(root)
	made := make_one(t, root, "local", 1)
	defer destroy(&made)
	command := routine.Command{action = .Delete, target = made.record.id, expected = 1}
	fault, fault_reached = .Fail_Receipt, false
	_, e := apply(root, "local", request(2), command, T0 + 1, nil)
	fault = .None
	testing.expect_value(t, e, routine.Error.Storage)
	testing.expect(t, fault_reached)
	kept, ge := get(root, "local", made.record.id)
	testing.expect_value(t, ge, routine.Error.None)
	defer destroy(&kept)
	testing.expect(t, kept.record == made.record)
	_, found, pe := replay(root, "local", request(2), command)
	testing.expect(t, !found && pe == .None)
}

@(test)
listing_filters_the_owner_before_ordering_and_limit :: proc(t: ^testing.T) {
	root, ok := fixture(t)
	if !ok { return }
	defer cleanup(root)
	l := admitted()
	ids := [?]string{"b0000000000000000000000000000000", "a0000000000000000000000000000000", "00000000000000000000000000000000"}
	owners := [?]string{"local", "local", "other"}
	for id, i in ids {
		s, e := apply_with_id(root, owners[i], request(u8(i + 1)), create_command("n"), id, T0, &l, context.allocator)
		testing.expect_value(t, e, routine.Error.None)
		destroy(&s)
	}
	one, e := list(root, "local", {limit = 1})
	testing.expect_value(t, e, routine.Error.None)
	defer destroy_page(&one)
	testing.expect(t, len(one.items) == 1 && one.items[0].record.id == ids[1])
	for bad in ([]int{0, 1001}) {
		_, be := list(root, "local", {limit = bad})
		testing.expect_value(t, be, routine.Error.Invalid)
	}
	all, ae := list(root, "local", {limit = 1000})
	testing.expect_value(t, ae, routine.Error.None)
	defer destroy_page(&all)
	testing.expect_value(t, len(all.items), 2)
	// A duplicate identity fails without overwriting the first record.
	_, dup := apply_with_id(root, "local", request(9), create_command("z"), ids[0], T0, &l, context.allocator)
	testing.expect(t, dup != .None)
	kept, ge := get(root, "local", ids[0])
	testing.expect_value(t, ge, routine.Error.None)
	defer destroy(&kept)
	testing.expect_value(t, kept.record.name, "n")
	// Foreign rows stay hidden from another owner and visible to an admin.
	_, hidden := get(root, "local", ids[2])
	testing.expect_value(t, hidden, routine.Error.Missing)
	crossed, ce := list(root, "local", {limit = 1000}, context.allocator, true)
	testing.expect_value(t, ce, routine.Error.None)
	defer destroy_page(&crossed)
	testing.expect_value(t, len(crossed.items), 3)
	del := routine.Command{action = .Delete, target = ids[2], expected = 1}
	_, denied := apply(root, "local", request(10), del, T0 + 1, nil)
	testing.expect_value(t, denied, routine.Error.Missing)
	// An admin edit keeps the stored owner and records its own receipt.
	gone, de := apply(root, "local", request(10), del, T0 + 1, nil, context.allocator, true)
	testing.expect_value(t, de, routine.Error.None)
	defer destroy(&gone)
	testing.expect(t, gone.record.owner == "other" && gone.record.deleted)
	// Losing admin access also loses the replay of that receipt.
	_, found, lost := replay(root, "local", request(10), del, context.allocator)
	testing.expect(t, found && lost == .Missing)
	again, found_again, re := replay(root, "local", request(10), del, context.allocator, true)
	testing.expect(t, found_again && re == .None)
	defer destroy(&again)
	testing.expect_value(t, again.record.owner, "other")
}

@(test)
custody_refuses_unsafe_roots :: proc(t: ^testing.T) {
	root, ok := fixture(t)
	if !ok { return }
	defer cleanup(root)
	_, missing := get(root, "local", "0123456789abcdef0123456789abcdef")
	testing.expect_value(t, missing, routine.Error.Missing_Store)
	path := cstring(raw_data(concat({root, "\x00"})))
	_ = posix.chmod(path, {.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IXGRP})
	l := admitted()
	_, open_mode := apply(root, "local", request(1), create_command("n"), T0, &l)
	testing.expect_value(t, open_mode, routine.Error.Unsafe)
	_ = posix.chmod(path, {.IRUSR, .IWUSR, .IXUSR})
	stray := cstring(raw_data(concat({root, "/stray\x00"})))
	fd := posix.open(stray, {.CREAT, .WRONLY}, {.IRUSR, .IWUSR})
	_ = posix.close(fd)
	_, other := apply(root, "local", request(1), create_command("n"), T0, &l)
	testing.expect_value(t, other, routine.Error.Unsafe)
	_ = posix.unlink(stray)
}

@(private = "file")
open_descriptors :: proc() -> (n: int) {
	for i in 0 ..< 256 {
		st: posix.stat_t
		if posix.fstat(posix.FD(i), &st) == .OK { n += 1 }
	}
	return
}

@(test)
every_path_releases_its_descriptors :: proc(t: ^testing.T) {
	root, ok := fixture(t)
	if !ok { return }
	defer cleanup(root)
	made := make_one(t, root, "local", 1)
	defer destroy(&made)
	id := made.record.id
	before := open_descriptors()

	got, ge := get(root, "local", id)
	testing.expect_value(t, ge, routine.Error.None)
	destroy(&got)
	_, missing := get(root, "local", "0123456789abcdef0123456789abcdef")
	testing.expect_value(t, missing, routine.Error.Missing)
	_, oom := get(root, "local", id, mem.nil_allocator())
	testing.expect_value(t, oom, routine.Error.Out_Of_Memory)
	page, le := list(root, "local", {limit = 10})
	testing.expect_value(t, le, routine.Error.None)
	destroy_page(&page)
	stale := routine.Command{action = .Delete, target = id, expected = 9}
	_, se := apply(root, "local", request(2), stale, T0 + 1, nil)
	testing.expect_value(t, se, routine.Error.Stale)
	command := routine.Command{action = .Delete, target = id, expected = 1}
	fault, fault_reached = .Fail_Receipt, false
	_, fe := apply(root, "local", request(3), command, T0 + 1, nil)
	fault = .None
	testing.expect_value(t, fe, routine.Error.Storage)
	again := make_one(t, root, "local", 1)
	destroy(&again)

	testing.expect_value(t, open_descriptors(), before)
}

@(test)
replaced_database_or_root_is_refused :: proc(t: ^testing.T) {
	root, ok := fixture(t)
	if !ok { return }
	defer cleanup(root)
	made := make_one(t, root, "local", 1)
	defer destroy(&made)
	h: Handle
	oerr := open_handle(&h, root, .Read)
	testing.expect_value(t, oerr, routine.Error.None)
	if oerr != .None { return }
	defer close_handle(&h)
	testing.expect_value(t, still_bound(&h), routine.Error.None)

	// A listing names the directory it read, with and without rows.
	st: posix.stat_t
	testing.expect(t, posix.stat(cstring(raw_data(concat({root, "\x00"}))), &st) == .OK)
	for owner in ([]string{"local", "nobody"}) {
		page, perr := list(root, owner, {limit = 1})
		testing.expect_value(t, perr, routine.Error.None)
		testing.expect_value(t, len(page.items), 1 if owner == "local" else 0)
		testing.expect_value(t, page.bound_device, u64(st.st_dev))
		testing.expect_value(t, page.bound_inode, u64(st.st_ino))
		destroy_page(&page)
	}

	// The open handle keeps the old inodes alive, so a new file or directory
	// at the same path cannot reuse their identity.
	db := cstring(raw_data(concat({root, "/routines.db\x00"})))
	testing.expect(t, posix.unlink(db) == .OK)
	fd := posix.open(db, {.CREAT, .EXCL, .WRONLY}, {.IRUSR, .IWUSR})
	_ = posix.close(fd)
	testing.expect_value(t, still_bound(&h), routine.Error.Unsafe)

	dir := cstring(raw_data(concat({root, "\x00"})))
	testing.expect(t, posix.unlink(db) == .OK)
	testing.expect(t, posix.rmdir(dir) == .OK)
	testing.expect(t, posix.mkdir(dir, {.IRUSR, .IWUSR, .IXUSR}) == .OK)
	testing.expect_value(t, still_bound(&h), routine.Error.Unsafe)
}

@(private = "file")
swap_here, swap_other, swap_aside: cstring

// false: the other directory takes the path. true: the first one is back.
@(private = "file")
swap_directories :: proc(opened: bool) {
	if !opened {
		_ = posix.rename(swap_here, swap_aside)
		_ = posix.rename(swap_other, swap_here)
	} else {
		_ = posix.rename(swap_here, swap_other)
		_ = posix.rename(swap_aside, swap_here)
	}
}

// The path holds the other store only while SQLite opens it. Every path check
// before and after sees the first directory, so only the opened file can tell.
@(test)
a_swap_around_the_sqlite_open_is_refused :: proc(t: ^testing.T) {
	first, ok := fixture(t)
	if !ok { return }
	defer cleanup(first)
	second, ok2 := fixture(t)
	if !ok2 { return }
	defer cleanup(second)
	mine := make_one(t, first, "local", 1)
	defer destroy(&mine)
	theirs := make_one(t, second, "local", 2)
	defer destroy(&theirs)
	testing.expect(t, mine.record.id != theirs.record.id)

	swap_here = cstring(raw_data(concat({first, "\x00"})))
	swap_other = cstring(raw_data(concat({second, "\x00"})))
	swap_aside = cstring(raw_data(concat({first, ".aside\x00"})))
	around_open = swap_directories
	page, le := list(first, "local", {limit = 10})
	around_open = nil
	testing.expect_value(t, le, routine.Error.Unsafe)
	testing.expect_value(t, len(page.items), 0)
	destroy_page(&page)

	// The swap is over, so the same calls read the first store again.
	clean, ce := list(first, "local", {limit = 10})
	testing.expect_value(t, ce, routine.Error.None)
	defer destroy_page(&clean)
	if testing.expect_value(t, len(clean.items), 1) {
		testing.expect_value(t, clean.items[0].record.id, mine.record.id)
	}
	// A write that opens during a swap changes neither store.
	around_open = swap_directories
	l := admitted()
	_, we := apply(first, "local", request(3), create_command("swapped"), T0, &l)
	around_open = nil
	testing.expect_value(t, we, routine.Error.Unsafe)
	for root, i in ([]string{first, second}) {
		kept, ke := list(root, "local", {limit = 10})
		testing.expect_value(t, ke, routine.Error.None)
		testing.expect_value(t, len(kept.items), 1)
		if len(kept.items) == 1 { testing.expect_value(t, kept.items[0].record.id, theirs.record.id if i == 1 else mine.record.id) }
		destroy_page(&kept)
	}
}

@(test)
allocation_failure_returns_no_record :: proc(t: ^testing.T) {
	root, ok := fixture(t)
	if !ok { return }
	defer cleanup(root)
	made := make_one(t, root, "local", 1)
	defer destroy(&made)
	_, e := get(root, "local", made.record.id, mem.nil_allocator())
	testing.expect_value(t, e, routine.Error.Out_Of_Memory)
}
