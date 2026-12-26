#+build darwin
#+test
package modelconfig_store

import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import mc ".."

@(private)
fixture :: proc(t: ^testing.T) -> (home: string, ok: bool) {
	tmp := os.get_env("TMPDIR", context.temp_allocator)
	if tmp == "" {tmp = "/tmp"}
	tmpl, cerr := strings.concatenate({strings.trim_right(tmp, "/"), "/noko-models.XXXXXX"}, context.temp_allocator)
	if !testing.expect(t, cerr == nil) {return "", false}
	buf: [1024]u8
	if !testing.expect(t, terminated(buf[:], tmpl), "TMPDIR is too long") {return "", false}
	made := posix.mkdtemp(raw_data(buf[:]))
	if !testing.expect(t, made != nil) {return "", false}
	out: [4096]u8
	real := posix.realpath(made, raw_data(out[:]))
	if !testing.expect(t, real != nil) {return "", false}
	path, err := strings.clone(string(real), context.temp_allocator)
	if !testing.expect(t, err == nil) {return "", false}
	return path, true
}

// Copy tmpl into buf as a NUL terminated path, or refuse one that does not fit.
@(private = "file")
terminated :: proc(buf: []u8, tmpl: string) -> bool {
	if len(tmpl) >= len(buf) {return false}
	copy(buf, tmpl)
	buf[len(tmpl)] = 0
	return true
}

@(private)
remove_tree :: proc(home: string) {
	_ = os.remove_all(home)
}

@(private)
file_path :: proc(home: string) -> string {
	return strings.concatenate({home, "/.noko/nokoapp/models.conf"}, context.temp_allocator)
}

// Faults of one observation of the store's files.
@(private = "file")
Look_Fault :: enum u8 {
	None,
	Open_Refused,
	Late_Error, // the listing fails after its last entry
	Read_Refused,
}

// ok is false when the file could not be read: the text then says nothing.
@(private = "file")
bytes_of :: proc(path: string, fault := Look_Fault.None) -> (text: string, ok: bool) {
	if fault == .Read_Refused {return "", false}
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {return "", false}
	return string(data), true
}

// The bytes at path; a read that fails is a failed test.
@(private = "file")
expect_bytes :: proc(t: ^testing.T, path: string, loc := #caller_location) -> string {
	text, ok := bytes_of(path)
	testing.expect(t, ok, "the file cannot be read", loc = loc)
	return text
}

@(private)
set_user :: proc(ctx: rawptr, c: ^mc.Config) -> (mc.Config, mc.Reason) {
	return mc.apply_user(c, .Codex, (^string)(ctx)^)
}

@(private)
put :: proc(home, model: string) -> (Status, mc.Reason) {
	m := model
	_, status, why := update(home, set_user, &m, context.temp_allocator)
	return status, why
}

// Is a stage file left? ok is true only for a listing read to its end, and the
// verdict means nothing without it.
@(private = "file")
stray :: proc(home: string, fault := Look_Fault.None, allocator := context.temp_allocator) -> (found: bool, ok: bool) {
	if fault == .Open_Refused {return false, false}
	joined, jerr := strings.concatenate({home, "/.noko/nokoapp"}, allocator)
	if jerr != nil {return false, false}
	area, aerr := strings.clone_to_cstring(joined, allocator)
	if aerr != nil {return false, false}
	listing := posix.opendir(area)
	if listing == nil {return false, false}
	defer posix.closedir(listing)
	for {
		c_errno()^ = 0
		entry := posix.readdir(listing)
		if entry == nil {break}
		name := string(cstring(&entry.d_name[0]))
		if strings.has_prefix(name, STAGE_PREFIX) && name != LOCK_NAME {
			found = true
		}
	}
	if fault == .Late_Error {c_errno()^ = EINTR}
	return found, c_errno()^ == 0
}

@(test)
test_absent_reads_create_nothing :: proc(t: ^testing.T) {
	home, made := fixture(t)
	if !made {return}
	defer remove_tree(home)
	c, status := load(home, context.temp_allocator)
	testing.expect(t, status == .Absent && c.revision == 0)
	testing.expect(t, !os.exists(strings.concatenate({home, "/.noko"}, context.temp_allocator)))
	_, status = load("", context.temp_allocator)
	testing.expect_value(t, status, Status.No_Home)
	// An unsafe HOME holding no file has no config. It still takes no write.
	cloose := strings.clone_to_cstring(home, context.temp_allocator)
	posix.chmod(cloose, {.IRUSR, .IWUSR, .IXUSR, .IWGRP, .IXGRP, .IWOTH, .IXOTH})
	_, status = load(home, context.temp_allocator)
	testing.expect_value(t, status, Status.Absent)
	refused, _ := put(home, "fake-a")
	testing.expect_value(t, refused, Status.Unsafe)
	posix.chmod(cloose, {.IRUSR, .IWUSR, .IXUSR})
	got, why := put(home, "fake-a")
	testing.expect(t, got == .Ready && why == .None)
	c, status = load(home, context.temp_allocator)
	testing.expect(t, status == .Ready && c.revision == 1 && c.routes[.Codex].user == "fake-a")
	st: posix.stat_t
	cpath := strings.clone_to_cstring(file_path(home), context.temp_allocator)
	testing.expect(t, posix.lstat(cpath, &st) == .OK && u32(transmute(posix._mode_t)st.st_mode) == 0o100600 && st.st_nlink == 1)
}

@(test)
test_loose_mode_links_and_foreign_directory_are_refused :: proc(t: ^testing.T) {
	home, made := fixture(t)
	if !made {return}
	defer remove_tree(home)
	status, _ := put(home, "fake-a")
	testing.expect_value(t, status, Status.Ready)
	path := strings.clone_to_cstring(file_path(home), context.temp_allocator)
	refused :: proc(t: ^testing.T, home: string) {
		_, s := load(home, context.temp_allocator)
		testing.expect_value(t, s, Status.Unsafe)
		w, _ := put(home, "fake-b")
		testing.expect_value(t, w, Status.Unsafe)
	}
	posix.chmod(path, {.IRUSR, .IWUSR, .IRGRP})
	refused(t, home)
	posix.chmod(path, {.IRUSR, .IWUSR})
	other := strings.clone_to_cstring(strings.concatenate({home, "/other"}, context.temp_allocator), context.temp_allocator)
	testing.expect(t, i32(posix.link(path, other)) == 0)
	refused(t, home)
	posix.unlink(other)
	testing.expect(t, i32(posix.rename(path, other)) == 0)
	testing.expect(t, i32(posix.symlink(other, path)) == 0)
	refused(t, home)
	posix.unlink(path)
	testing.expect(t, i32(posix.rename(other, path)) == 0)
	area := strings.clone_to_cstring(strings.concatenate({home, "/.noko/nokoapp"}, context.temp_allocator), context.temp_allocator)
	posix.chmod(area, {.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IXGRP})
	refused(t, home)
	posix.chmod(area, {.IRUSR, .IWUSR, .IXUSR})
	chome := strings.clone_to_cstring(home, context.temp_allocator)
	posix.chmod(chome, {.IRUSR, .IWUSR, .IXUSR, .IWGRP, .IXGRP, .IWOTH, .IXOTH})
	refused(t, home) // a file that exists under an unsafe HOME is never ignored
	posix.chmod(chome, {.IRUSR, .IWUSR, .IXUSR})
	testing.expect_value(t, expect_bytes(t, file_path(home)), "format=noko-models-1\nrevision=1\nroute=codex\nuser=fake-a\n")

	replaced_reads_are_complete_or_busy(t)
	only_a_proven_absent_acl_is_admitted(t)
}

// A change made right after a read opened the file, before it inspects it.
@(private = "file")
Swap :: enum u8 {
	Once, // one atomic replacement
	Always, // a replacement on every attempt
	Hard_Link, // a second name for the open file
	Symlink, // the file is moved aside and the name links back to it
	Unlinked_Symlink, // the file is unlinked and the name links elsewhere
	Moved_Aside, // the file is moved aside and another takes the name
	Unsafe, // a replacement another user could read
}

@(private = "file")
Swapper :: struct {
	t:    ^testing.T, // lifetime: the running test
	home: string, // lifetime: the temporary allocator of the running test
	swap: Swap,
	hits: int,
}

@(private = "file")
swap_opened :: proc(data: rawptr) {
	s := cast(^Swapper)data
	s.hits += 1
	path := strings.clone_to_cstring(file_path(s.home), context.temp_allocator)
	other := strings.clone_to_cstring(strings.concatenate({s.home, "/other"}, context.temp_allocator), context.temp_allocator)
	switch s.swap {
	case .Once, .Always:
		if s.swap == .Always || s.hits == 1 {
			status, _ := put(s.home, "fake-b")
			testing.expect_value(s.t, status, Status.Ready)
		}
	case .Hard_Link:
		testing.expect(s.t, i32(posix.link(path, other)) == 0)
	case .Symlink:
		testing.expect(s.t, i32(posix.rename(path, other)) == 0)
		testing.expect(s.t, i32(posix.symlink(other, path)) == 0)
	case .Unlinked_Symlink:
		copied := expect_bytes(s.t, file_path(s.home))
		testing.expect(s.t, os.write_entire_file(string(other), transmute([]u8)copied) == nil)
		testing.expect(s.t, posix.chmod(other, {.IRUSR, .IWUSR}) == .OK)
		testing.expect(s.t, i32(posix.unlink(path)) == 0)
		testing.expect(s.t, i32(posix.symlink(other, path)) == 0)
	case .Moved_Aside:
		if s.hits == 1 {
			// The writer finds no file and publishes a first revision.
			testing.expect(s.t, i32(posix.rename(path, other)) == 0)
			status, _ := put(s.home, "fake-b")
			testing.expect_value(s.t, status, Status.Ready)
		}
	case .Unsafe:
		if s.hits == 1 {
			// A new inode takes the name, with a group readable mode.
			status, _ := put(s.home, "fake-b")
			testing.expect_value(s.t, status, Status.Ready)
			testing.expect(s.t, posix.chmod(path, {.IRUSR, .IWUSR, .IRGRP}) == .OK)
		}
	}
}

@(private = "file")
replaced_reads_are_complete_or_busy :: proc(t: ^testing.T) {
	for swap in Swap {
		home, made := fixture(t)
		if !made {return}
		defer remove_tree(home)
		status, _ := put(home, "fake-a")
		testing.expect_value(t, status, Status.Ready)
		s := Swapper{t = t, home = home, swap = swap}
		config, got := load_hooked(home, {data = &s, opened = swap_opened}, context.temp_allocator)
		switch swap {
		case .Once:
			testing.expect_value(t, s.hits, 2)
			testing.expect_value(t, got, Status.Ready)
			testing.expect(t, config.revision == 2 && config.routes[.Codex].user == "fake-b")
		case .Always:
			testing.expect_value(t, s.hits, READ_ATTEMPTS)
			testing.expect_value(t, got, Status.Busy)
			testing.expect_value(t, config.revision, 0)
		case .Hard_Link, .Symlink, .Unlinked_Symlink:
			testing.expect_value(t, s.hits, 1)
			testing.expect_value(t, got, Status.Unsafe)
			testing.expect_value(t, config.revision, 0)
		case .Moved_Aside:
			testing.expect_value(t, s.hits, 2)
			testing.expect_value(t, got, Status.Ready)
			testing.expect(t, config.revision == 1 && config.routes[.Codex].user == "fake-b")
		case .Unsafe:
			testing.expect_value(t, s.hits, 2)
			testing.expect_value(t, got, Status.Unsafe)
		}
	}
}

@(test)
test_each_fault_before_the_rename_keeps_the_old_bytes :: proc(t: ^testing.T) {
	observations_fail_closed(t)
	substituted_stages_are_left_alone(t)
	writes_without_progress_fail(t)
	failed_closes_are_never_ready(t)
	altered_stages_are_never_published(t)
	an_acl_gained_after_the_writer_closed_is_refused(t)
	writers_of_other_homes_take_their_own_names(t)
	when FAULTS {
		home, made := fixture(t)
		if !made {return}
		defer remove_tree(home)
		status, _ := put(home, "fake-a")
		testing.expect_value(t, status, Status.Ready)
		before := expect_bytes(t, file_path(home))
		if !testing.expect(t, before != "") {return}
		for f in ([]Fault{.Create, .Write, .File_Sync, .Rename}) {
			inject_fault(f)
			got, _ := put(home, "fake-b")
			testing.expectf(t, got == .IO, "%v: %v", f, got)
			testing.expectf(t, expect_bytes(t, file_path(home)) == before, "%v changed bytes", f)
			left, looked := stray(home)
			testing.expectf(t, looked && !left, "%v left a stage (listed: %v)", f, looked)
		}
		// A refused change keeps them too.
		got, why := put(home, "bad model")
		testing.expect(t, got == .Refused && why == .Bad_Model && expect_bytes(t, file_path(home)) == before)
	}
}

// Serves `remaining` allocations from the temporary allocator, then refuses.
@(private = "file")
Allocation_Budget :: struct {
	remaining: int,
	refused:   int,
}

@(private = "file")
allocation_budget_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	budget := cast(^Allocation_Budget)data
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if budget.remaining == 0 {
			budget.refused += 1
			return nil, .Out_Of_Memory
		}
		budget.remaining -= 1
	}
	backing := context.temp_allocator
	return backing.procedure(backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// The helpers that judge the other cases report what they could not see.
@(private = "file")
observations_fail_closed :: proc(t: ^testing.T) {
	home, made := fixture(t)
	if !made {return}
	defer remove_tree(home)
	status, _ := put(home, "fake-a")
	testing.expect_value(t, status, Status.Ready)
	left, looked := stray(home)
	testing.expect(t, looked && !left, "a clean directory") // the lock is not a stage
	planted := strings.concatenate({home, "/.noko/nokoapp/.models.1.1"}, context.temp_allocator)
	if !testing.expect(t, os.write_entire_file(planted, transmute([]u8)string("x")) == nil) {return}
	left, looked = stray(home)
	testing.expect(t, looked && left, "a real stray")
	for fault in ([]Look_Fault{.Open_Refused, .Late_Error}) {
		_, looked = stray(home, fault)
		testing.expectf(t, !looked, "%v was accepted", fault)
	}
	_, read := bytes_of(file_path(home), .Read_Refused)
	testing.expect(t, !read)
	_, read = bytes_of(strings.concatenate({home, "/missing"}, context.temp_allocator))
	testing.expect(t, !read)
	_, looked = stray(strings.concatenate({home, "/missing"}, context.temp_allocator))
	testing.expect(t, !looked)

	// The path takes two allocations; a refusal of either is no observation.
	for allowed in 0 ..< 2 {
		budget := Allocation_Budget{remaining = allowed}
		_, looked = stray(home, allocator = mem.Allocator{allocation_budget_proc, &budget})
		testing.expectf(t, !looked && budget.refused == 1, "allocation %d was not checked", allowed + 1)
	}
	enough := Allocation_Budget{remaining = 2}
	left, looked = stray(home, allocator = mem.Allocator{allocation_budget_proc, &enough})
	testing.expect(t, looked && left && enough.refused == 0, "the listing with its two allocations")

	// The fixture's template buffer keeps room for the terminator.
	long := [2000]u8{}
	for &b in long {b = 'a'}
	for length in ([]int{1023, 1024, 2000}) {
		buf: [1024]u8
		for &b in buf {b = 'x'}
		fits := terminated(buf[:], string(long[:length]))
		testing.expect_value(t, fits, length == 1023)
		testing.expectf(t, buf[1023] == (0 if fits else 'x'), "length %d: last byte %d", length, buf[1023])
	}
}

@(private = "file")
RIVAL_BYTES :: "a rival's file"

// Moves the stage aside and puts another file under its name.
@(private = "file")
Stage_Swap :: struct {
	t:    ^testing.T, // lifetime: the running test
	home: string, // lifetime: the temporary allocator of the running test
	at:   Update_Step,
	swap: bool,
	fail: bool, // the next write reports an error
	hits: int,
	name: [64]u8, // the stage name, copied out of the publisher
}

@(private = "file")
stage_swap_call :: proc(data: rawptr, step: Update_Step, name: cstring) {
	s := cast(^Stage_Swap)data
	if step != s.at {return}
	s.hits += 1
	copy(s.name[:len(s.name) - 1], string(name))
	if !s.swap {return}
	area := strings.concatenate({s.home, "/.noko/nokoapp/"}, context.temp_allocator)
	stage := strings.clone_to_cstring(strings.concatenate({area, string(name)}, context.temp_allocator), context.temp_allocator)
	moved := strings.clone_to_cstring(strings.concatenate({area, "moved-stage"}, context.temp_allocator), context.temp_allocator)
	testing.expect(s.t, i32(posix.rename(stage, moved)) == 0)
	testing.expect(s.t, os.write_entire_file(string(stage), transmute([]u8)string(RIVAL_BYTES)) == nil)
	testing.expect(s.t, posix.chmod(stage, {.IRUSR, .IWUSR}) == .OK)
}

@(private = "file")
stage_swap_write :: proc(data: rawptr, fd: i32, bytes: []u8) -> (int, i32) {
	s := cast(^Stage_Swap)data
	if s.fail {return -1, 5} // EIO
	return int(posix.write(posix.FD(fd), raw_data(bytes), uint(len(bytes)))), 0
}

@(private = "file")
substituted_stages_are_left_alone :: proc(t: ^testing.T) {
	Case :: struct {
		at:     Update_Step,
		swap:   bool,
		fail:   bool,
		status: Status,
	}
	for c in ([]Case{
		{.Synced, true, false, .Unsafe}, // just before the last inspection
		{.Staged, true, true, .IO}, // before a failing write
		{.Staged, false, true, .IO}, // the same failure without a substitution
	}) {
		home, made := fixture(t)
		if !made {return}
		defer remove_tree(home)
		status, _ := put(home, "fake-a")
		testing.expect_value(t, status, Status.Ready)
		before := expect_bytes(t, file_path(home))
		if !testing.expect(t, before != "") {return}
		s := Stage_Swap{t = t, home = home, at = c.at, swap = c.swap, fail = c.fail}
		model := "fake-b"
		_, got, _ := update_hooked(home, set_user, &model, {data = &s, call = stage_swap_call, write = stage_swap_write}, context.temp_allocator)
		testing.expect_value(t, s.hits, 1)
		testing.expect_value(t, got, c.status)
		testing.expect_value(t, expect_bytes(t, file_path(home)), before)
		if c.swap {
			rival := strings.concatenate({home, "/.noko/nokoapp/", string(cstring(&s.name[0]))}, context.temp_allocator)
			testing.expect_value(t, expect_bytes(t, rival), RIVAL_BYTES)
		} else {
			left, looked := stray(home)
			testing.expect(t, looked && !left, "the failed stage was left")
		}
	}
}

@(private = "file")
Write_Plan :: enum u8 {
	No_Progress, // zero once, then real writes so that a looping writer ends
	Interrupted_Then_Partial, // EINTR, three bytes, then real writes
	Storm, // seventeen EINTR in a row, then real calls so that a looping one ends
	Bearable, // sixteen EINTR, three bytes, sixteen EINTR, then real calls
}

// What call number `calls` of a transfer of `n` bytes does.
@(private = "file")
planned :: proc(plan: Write_Plan, calls, n: int) -> (take: int, err: i32) {
	switch plan {
	case .No_Progress:
		if calls == 1 {return 0, 0}
	case .Interrupted_Then_Partial:
		if calls == 1 {return -1, EINTR}
		if calls == 2 {return min(n, 3), 0}
	case .Storm:
		if calls <= 17 {return -1, EINTR}
	case .Bearable:
		if calls <= 16 || (calls >= 18 && calls <= 33) {return -1, EINTR}
		if calls == 17 {return min(n, 3), 0}
	}
	return n, 0
}

@(private = "file")
Writes :: struct {
	plan:  Write_Plan,
	calls: int,
}

@(private = "file")
scripted_stage_write :: proc(data: rawptr, fd: i32, bytes: []u8) -> (int, i32) {
	w := cast(^Writes)data
	w.calls += 1
	n, err := planned(w.plan, w.calls, len(bytes))
	if n <= 0 {return n, err}
	return int(posix.write(posix.FD(fd), raw_data(bytes), uint(n))), 0
}

@(private = "file")
writes_without_progress_fail :: proc(t: ^testing.T) {
	home, made := fixture(t)
	if !made {return}
	defer remove_tree(home)
	status, _ := put(home, "fake-a")
	testing.expect_value(t, status, Status.Ready)
	before := expect_bytes(t, file_path(home))
	if !testing.expect(t, before != "") {return}

	stalled := Writes{plan = .No_Progress}
	model := "fake-b"
	_, got, _ := update_hooked(home, set_user, &model, {data = &stalled, write = scripted_stage_write}, context.temp_allocator)
	testing.expect_value(t, got, Status.IO)
	testing.expect_value(t, stalled.calls, 1)
	testing.expect_value(t, expect_bytes(t, file_path(home)), before)
	left, looked := stray(home)
	testing.expect(t, looked && !left, "the failed stage was left")

	short := Writes{plan = .Interrupted_Then_Partial}
	_, got, _ = update_hooked(home, set_user, &model, {data = &short, write = scripted_stage_write}, context.temp_allocator)
	testing.expect_value(t, got, Status.Ready)
	testing.expect_value(t, short.calls, 3)
	testing.expect_value(t, expect_bytes(t, file_path(home)), "format=noko-models-1\nrevision=2\nroute=codex\nuser=fake-b\n")
	interrupted_transfers_are_bounded(t)
}

@(private = "file")
Reads :: struct {
	plan:          Write_Plan,
	calls, closed: int,
}

@(private = "file")
scripted_read :: proc(data: rawptr, fd: i32, bytes: []u8) -> (int, i32) {
	r := cast(^Reads)data
	r.calls += 1
	n, err := planned(r.plan, r.calls, len(bytes))
	if n <= 0 {return n, err}
	return int(posix.read(posix.FD(fd), raw_data(bytes), uint(n))), 0
}

// No file here has an ACL. The hook shares `data` with the scripted read.
@(private = "file")
no_list :: proc(data: rawptr, fd: i32, handle: Handle) -> (rawptr, i32) {
	return nil, ENOENT
}

@(private = "file")
counted_close :: proc(data: rawptr, fd: i32, handle: Handle) -> bool {
	(cast(^Reads)data).closed += 1
	return posix.close(posix.FD(fd)) == .OK
}

// Seventeen interruptions in a row refuse a read or a write; sixteen, progress
// and sixteen more do not.
@(private = "file")
interrupted_transfers_are_bounded :: proc(t: ^testing.T) {
	home, made := fixture(t)
	if !made {return}
	defer remove_tree(home)
	status, _ := put(home, "fake-a")
	testing.expect_value(t, status, Status.Ready)
	before := expect_bytes(t, file_path(home))
	if !testing.expect(t, before != "") {return}
	model := "fake-b"

	storm := Writes{plan = .Storm}
	_, got, _ := update_hooked(home, set_user, &model, {data = &storm, write = scripted_stage_write}, context.temp_allocator)
	testing.expect_value(t, got, Status.IO)
	testing.expect_value(t, storm.calls, 17)
	testing.expect_value(t, expect_bytes(t, file_path(home)), before)
	left, looked := stray(home)
	testing.expect(t, looked && !left, "the failed stage was left")

	reads := Reads{plan = .Storm}
	// lifetime: the host borrows `reads` for the calls below.
	host := Host{data = &reads, read = scripted_read, acl = no_list, close = counted_close}
	_, loaded := load_hooked(home, {host = host}, context.temp_allocator)
	testing.expect_value(t, loaded, Status.IO)
	testing.expect_value(t, reads.calls, 17)
	testing.expect_value(t, reads.closed, 2) // the input and its area
	reads = {plan = .Storm}
	_, got, _ = update_hooked(home, set_user, &model, {host = host}, context.temp_allocator)
	testing.expect_value(t, got, Status.IO)
	testing.expect_value(t, reads.calls, 17)
	testing.expect_value(t, reads.closed, 3) // input, lock and area
	testing.expect_value(t, expect_bytes(t, file_path(home)), before)

	reads = {plan = .Bearable}
	config, survived := load_hooked(home, {host = host}, context.temp_allocator)
	testing.expect_value(t, survived, Status.Ready)
	testing.expect_value(t, config.routes[.Codex].user, "fake-a")
	bearable := Writes{plan = .Bearable}
	_, got, _ = update_hooked(home, set_user, &model, {data = &bearable, write = scripted_stage_write}, context.temp_allocator)
	testing.expect_value(t, got, Status.Ready)
	testing.expect_value(t, bearable.calls, 34)
	testing.expect_value(t, expect_bytes(t, file_path(home)), "format=noko-models-1\nrevision=2\nroute=codex\nuser=fake-b\n")
}

@(private = "file")
FIRST_BYTES :: "format=noko-models-1\nrevision=1\nroute=codex\nuser=fake-a\n"
@(private = "file")
SECOND_BYTES :: "format=noko-models-1\nrevision=2\nroute=codex\nuser=fake-b\n"

// Really closes every descriptor, then reports failure for one kind.
@(private = "file")
Closes :: struct {
	fail:    Maybe(Handle),
	refuse:  bool, // the change refuses
	changes: int,
	counts:  [Handle]int,
}

@(private = "file")
scripted_close :: proc(data: rawptr, fd: i32, handle: Handle) -> bool {
	c := cast(^Closes)data
	c.counts[handle] += 1
	closed := posix.close(posix.FD(fd)) == .OK
	if fail, scripted := c.fail.?; scripted && fail == handle {return false}
	return closed
}

@(private = "file")
counted_change :: proc(ctx: rawptr, current: ^mc.Config) -> (mc.Config, mc.Reason) {
	c := cast(^Closes)ctx
	c.changes += 1
	next, why := mc.apply_user(current, .Codex, "fake-b")
	if c.refuse {return next, .Exhausted}
	return next, why
}

@(private = "file")
failed_closes_are_never_ready :: proc(t: ^testing.T) {
	Case :: struct {
		fail:     Maybe(Handle),
		refuse:   bool,
		status:   Status,
		revision: int,
		counts:   [Handle]int,
	}
	for c in ([]Case{
		{nil, false, .Ready, 2, {.Area = 1, .Input = 1, .Lock = 1, .Stage = 1, .Inspect = 1, .Directory = 1}},
		{Handle.Input, false, .IO, 1, {.Area = 0, .Input = 1, .Lock = 1, .Stage = 0, .Inspect = 0, .Directory = 1}},
		{Handle.Stage, false, .IO, 1, {.Area = 0, .Input = 1, .Lock = 1, .Stage = 1, .Inspect = 0, .Directory = 1}},
		{Handle.Area, false, .IO, 1, {.Area = 1, .Input = 1, .Lock = 1, .Stage = 1, .Inspect = 0, .Directory = 1}},
		{Handle.Inspect, false, .IO, 1, {.Area = 1, .Input = 1, .Lock = 1, .Stage = 1, .Inspect = 1, .Directory = 1}},
		{Handle.Lock, false, .Uncertain, 2, {.Area = 1, .Input = 1, .Lock = 1, .Stage = 1, .Inspect = 1, .Directory = 1}},
		{Handle.Directory, false, .Uncertain, 2, {.Area = 1, .Input = 1, .Lock = 1, .Stage = 1, .Inspect = 1, .Directory = 1}},
		// A refusal keeps its status.
		{Handle.Lock, true, .Refused, 1, {.Area = 0, .Input = 1, .Lock = 1, .Stage = 0, .Inspect = 0, .Directory = 1}},
		{Handle.Directory, true, .Refused, 1, {.Area = 0, .Input = 1, .Lock = 1, .Stage = 0, .Inspect = 0, .Directory = 1}},
	}) {
		home, made := fixture(t)
		if !made {return}
		defer remove_tree(home)
		status, _ := put(home, "fake-a")
		testing.expect_value(t, status, Status.Ready)
		script := Closes{fail = c.fail, refuse = c.refuse}
		hook := Update_Hook{host = {data = &script, close = scripted_close}}
		_, got, _ := update_hooked(home, counted_change, &script, hook, context.temp_allocator)
		testing.expectf(t, got == c.status, "%v: %v", c.fail, got)
		testing.expectf(t, script.counts == c.counts, "%v: closes %v", c.fail, script.counts)
		input_failed := c.fail == Handle.Input
		testing.expectf(t, script.changes == (0 if input_failed else 1), "%v: %d changes", c.fail, script.changes)
		testing.expectf(t, expect_bytes(t, file_path(home)) == (SECOND_BYTES if c.revision == 2 else FIRST_BYTES), "%v: bytes", c.fail)
		left, looked := stray(home)
		testing.expectf(t, looked && !left, "%v: a stage was left", c.fail)
		// The lock was released and no later writer is lost.
		status, _ = put(home, "fake-c")
		testing.expect_value(t, status, Status.Ready)
		after, loaded := load(home, context.temp_allocator)
		testing.expect(t, loaded == .Ready && int(after.revision) == c.revision + 1 && after.routes[.Codex].user == "fake-c")
	}
	failed_read_closes_are_never_ready(t)
	swapped_area_with_a_failed_close_is_unsafe(t)
}

@(private = "file")
Area_Swap :: struct {
	t:    ^testing.T, // lifetime: the running test
	home: string, // lifetime: the temporary allocator of the running test
	hits: int,
}

// Moves the pinned area away and puts another private one under its name.
@(private = "file")
swap_area :: proc(data: rawptr, step: Update_Step, _: cstring) {
	s := cast(^Area_Swap)data
	if step != .Synced {return}
	s.hits += 1
	area := area_path(s.home, "")
	moved := strings.clone_to_cstring(strings.concatenate({s.home, "/.noko/moved-area"}, context.temp_allocator), context.temp_allocator)
	testing.expect(s.t, i32(posix.rename(area, moved)) == 0)
	testing.expect(s.t, posix.mkdir(area, {.IRUSR, .IWUSR, .IXUSR}) == .OK)
	testing.expect(s.t, posix.chmod(area, {.IRUSR, .IWUSR, .IXUSR}) == .OK)
}

// A substituted area whose reopened descriptor also fails to close is Unsafe,
// never IO, and nothing is published in either area.
@(private = "file")
swapped_area_with_a_failed_close_is_unsafe :: proc(t: ^testing.T) {
	home, made := fixture(t)
	if !made {return}
	defer remove_tree(home)
	status, _ := put(home, "fake-a")
	testing.expect_value(t, status, Status.Ready)
	swap := Area_Swap{t = t, home = home}
	script := Closes{fail = Handle.Area}
	hook := Update_Hook{data = &swap, call = swap_area, host = {data = &script, close = scripted_close}}
	_, got, _ := update_hooked(home, counted_change, &script, hook, context.temp_allocator)
	testing.expect_value(t, swap.hits, 1)
	testing.expect_value(t, got, Status.Unsafe)
	testing.expectf(t, script.counts == {.Area = 1, .Input = 1, .Lock = 1, .Stage = 1, .Inspect = 0, .Directory = 1}, "closes %v", script.counts)
	old := strings.concatenate({home, "/.noko/moved-area/models.conf"}, context.temp_allocator)
	testing.expect_value(t, expect_bytes(t, old), FIRST_BYTES)
	testing.expect(t, !os.exists(file_path(home)), "published in the substituted area")
}

// A read releases its input and its area once. Losing either turns a Ready
// read into IO with nothing handed out, and leaves any other outcome as it is.
@(private = "file")
failed_read_closes_are_never_ready :: proc(t: ^testing.T) {
	Case :: struct {
		fail:   Maybe(Handle),
		loose:  bool, // the file is readable by the group
		empty:  bool, // the area holds no file
		status: Status,
		inputs: int,
	}
	for c in ([]Case{
		{nil, false, false, .Ready, 1},
		{Handle.Input, false, false, .IO, 1},
		{Handle.Directory, false, false, .IO, 1},
		{Handle.Directory, true, false, .Unsafe, 1},
		{nil, false, true, .Absent, 0},
		{Handle.Directory, false, true, .Absent, 0},
	}) {
		home, made := fixture(t)
		if !made {return}
		defer remove_tree(home)
		status, _ := put(home, "fake-a")
		testing.expect_value(t, status, Status.Ready)
		path := strings.clone_to_cstring(file_path(home), context.temp_allocator)
		if c.loose {testing.expect(t, posix.chmod(path, {.IRUSR, .IWUSR, .IRGRP}) == .OK)}
		if c.empty {testing.expect(t, i32(posix.unlink(path)) == 0)}
		script := Closes{fail = c.fail}
		config, got := load_hooked(home, {host = {data = &script, close = scripted_close}}, context.temp_allocator)
		testing.expectf(t, got == c.status, "%v %v: %v", c.fail, c.status, got)
		testing.expectf(t, script.counts == {.Area = 0, .Input = c.inputs, .Lock = 0, .Stage = 0, .Inspect = 0, .Directory = 1}, "%v: closes %v", c.fail, script.counts)
		testing.expectf(t, int(config.revision) == (1 if got == .Ready else 0), "%v: revision %v", c.fail, config.revision)
		testing.expectf(t, config.routes[.Codex].user == ("fake-a" if got == .Ready else ""), "%v: output", c.fail)
		if c.empty {
			testing.expect(t, !os.exists(file_path(home)), "a read created the file")
			continue
		}
		testing.expectf(t, expect_bytes(t, file_path(home)) == FIRST_BYTES, "%v: bytes", c.fail)
		if c.loose {testing.expect(t, posix.chmod(path, {.IRUSR, .IWUSR}) == .OK)}
		loaded, again := load(home, context.temp_allocator)
		testing.expect(t, again == .Ready && loaded.revision == 1)
	}
}

// What another process does to the stage after its close.
@(private = "file")
Alteration :: enum u8 {Rival, Second_Link, Loose_Mode, Shortened}

@(private = "file")
Alter :: struct {
	t:          ^testing.T, // lifetime: the running test
	home:       string, // lifetime: the temporary allocator of the running test
	alteration: Alteration,
	hits:       int,
	name:       [64]u8, // the stage name, copied out of the publisher
	rival:      string, // lifetime: the temporary allocator of the running test
}

@(private = "file")
area_path :: proc(home, name: string) -> cstring {
	return strings.clone_to_cstring(strings.concatenate({home, "/.noko/nokoapp/", name}, context.temp_allocator), context.temp_allocator)
}

@(private = "file")
alter_close :: proc(data: rawptr, fd: i32, handle: Handle) -> bool {
	a := cast(^Alter)data
	written: posix.stat_t
	sized := posix.fstat(posix.FD(fd), &written) == .OK
	closed := posix.close(posix.FD(fd)) == .OK
	if handle != .Stage || !testing.expect(a.t, sized) {return closed}
	a.hits += 1
	stage := area_path(a.home, string(cstring(&a.name[0])))
	switch a.alteration {
	case .Rival:
		bytes, err := make([]u8, int(written.st_size), context.temp_allocator)
		if !testing.expect(a.t, err == nil) {return closed}
		for &b in bytes {b = 'r'}
		a.rival = string(bytes)
		testing.expect(a.t, i32(posix.rename(stage, area_path(a.home, "moved-stage"))) == 0)
		testing.expect(a.t, os.write_entire_file(string(stage), bytes) == nil)
		testing.expect(a.t, posix.chmod(stage, {.IRUSR, .IWUSR}) == .OK)
	case .Second_Link:
		testing.expect(a.t, i32(posix.link(stage, area_path(a.home, "linked-stage"))) == 0)
	case .Loose_Mode:
		testing.expect(a.t, posix.chmod(stage, {.IRUSR, .IWUSR, .IRGRP}) == .OK)
	case .Shortened:
		short := posix.open(stage, {.RDWR, .NOFOLLOW, .CLOEXEC})
		if !testing.expect(a.t, short >= 0) {return closed}
		testing.expect(a.t, posix.ftruncate(short, posix.off_t(written.st_size - 1)) == .OK)
		testing.expect(a.t, posix.close(short) == .OK)
	}
	return closed
}

@(private = "file")
altered_stages_are_never_published :: proc(t: ^testing.T) {
	for alteration in Alteration {
		home, made := fixture(t)
		if !made {return}
		defer remove_tree(home)
		status, _ := put(home, "fake-a")
		testing.expect_value(t, status, Status.Ready)
		a := Alter{t = t, home = home, alteration = alteration}
		hook := Update_Hook {
			data = &a,
			call = proc(data: rawptr, step: Update_Step, name: cstring) {
				a := cast(^Alter)data
				if step == .Synced {copy(a.name[:len(a.name) - 1], string(name))}
			},
			host = {data = &a, close = alter_close},
		}
		model := "fake-b"
		_, got, _ := update_hooked(home, set_user, &model, hook, context.temp_allocator)
		testing.expectf(t, got == .Unsafe, "%v: %v", alteration, got)
		testing.expect_value(t, a.hits, 1)
		testing.expect_value(t, expect_bytes(t, file_path(home)), FIRST_BYTES)
		stage := string(area_path(home, string(cstring(&a.name[0]))))
		switch alteration {
		case .Rival:
			testing.expect_value(t, expect_bytes(t, stage), a.rival)
		case .Second_Link:
			named, linked: posix.stat_t
			testing.expect(t, posix.lstat(area_path(home, string(cstring(&a.name[0]))), &named) == .OK)
			testing.expect(t, posix.lstat(area_path(home, "linked-stage"), &linked) == .OK)
			testing.expect(t, same_inode(named, linked) && linked.st_nlink == 2)
		case .Loose_Mode, .Shortened:
			testing.expectf(t, !os.exists(stage), "%v: the stage was left", alteration)
		}
	}
}

@(private = "file")
Acl_Answer :: enum u8 {Absent, Present, Io_Error, No_Memory}

@(private = "file")
Acl_Script :: struct {
	target:  Handle,
	answer:  Acl_Answer,
	from:    int, // the first lookup of target that gets answer
	lookups: [Handle]int,
	frees:   int,
}

@(private = "file")
scripted_acl :: proc(data: rawptr, _: i32, handle: Handle) -> (rawptr, i32) {
	s := cast(^Acl_Script)data
	s.lookups[handle] += 1
	if handle != s.target || s.lookups[handle] < s.from {return nil, ENOENT}
	switch s.answer {
	case .Absent:
	case .Present: return data, 0
	case .Io_Error: return nil, 5
	case .No_Memory: return nil, 12
	}
	return nil, ENOENT
}

@(private = "file")
acl_host :: proc(s: ^Acl_Script) -> Host {
	return {data = s, acl = scripted_acl, acl_free = proc(data: rawptr, acl: rawptr) {
		if acl == data {(cast(^Acl_Script)data).frees += 1}
	}}
}

@(private = "file")
only_a_proven_absent_acl_is_admitted :: proc(t: ^testing.T) {
	Target :: struct {
		handle: Handle,
		from:   int,
		loaded: bool, // a load meets this lookup too
	}
	for target in ([]Target{{.Area, 1, true}, {.Input, 1, true}, {.Lock, 1, false}, {.Stage, 1, false}, {.Area, 2, false}, {.Inspect, 1, false}}) {
		for answer in Acl_Answer {
			home, made := fixture(t)
			if !made {return}
			defer remove_tree(home)
			status, _ := put(home, "fake-a")
			testing.expect_value(t, status, Status.Ready)
			absent := answer == .Absent
			frees := 1 if answer == .Present else 0

			if target.loaded {
				reading := Acl_Script{target = target.handle, answer = answer, from = target.from}
				_, got := load_hooked(home, {host = acl_host(&reading)}, context.temp_allocator)
				testing.expectf(t, got == (.Ready if absent else .Unsafe), "load %v %v: %v", target, answer, got)
				testing.expectf(t, reading.lookups[target.handle] == 1 && reading.frees == frees, "load %v %v: %v, %d frees", target, answer, reading.lookups, reading.frees)
			}

			writing := Acl_Script{target = target.handle, answer = answer, from = target.from}
			model := "fake-b"
			_, got, _ := update_hooked(home, set_user, &model, {host = acl_host(&writing)}, context.temp_allocator)
			testing.expectf(t, got == (.Ready if absent else .Unsafe), "%v %v: %v", target, answer, got)
			testing.expectf(t, writing.frees == frees, "%v %v: %d frees", target, answer, writing.frees)
			if absent {
				testing.expectf(t, writing.lookups == {.Area = 2, .Input = 1, .Lock = 3, .Stage = 1, .Inspect = 1, .Directory = 0}, "lookups %v", writing.lookups)
			} else {
				testing.expectf(t, writing.lookups[target.handle] == target.from, "%v %v: %v", target, answer, writing.lookups)
			}
			testing.expect_value(t, expect_bytes(t, file_path(home)), SECOND_BYTES if absent else FIRST_BYTES)
			left, looked := stray(home)
			testing.expectf(t, looked && !left, "%v %v: a stage was left", target, answer)
		}
	}
}

// An ACL, or a failing lookup, that the stage gets only once the area is being
// looked up again, after the writer is closed.
@(private = "file")
Late_Acl :: struct {
	answer:          Acl_Answer,
	areas:           int,
	writer_closes:   int,
	closed_at_change: bool,
	inspections:     int, // lookups of the stage after the change
	inspect_closes:  int,
	frees:           int,
}

@(private = "file")
late_acl :: proc(data: rawptr, _: i32, handle: Handle) -> (rawptr, i32) {
	s := cast(^Late_Acl)data
	#partial switch handle {
	case .Area:
		s.areas += 1
		if s.areas == 2 {s.closed_at_change = s.writer_closes == 1}
	case .Stage, .Inspect:
		if s.areas < 2 {break}
		s.inspections += 1
		switch s.answer {
		case .Absent:
		case .Present: return data, 0
		case .Io_Error: return nil, 5
		case .No_Memory: return nil, 12
		}
	}
	return nil, ENOENT
}

@(private = "file")
an_acl_gained_after_the_writer_closed_is_refused :: proc(t: ^testing.T) {
	for answer in Acl_Answer {
		home, made := fixture(t)
		if !made {return}
		defer remove_tree(home)
		status, _ := put(home, "fake-a")
		testing.expect_value(t, status, Status.Ready)
		s := Late_Acl{answer = answer}
		host := Host {
			data = &s,
			acl = late_acl,
			acl_free = proc(data: rawptr, acl: rawptr) {
				if acl == data {(cast(^Late_Acl)data).frees += 1}
			},
			close = proc(data: rawptr, fd: i32, handle: Handle) -> bool {
				s := cast(^Late_Acl)data
				if handle == .Stage {s.writer_closes += 1}
				if handle == .Inspect {s.inspect_closes += 1}
				return posix.close(posix.FD(fd)) == .OK
			},
		}
		model := "fake-b"
		_, got, _ := update_hooked(home, set_user, &model, {host = host}, context.temp_allocator)
		absent := answer == .Absent
		testing.expectf(t, got == (.Ready if absent else .Unsafe), "%v: %v", answer, got)
		testing.expectf(t, s.closed_at_change && s.writer_closes == 1, "%v: the writer was open", answer)
		testing.expectf(t, s.inspections == 1 && s.inspect_closes == 1, "%v: %d looks, %d closes", answer, s.inspections, s.inspect_closes)
		testing.expectf(t, s.frees == (1 if answer == .Present else 0), "%v: %d frees", answer, s.frees)
		testing.expect_value(t, expect_bytes(t, file_path(home)), SECOND_BYTES if absent else FIRST_BYTES)
		left, looked := stray(home)
		testing.expectf(t, looked && !left, "%v: a stage was left", answer)
	}
}

@(private = "file")
WRITES_EACH :: 8

// One writer of its own home. The test reads the outcome only after the join.
@(private = "file")
Home_Writer :: struct {
	home:  string, // lifetime: the temporary allocator of the test, which joins first
	start: ^sync.Sema, // lifetime: the frame of the test, which joins first
	ready: int, // updates that reported Ready
}

@(private = "file")
home_writer :: proc(w: ^Home_Writer) {
	sync.sema_wait(w.start)
	for _ in 0 ..< WRITES_EACH {
		status, why := put(w.home, "fake-b")
		if status == .Ready && why == .None {w.ready += 1}
	}
}

// The stage counter is shared by all homes, whose locks do not exclude each
// other. A thread sanitizer run is what shows a race on it.
@(private = "file")
writers_of_other_homes_take_their_own_names :: proc(t: ^testing.T) {
	first, made := fixture(t)
	if !made {return}
	defer remove_tree(first)
	second, made_second := fixture(t)
	if !made_second {return}
	defer remove_tree(second)

	start: sync.Sema
	writers := [2]Home_Writer{{home = first, start = &start}, {home = second, start = &start}}
	threads: [2]^thread.Thread
	started := 0
	for &w, i in writers {
		// lifetime: writers and start outlive both threads, joined below
		threads[i] = thread.create_and_start_with_poly_data(&w, home_writer)
		if threads[i] == nil {break}
		started += 1
	}
	sync.sema_post(&start, started)
	for th in threads {
		if th == nil {continue}
		thread.join(th)
		thread.destroy(th)
	}
	if !testing.expect_value(t, started, 2) {return}
	for w in writers {
		testing.expect_value(t, w.ready, WRITES_EACH)
		config, status := load(w.home, context.temp_allocator)
		testing.expect(t, status == .Ready && config.revision == WRITES_EACH && config.routes[.Codex].user == "fake-b")
		left, looked := stray(w.home)
		testing.expect(t, looked && !left, "a stage was left")
	}

	// A name that is taken costs one attempt and is left alone.
	buf: [64]u8
	taken := area_path(first, string(stage_name(&buf, sync.atomic_load(&stage_sequence) + 1)))
	if !testing.expect(t, os.write_entire_file(string(taken), transmute([]u8)string("taken")) == nil) {return}
	before := sync.atomic_load(&stage_sequence)
	status, _ := put(first, "fake-c")
	testing.expect_value(t, status, Status.Ready)
	testing.expect_value(t, sync.atomic_load(&stage_sequence), before + 2)
	testing.expect_value(t, expect_bytes(t, string(taken)), "taken")
}

@(test)
test_directory_sync_failure_is_uncertain :: proc(t: ^testing.T) {
	when FAULTS {
		home, made := fixture(t)
		if !made {return}
		defer remove_tree(home)
		status, _ := put(home, "fake-a")
		testing.expect_value(t, status, Status.Ready)
		inject_fault(.Dir_Sync)
		got, _ := put(home, "fake-b")
		testing.expect_value(t, got, Status.Uncertain)
		c, _ := load(home, context.temp_allocator)
		testing.expect_value(t, c.routes[.Codex].user, "fake-b")
	}
}

@(test)
test_a_held_lock_is_busy_and_corrupt_bytes_are_never_replaced :: proc(t: ^testing.T) {
	home, made := fixture(t)
	if !made {return}
	defer remove_tree(home)
	status, _ := put(home, "fake-a")
	testing.expect_value(t, status, Status.Ready)
	lock := strings.clone_to_cstring(strings.concatenate({home, "/.noko/nokoapp/.models.lock"}, context.temp_allocator), context.temp_allocator)
	fd := posix.open(lock, {.RDWR, .CLOEXEC})
	testing.expect(t, fd >= 0)
	testing.expect_value(t, c_flock(i32(fd), LOCK_EX_NB), i32(0))
	got, _ := put(home, "fake-b")
	testing.expect_value(t, got, Status.Busy)
	posix.close(fd)
	bad := "format=noko-models-1\nrevision=1\nextra=1\n"
	testing.expect(t, os.write_entire_file(file_path(home), transmute([]u8)bad) == nil)
	posix.chmod(strings.clone_to_cstring(file_path(home), context.temp_allocator), {.IRUSR, .IWUSR})
	_, s := load(home, context.temp_allocator)
	testing.expect_value(t, s, Status.Corrupt)
	w, _ := put(home, "fake-b")
	testing.expect_value(t, w, Status.Corrupt)
	testing.expect_value(t, expect_bytes(t, file_path(home)), bad)

	foreign_lock_files_are_refused_unchanged(t)
	a_lock_that_lost_its_name_publishes_nothing(t)
}

@(private = "file")
lock_path :: proc(home: string) -> cstring {
	return strings.clone_to_cstring(strings.concatenate({home, "/.noko/nokoapp/.models.lock"}, context.temp_allocator), context.temp_allocator)
}

// A fresh lock is private, an existing one is reused, and one that is not as
// this store creates it keeps its mode, its links and its bytes.
@(private = "file")
foreign_lock_files_are_refused_unchanged :: proc(t: ^testing.T) {
	home, made := fixture(t)
	if !made {return}
	defer remove_tree(home)
	status, _ := put(home, "fake-a")
	testing.expect_value(t, status, Status.Ready)
	lock := lock_path(home)
	first, again: posix.stat_t
	testing.expect(t, posix.lstat(lock, &first) == .OK && u32(transmute(posix._mode_t)first.st_mode) == 0o100600 && first.st_nlink == 1)
	status, _ = put(home, "fake-b")
	testing.expect_value(t, status, Status.Ready)
	testing.expect(t, posix.lstat(lock, &again) == .OK && same_inode(first, again))
	before := expect_bytes(t, file_path(home))

	sentinel_path := strings.concatenate({home, "/sentinel"}, context.temp_allocator)
	sentinel := strings.clone_to_cstring(sentinel_path, context.temp_allocator)
	if !testing.expect(t, os.write_entire_file(sentinel_path, transmute([]u8)string("sentinel bytes")) == nil) {return}
	loose := posix.mode_t{.IRUSR, .IWUSR, .IRGRP}
	testing.expect(t, posix.chmod(sentinel, loose) == .OK)
	testing.expect(t, i32(posix.unlink(lock)) == 0)
	testing.expect(t, i32(posix.link(sentinel, lock)) == 0)
	status, _ = put(home, "fake-c")
	testing.expect_value(t, status, Status.Unsafe)
	named, held: posix.stat_t
	testing.expect(t, posix.lstat(sentinel, &held) == .OK && posix.lstat(lock, &named) == .OK)
	testing.expect(t, same_inode(held, named) && held.st_nlink == 2)
	testing.expect_value(t, u32(transmute(posix._mode_t)held.st_mode), u32(0o100640))
	testing.expect_value(t, expect_bytes(t, sentinel_path), "sentinel bytes")

	// A single link with a loose mode is not repaired either.
	testing.expect(t, i32(posix.unlink(sentinel)) == 0)
	status, _ = put(home, "fake-c")
	testing.expect_value(t, status, Status.Unsafe)
	testing.expect(t, posix.lstat(lock, &named) == .OK)
	testing.expect_value(t, u32(transmute(posix._mode_t)named.st_mode), u32(0o100640))
	testing.expect_value(t, expect_bytes(t, file_path(home)), before)
}

// What an outer update saw while its lock was moved aside.
@(private = "file")
Lock_Move :: struct {
	t:       ^testing.T, // lifetime: the running test
	home:    string, // lifetime: the temporary allocator of the running test
	changes: int,
}

@(private = "file")
move_lock_aside :: proc(t: ^testing.T, home: string) {
	moved := strings.clone_to_cstring(strings.concatenate({home, "/moved-lock"}, context.temp_allocator), context.temp_allocator)
	testing.expect(t, i32(posix.rename(lock_path(home), moved)) == 0)
}

@(private = "file")
a_lock_that_lost_its_name_publishes_nothing :: proc(t: ^testing.T) {
	// Before publication: the second writer's value and revision survive.
	{
		home, made := fixture(t)
		if !made {return}
		defer remove_tree(home)
		status, _ := put(home, "fake-a")
		testing.expect_value(t, status, Status.Ready)
		s := Lock_Move{t = t, home = home}
		outer :: proc(ctx: rawptr, c: ^mc.Config) -> (mc.Config, mc.Reason) {
			s := cast(^Lock_Move)ctx
			s.changes += 1
			move_lock_aside(s.t, s.home)
			inner, _ := put(s.home, "fake-inner")
			testing.expect_value(s.t, inner, Status.Ready)
			return mc.apply_user(c, .Codex, "fake-outer")
		}
		_, got, _ := update(home, outer, &s, context.temp_allocator)
		testing.expect_value(t, got, Status.Unsafe)
		testing.expect_value(t, s.changes, 1) // the change is not tried again
		testing.expect_value(t, expect_bytes(t, file_path(home)), "format=noko-models-1\nrevision=2\nroute=codex\nuser=fake-inner\n")
		left, looked := stray(home)
		testing.expect(t, looked && !left, "the refused stage was left")
		status, _ = put(home, "fake-next")
		testing.expect_value(t, status, Status.Ready)
		testing.expect_value(t, expect_bytes(t, file_path(home)), "format=noko-models-1\nrevision=3\nroute=codex\nuser=fake-next\n")
	}
	// Between the open and the lock: nothing is read or changed.
	{
		home, made := fixture(t)
		if !made {return}
		defer remove_tree(home)
		status, _ := put(home, "fake-a")
		testing.expect_value(t, status, Status.Ready)
		s := Lock_Move{t = t, home = home}
		counted :: proc(ctx: rawptr, c: ^mc.Config) -> (mc.Config, mc.Reason) {
			(cast(^Lock_Move)ctx).changes += 1
			return mc.apply_user(c, .Codex, "fake-outer")
		}
		hook := Update_Hook{data = &s, call = proc(data: rawptr, step: Update_Step, _: cstring) {
			if step != .Lock_Opened {return}
			s := cast(^Lock_Move)data
			move_lock_aside(s.t, s.home)
		}}
		_, got, _ := update_hooked(home, counted, &s, hook, context.temp_allocator)
		testing.expect_value(t, got, Status.Unsafe)
		testing.expect_value(t, s.changes, 0)
		testing.expect_value(t, expect_bytes(t, file_path(home)), "format=noko-models-1\nrevision=1\nroute=codex\nuser=fake-a\n")
	}
}

@(test)
test_a_user_set_between_fetch_and_commit_is_kept :: proc(t: ^testing.T) {
	home, made := fixture(t)
	if !made {return}
	defer remove_tree(home)
	// The fetch happened; before the commit the user sets a default.
	listing := mc.Listing{source = .Codex_App_Server, at = 1, declared = "fake-d", models = {"fake-d"}}
	status, _ := put(home, "fake-user")
	testing.expect_value(t, status, Status.Ready)
	commit :: proc(ctx: rawptr, c: ^mc.Config) -> (mc.Config, mc.Reason) {
		return mc.apply_listing(c, .Codex, (^mc.Listing)(ctx)^)
	}
	next, got, why := update(home, commit, &listing, context.temp_allocator)
	testing.expect(t, got == .Ready && why == .None && next.revision == 2)
	c, _ := load(home, context.temp_allocator)
	testing.expect(t, c.routes[.Codex].user == "fake-user" && c.routes[.Codex].fetched == "fake-d")

	// A refused change publishes nothing, even when it returns a changed config.
	before := expect_bytes(t, file_path(home))
	testing.expect(t, before != "")
	refuse :: proc(ctx: rawptr, c: ^mc.Config) -> (mc.Config, mc.Reason) {
		next, _ := mc.apply_user(c, .Codex, "fake-refused")
		return next, .Exhausted
	}
	_, got, why = update(home, refuse, nil, context.temp_allocator)
	testing.expect(t, got == .Refused && why == .Exhausted)
	testing.expect_value(t, expect_bytes(t, file_path(home)), before)
}
