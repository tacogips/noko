#+test
#+build darwin
package eventschedulefile

// Native tests of the production adapter over private directories created
// below EVENTSCHEDULEFILE_TEST_ROOT. Faults and intervening edits enter through
// the private hooks, so production builds carry no switch.

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import es "../eventschedules"

TEST_ROOT :: #config(EVENTSCHEDULEFILE_TEST_ROOT, "")

@(private = "file")
NOW :: i64(1772366400) // 2026-03-01T12:00:00Z

@(private = "file")
DOC :: `{ "zeta":123456789012345678901234567890,
 "sources": [ {"kind":"webhook","id":"w"}, {"schedule":"0 * * * * *","kind":"cron", "id":"a","overlapPolicy":"queue"},
  {"kind":"cron","id":"b","schedule":"0 0 * * * *","paused" : false}, {"kind":"file-change","id":"f","path":"/x","paused":true} ],
 "rules":[{"id":"r","source":"a","workflow":"w","input_template":{"n":1.5e400,"t":"{{event.id}}"},"extra":[null]}], "more":{"k":"é\u00e9"} }
`

@(private = "file")
counter: int

// A fresh private directory holding one private events.json.
@(private = "file")
fixture :: proc(t: ^testing.T, content: string) -> string {
	testing.expect(t, TEST_ROOT != "", "EVENTSCHEDULEFILE_TEST_ROOT is required")
	counter += 1
	dir := fmt.tprintf("%s/case-%d-%d", TEST_ROOT, posix.getpid(), counter)
	testing.expect(t, posix.mkdir(strings.clone_to_cstring(dir, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR}) == .OK)
	write_config(t, dir, content)
	return dir
}

@(private = "file")
config_path :: proc(dir: string) -> cstring {
	return strings.clone_to_cstring(fmt.tprintf("%s/events.json", dir), context.temp_allocator)
}

@(private = "file")
write_config :: proc(t: ^testing.T, dir, content: string) {
	fd := posix.open(config_path(dir), {.WRONLY, .CREAT, .TRUNC}, {.IRUSR, .IWUSR})
	testing.expect(t, fd >= 0)
	defer posix.close(fd)
	testing.expect(t, write_exact(i32(fd), transmute([]u8)content))
}

@(private = "file")
contents :: proc(t: ^testing.T, dir: string) -> string {
	fd := posix.open(config_path(dir), {})
	testing.expect(t, fd >= 0)
	defer posix.close(fd)
	buf := make([]u8, 8192, context.temp_allocator)
	n := esf_read(i32(fd), raw_data(buf), len(buf))
	testing.expect(t, n >= 0)
	return string(buf[:max(n, 0)])
}

// Entries other than events.json, so a leftover temporary file is visible.
@(private = "file")
extra_entries :: proc(dir: string) -> int {
	handle := posix.opendir(strings.clone_to_cstring(dir, context.temp_allocator))
	if handle == nil {
		return -1
	}
	defer posix.closedir(handle)
	n := 0
	for {
		item := posix.readdir(handle)
		if item == nil {
			return n
		}
		name := string(cstring(rawptr(&item.d_name[0])))
		if name != "." && name != ".." && name != "events.json" {
			n += 1
		}
	}
}

@(private = "file")
paused_b :: proc() -> string {
	out, _ := strings.replace(DOC, `"paused" : false`, `"paused" : true`, 1, context.temp_allocator)
	return out
}

@(test)
test_list_inspect_and_order :: proc(t: ^testing.T) {
	dir := fixture(t, DOC)
	all, status := read(dir, "", false, NOW)
	defer result_destroy(&all)
	testing.expect_value(t, status, Status.Ok)
	testing.expect_value(t, len(all.rows), 2)
	if len(all.rows) == 2 {
		testing.expect_value(t, all.rows[0].id, "a")
		testing.expect_value(t, all.rows[1].id, "b")
		testing.expect_value(t, all.rows[0].next, NOW + 60)
		testing.expect_value(t, all.rows[1].next, NOW + 3600)
	}
	for id in ([]string{"w", "f", "missing", "A"}) {
		one, one_status := read(dir, id, true, NOW)
		testing.expect_value(t, one_status, Status.Not_Found)
		testing.expect_value(t, one.message, "schedule not found")
		result_destroy(&one)
	}
	testing.expect_value(t, contents(t, dir), DOC)
	testing.expect_value(t, extra_entries(dir), 0)
}

@(test)
test_cancel_patches_one_token :: proc(t: ^testing.T) {
	dir := fixture(t, DOC)
	for _ in 0 ..< 2 {
		r, status := cancel(dir, "b", NOW)
		testing.expect_value(t, status, Status.Ok)
		testing.expect(t, len(r.rows) == 1 && r.rows[0].paused && !r.rows[0].has_next)
		result_destroy(&r)
		testing.expect_value(t, contents(t, dir), paused_b())
	}
	inserted, inserted_status := cancel(dir, "a", NOW)
	testing.expect_value(t, inserted_status, Status.Ok)
	result_destroy(&inserted)
	want, _ := strings.replace(paused_b(), `"overlapPolicy":"queue"`, `"overlapPolicy":"queue","paused":true`, 1, context.temp_allocator)
	// Both inserted and replaced tokens survive an independent reopen.
	testing.expect_value(t, contents(t, dir), want)
	all, all_status := read(dir, "", false, NOW)
	defer result_destroy(&all)
	testing.expect_value(t, all_status, Status.Ok)
	for row in all.rows {
		testing.expect(t, row.paused && !row.has_next)
	}
	testing.expect_value(t, extra_entries(dir), 0)
}

@(test)
test_invalid_documents_are_preserved :: proc(t: ^testing.T) {
	cases := []struct {
		doc:    string,
		status: Status,
	} {
		{``, .Invalid},
		{`[]`, .Invalid},
		{`{"sources":[],"rules":[]} x`, .Invalid},
		{`{"sources":[],"rules":[],"a":1,"\u0061":2}`, .Invalid},
		{`{"sources":[{"kind":"cron","id":"a","schedule":"* * * * * *","overlap_policy":"skip","overlapPolicy":"skip"}],"rules":[]}`, .Invalid},
		{`{"sources":[{"kind":"cron","id":"a","schedule":"* * * * * *","extra":1}],"rules":[]}`, .Invalid},
		{`{"sources":[{"kind":"cron","id":"a","schedule":"* * * * * *","paused":"no"}],"rules":[]}`, .Invalid},
		{`{"sources":[{"kind":"cron","id":"a","schedule":"* * * * * *","overlapPolicy":null}],"rules":[]}`, .Invalid},
		{`{"sources":[{"kind":"nope","id":"a"}],"rules":[]}`, .Invalid},
		{`{"sources":[],"rules":[],"read_only":null}`, .Invalid},
		{`{"sources":[],"rules":[],"x":01}`, .Invalid},
		{`{"sources":[],"rules":[],"x":"\ud800"}`, .Invalid},
		{`{"sources":[{"kind":"cron","id":"a","schedule":"bad"}],"rules":[]}`, .Rejected},
		{`{"sources":[{"kind":"cron","id":"a","schedule":"* * * * * *"},{"kind":"webhook","id":"a"}],"rules":[]}`, .Rejected},
		{`{"sources":[{"kind":"chat-sdk","id":"a"}],"rules":[]}`, .Rejected},
		{`{"sources":[],"rules":[{"id":"r","source":"a","workflow":"w","input_template":["{{bad}}"]}]}`, .Rejected},
	}
	for each in cases {
		dir := fixture(t, each.doc)
		listed, status := read(dir, "", false, NOW)
		testing.expect_value(t, status, each.status)
		testing.expect_value(t, len(listed.rows), 0)
		result_destroy(&listed)
		cancelled, cancel_status := cancel(dir, "a", NOW)
		testing.expect_value(t, cancel_status, each.status)
		result_destroy(&cancelled)
		testing.expect_value(t, contents(t, dir), each.doc)
		testing.expect_value(t, extra_entries(dir), 0)
	}
}

@(test)
test_private_paths_only :: proc(t: ^testing.T) {
	dir := fixture(t, DOC)
	for bad in ([]string{"", "relative", fmt.tprintf("%s/", dir), fmt.tprintf("%s/.", dir), fmt.tprintf("%s/../x", dir), fmt.tprintf("%s/none", dir)}) {
		r, status := read(bad, "", false, NOW)
		testing.expect_value(t, status, Status.Unreadable)
		result_destroy(&r)
	}
	refused :: proc(t: ^testing.T, dir: string, loc := #caller_location) {
		denied, code := cancel(dir, "b", NOW)
		testing.expect_value(t, code, Status.Unreadable, loc = loc)
		result_destroy(&denied)
	}
	// Only entries created by this fixture are changed and restored.
	name := config_path(dir)
	cdir := strings.clone_to_cstring(dir, context.temp_allocator)
	testing.expect(t, posix.chmod(name, {.IRUSR, .IWUSR, .IRGRP}) == .OK)
	refused(t, dir)
	testing.expect(t, posix.chmod(name, {.IRUSR, .IWUSR}) == .OK)
	testing.expect(t, posix.chmod(cdir, {.IRUSR, .IWUSR, .IXUSR, .IXOTH}) == .OK)
	refused(t, dir)
	testing.expect(t, posix.chmod(cdir, {.IRUSR, .IWUSR, .IXUSR}) == .OK)
	second := strings.clone_to_cstring(fmt.tprintf("%s/second", dir), context.temp_allocator)
	testing.expect(t, posix.link(name, second) == .OK)
	refused(t, dir)
	testing.expect(t, posix.unlink(second) == .OK)
	testing.expect(t, posix.rename(name, second) == 0)
	refused(t, dir)
	testing.expect(t, posix.symlink("second", name) == .OK)
	refused(t, dir)
	testing.expect(t, posix.unlink(name) == .OK)
	testing.expect(t, posix.rename(second, name) == 0)
	alias := strings.clone_to_cstring(fmt.tprintf("%s.link", dir), context.temp_allocator)
	testing.expect(t, posix.symlink(cdir, alias) == .OK)
	refused(t, string(alias))
	testing.expect(t, posix.unlink(alias) == .OK)
	testing.expect_value(t, contents(t, dir), DOC)
	restored, restored_status := cancel(dir, "b", NOW)
	testing.expect_value(t, restored_status, Status.Ok)
	result_destroy(&restored)
}

@(test)
test_faults_before_and_after_commit :: proc(t: ^testing.T) {
	for step in ([]Step{.Temp_Create, .Short_Write, .File_Sync, .Close, .Rename}) {
		dir := fixture(t, DOC)
		r, status := cancel_with(dir, "b", NOW, {faults = {step}}, context.allocator)
		testing.expect_value(t, status, Status.Write_Failed)
		result_destroy(&r)
		testing.expect_value(t, contents(t, dir), DOC)
		testing.expect_value(t, extra_entries(dir), 0)
		again, again_status := cancel(dir, "b", NOW)
		testing.expect_value(t, again_status, Status.Ok)
		result_destroy(&again)
		testing.expect_value(t, contents(t, dir), paused_b())
	}
	synced := fixture(t, DOC)
	for _ in 0 ..< 2 {
		// The first pass fails after the rename, the second on the retry path.
		unknown, unknown_status := cancel_with(synced, "b", NOW, {faults = {.Dir_Sync}}, context.allocator)
		testing.expect_value(t, unknown_status, Status.Durability_Unknown)
		result_destroy(&unknown)
		testing.expect_value(t, contents(t, synced), paused_b())
		testing.expect_value(t, extra_entries(synced), 0)
	}
	confirmed, confirmed_status := cancel(synced, "b", NOW)
	testing.expect_value(t, confirmed_status, Status.Ok)
	result_destroy(&confirmed)
}

@(private = "file")
Swap :: struct {
	t:    ^testing.T,
	dir:  string,
	text: string,
}

@(test)
test_stale_snapshot_keeps_newer_file :: proc(t: ^testing.T) {
	newer, _ := strings.replace(DOC, `"zeta":1`, `"zeta":2`, 1, context.temp_allocator)
	dir := fixture(t, DOC)
	swap := Swap{t = t, dir = dir, text = newer}
	hooks := Hooks {
		data = &swap,
		before_rename = proc(data: rawptr) {
			s := (^Swap)(data)
			write_config(s.t, s.dir, s.text)
		},
	}
	r, status := cancel_with(dir, "b", NOW, hooks, context.allocator)
	defer result_destroy(&r)
	testing.expect_value(t, status, Status.Stale)
	testing.expect_value(t, contents(t, dir), newer)
	testing.expect_value(t, extra_entries(dir), 0)
	check_replaced_between_open_and_stat(t)
}

// What happens to the open events.json before it is examined.
@(private = "file")
Change :: enum {
	Replace,
	Replace_Open_Mode, // the replaced file also became group readable
	Hard_Link,
}

@(private = "file")
Under_Read :: struct {
	t:              ^testing.T,
	dir, next:      string,
	change:         Change,
	times, calls:   int,
	opened:         [8]posix.stat_t, // the file each attempt had opened
}

@(private = "file")
under_read :: proc(data: rawptr) {
	s := (^Under_Read)(data)
	call := s.calls
	s.calls += 1
	if call < len(s.opened) {
		testing.expect(s.t, posix.stat(config_path(s.dir), &s.opened[call]) == .OK)
	}
	if call >= s.times {
		return
	}
	beside := strings.clone_to_cstring(fmt.tprintf("%s/next", s.dir), context.temp_allocator)
	if s.change == .Hard_Link {
		testing.expect(s.t, posix.link(config_path(s.dir), beside) == .OK)
		return
	}
	fd := posix.open(beside, {.WRONLY, .CREAT, .EXCL}, {.IRUSR, .IWUSR})
	testing.expect(s.t, fd >= 0 && write_exact(i32(fd), transmute([]u8)s.next))
	posix.close(fd)
	if s.change == .Replace_Open_Mode {
		testing.expect(s.t, posix.chmod(config_path(s.dir), {.IRUSR, .IWUSR, .IRGRP}) == .OK)
	}
	testing.expect(s.t, posix.rename(beside, config_path(s.dir)) == 0)
}

// Descriptors of this process on any file an attempt opened. The inodes belong
// to this fixture, so other tests of the process cannot add to the count.
@(private = "file")
still_open :: proc(s: ^Under_Read) -> (n: int) {
	for fd in 0 ..< 1024 {
		st: posix.stat_t
		if posix.fstat(posix.FD(fd), &st) != .OK {
			continue
		}
		for seen in s.opened[:min(s.calls, len(s.opened))] {
			if st.st_dev == seen.st_dev && st.st_ino == seen.st_ino {
				n += 1
				break
			}
		}
	}
	return n
}

@(private = "file")
check_replaced_between_open_and_stat :: proc(t: ^testing.T) {
	// The newer file pauses b, so the row tells which file was read.
	cases := []struct {
		change:       Change,
		times, calls: int,
		status:       Status,
		paused:       bool,
	} {
		{.Replace, 1, 2, .Ok, true},
		{.Replace, SNAPSHOT_ATTEMPTS - 1, SNAPSHOT_ATTEMPTS, .Ok, true},
		{.Replace, SNAPSHOT_ATTEMPTS, SNAPSHOT_ATTEMPTS, .Stale, false},
		{.Replace_Open_Mode, 1, 1, .Unreadable, false},
		{.Hard_Link, 1, 1, .Unreadable, false},
	}
	for each in cases {
		dir := fixture(t, DOC)
		s := Under_Read{t = t, dir = dir, next = paused_b(), change = each.change, times = each.times}
		r, status := read_with(dir, "b", true, NOW, {after_open = under_read, data = &s}, context.allocator)
		testing.expect_value(t, status, each.status)
		testing.expect_value(t, s.calls, each.calls)
		testing.expect_value(t, still_open(&s), 0)
		if each.status == .Ok {
			testing.expect(t, len(r.rows) == 1 && r.rows[0].id == "b" && r.rows[0].paused == each.paused)
		} else {
			testing.expect_value(t, len(r.rows), 0)
		}
		if each.status == .Stale {
			testing.expect_value(t, r.message, "event configuration changed during read")
		}
		result_destroy(&r)
	}
	// A writer holds the lock and does not reopen: the unlinked file is refused.
	dir := fixture(t, DOC)
	s := Under_Read{t = t, dir = dir, next = paused_b(), change = .Replace, times = 1}
	r, status := cancel_with(dir, "b", NOW, {after_open = under_read, data = &s}, context.allocator)
	defer result_destroy(&r)
	testing.expect_value(t, status, Status.Unreadable)
	testing.expect_value(t, s.calls, 1)
	testing.expect_value(t, still_open(&s), 0)
	testing.expect_value(t, contents(t, dir), paused_b())
}

@(test)
test_lock_contention_and_release :: proc(t: ^testing.T) {
	dir := fixture(t, DOC)
	holder, _, ok := open_root(dir)
	testing.expect(t, ok)
	testing.expect_value(t, lock_root(holder), Status.Ok)
	blocked, status := cancel(dir, "b", NOW)
	testing.expect_value(t, status, Status.Busy)
	result_destroy(&blocked)
	testing.expect_value(t, contents(t, dir), DOC)
	// Readers do not take the writer lock.
	listed, list_status := read(dir, "", false, NOW)
	testing.expect_value(t, list_status, Status.Ok)
	result_destroy(&listed)
	esf_close(holder)
	r, after := cancel(dir, "b", NOW)
	testing.expect_value(t, after, Status.Ok)
	result_destroy(&r)
}

@(private = "file")
Failing :: struct {
	backing:  mem.Allocator,
	left:     int,
	live:     int,
}

@(private = "file")
failing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := (^Failing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		if size > 0 {
			if f.left == 0 {
				return nil, .Out_Of_Memory
			}
			f.left -= 1
			f.live += 1
		}
	case .Free:
		if old != nil {
			f.live -= 1
		}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old, old_size, loc)
}

// Every allocation point fails once. Nothing leaks and nothing is written.
@(test)
test_allocation_failure :: proc(t: ^testing.T) {
	dir := fixture(t, DOC)
	finished := false
	for limit in 0 ..< 64 {
		f := Failing{backing = context.allocator, left = limit}
		r, status := cancel_with(dir, "b", NOW, {}, mem.Allocator{failing_proc, &f})
		result_destroy(&r)
		testing.expect_value(t, f.live, 0)
		if status == .Ok {
			finished = true
			break
		}
		testing.expect_value(t, status, Status.Out_Of_Memory)
		testing.expect_value(t, contents(t, dir), DOC)
		testing.expect_value(t, extra_entries(dir), 0)
	}
	testing.expect(t, finished)
	testing.expect_value(t, contents(t, dir), paused_b())
}

// Reads the whole file into the caller's scratch and returns its length. ok is
// false when a step fails or the file does not fit; the end of the file alone
// ends the loop.
@(private = "file")
large_read :: proc(dir: string, scratch: []u8) -> (n: int, ok: bool) {
	fd := posix.open(config_path(dir), {})
	if fd < 0 {
		return 0, false
	}
	ended := false
	for n < len(scratch) {
		got := esf_read(i32(fd), raw_data(scratch[n:]), len(scratch) - n)
		if got < 0 && posix.errno() == .EINTR {
			continue
		}
		ended = got == 0
		if got <= 0 {
			break
		}
		n += int(got)
	}
	closed := posix.close(fd) == .OK
	return n, ended && closed
}

// The default heap ignores the size of a release. This one records it.
@(private = "file")
Sized :: struct {
	backing:       mem.Allocator,
	blocks:        [8]struct {
		at:   rawptr,
		size: int,
	},
	made, freed:   int,
	mismatched:    int,
}

@(private = "file")
sized_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	s := (^Sized)(data)
	if mode == .Free && old != nil {
		found := false
		for &block in s.blocks {
			if block.at == old {
				found = block.size == old_size
				block = {}
				break
			}
		}
		s.freed += 1
		if !found {
			s.mismatched += 1
		}
	}
	out, err := s.backing.procedure(s.backing.data, mode, size, alignment, old, old_size, loc)
	if (mode == .Alloc || mode == .Alloc_Non_Zeroed) && err == nil && raw_data(out) != nil {
		s.made += 1
		for &block in s.blocks {
			if block.at == nil {
				block = {raw_data(out), size}
				break
			}
		}
	}
	return out, err
}

@(private = "file")
large_scratch :: proc(t: ^testing.T, sized: ^Sized) -> ([]u8, bool) {
	scratch, err := make([]u8, MAX_DOCUMENT + 64, mem.Allocator{sized_proc, sized})
	ok := testing.expect(t, err == nil && len(scratch) == MAX_DOCUMENT + 64)
	return scratch, ok
}

// A failed read is not the end of a file.
@(test)
test_large_read_tells_failure_from_the_end :: proc(t: ^testing.T) {
	dir := fixture(t, "")
	sized := Sized{backing = context.allocator}
	scratch, ok := large_scratch(t, &sized)
	if !ok {
		return
	}
	n, read_ok := large_read(dir, scratch)
	testing.expect(t, read_ok && n == 0)
	// A directory opens but cannot be read.
	testing.expect(t, posix.unlink(config_path(dir)) == .OK)
	testing.expect(t, posix.mkdir(config_path(dir), {.IRUSR, .IWUSR, .IXUSR}) == .OK)
	_, read_ok = large_read(dir, scratch)
	testing.expect(t, !read_ok)
	testing.expect(t, posix.rmdir(config_path(dir)) == .OK)
	_, read_ok = large_read(dir, scratch)
	testing.expect(t, !read_ok) // no file to open
	delete(scratch, mem.Allocator{sized_proc, &sized})
	testing.expect_value(t, sized.freed, sized.made)
	testing.expect_value(t, sized.mismatched, 0)
}

@(test)
test_cancel_never_stores_a_document_a_reader_refuses :: proc(t: ^testing.T) {
	// Source a has no paused member, so cancelling it inserts 14 bytes.
	INSERTED :: len(`,"paused":true`)
	sized := Sized{backing = context.allocator}
	defer {
		// Four reads, each released with the size it was made with.
		testing.expect_value(t, sized.made, 4)
		testing.expect_value(t, sized.freed, 4)
		testing.expect_value(t, sized.mismatched, 0)
	}
	for size in ([3]int{MAX_DOCUMENT - INSERTED, MAX_DOCUMENT - INSERTED + 1, MAX_DOCUMENT}) {
		padded := make([]u8, size, context.allocator)
		defer delete(padded)
		for i in copy(padded, DOC) ..< size {
			padded[i] = ' '
		}
		dir := fixture(t, string(padded))
		result, status := cancel(dir, "a", NOW)
		scratch, scratch_ok := large_scratch(t, &sized)
		if !scratch_ok {
			return
		}
		defer delete(scratch, mem.Allocator{sized_proc, &sized})
		length, read_ok := large_read(dir, scratch)
		testing.expect(t, read_ok)
		after := scratch[:length]
		if size == MAX_DOCUMENT - INSERTED {
			testing.expect_value(t, status, Status.Ok)
			testing.expect_value(t, len(after), MAX_DOCUMENT)
			reopened, again := read(dir, "a", true, NOW)
			testing.expect_value(t, again, Status.Ok)
			testing.expect(t, len(reopened.rows) == 1 && reopened.rows[0].paused)
			result_destroy(&reopened)
			owned := make([]u8, len(after), context.allocator)
			copy(owned, after)
			visited := 0
			testing.expect_value(t, visit_bytes(owned, proc(_: ^es.Config, user: rawptr) {(^int)(user)^ += 1}, &visited), Visit_Status.Ok)
			testing.expect_value(t, visited, 1)
		} else {
			testing.expect_value(t, status, Status.Write_Failed)
			testing.expect_value(t, result.message, "cannot update event configuration: result exceeds bounds")
			testing.expect(t, string(after) == string(padded), "the original was replaced")
		}
		result_destroy(&result)
		testing.expect_value(t, extra_entries(dir), 0)
	}
	// Changing false to true shrinks the file, so it works at the cap.
	full := make([]u8, MAX_DOCUMENT, context.allocator)
	defer delete(full)
	for i in copy(full, DOC) ..< len(full) {
		full[i] = ' '
	}
	dir := fixture(t, string(full))
	result, status := cancel(dir, "b", NOW)
	defer result_destroy(&result)
	testing.expect_value(t, status, Status.Ok)
	scratch, scratch_ok := large_scratch(t, &sized)
	if !scratch_ok {
		return
	}
	defer delete(scratch, mem.Allocator{sized_proc, &sized})
	length, read_ok := large_read(dir, scratch)
	testing.expect(t, read_ok)
	testing.expect_value(t, length, MAX_DOCUMENT - 1)
}
