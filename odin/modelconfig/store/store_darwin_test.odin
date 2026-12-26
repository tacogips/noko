#+build darwin
#+test
package modelconfig_store

import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import mc ".."

@(private)
fixture :: proc(t: ^testing.T) -> string {
	tmp := os.get_env("TMPDIR", context.temp_allocator)
	if tmp == "" {tmp = "/tmp"}
	tmpl := strings.concatenate({strings.trim_right(tmp, "/"), "/noko-models.XXXXXX"}, context.temp_allocator)
	buf: [1024]u8
	copy(buf[:], tmpl)
	made := posix.mkdtemp(raw_data(buf[:]))
	testing.expect(t, made != nil)
	out: [4096]u8
	real := posix.realpath(made, raw_data(out[:]))
	testing.expect(t, real != nil)
	return strings.clone(string(real), context.temp_allocator)
}

@(private)
remove_tree :: proc(home: string) {
	_ = os.remove_all(home)
}

@(private)
file_path :: proc(home: string) -> string {
	return strings.concatenate({home, "/.noko/nokoapp/models.conf"}, context.temp_allocator)
}

@(private)
bytes_of :: proc(path: string) -> string {
	data, err := os.read_entire_file(path, context.temp_allocator)
	return "" if err != nil else string(data)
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

@(private)
stray :: proc(home: string) -> bool {
	dir, err := os.open(strings.concatenate({home, "/.noko/nokoapp"}, context.temp_allocator))
	if err != nil {return false}
	defer os.close(dir)
	list, _ := os.read_dir(dir, -1, context.temp_allocator)
	for f in list {
		if strings.has_prefix(f.name, STAGE_PREFIX) && f.name != LOCK_NAME {
			return true
		}
	}
	return false
}

@(test)
test_absent_reads_create_nothing :: proc(t: ^testing.T) {
	home := fixture(t)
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
	home := fixture(t)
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
	testing.expect_value(t, bytes_of(file_path(home)), "format=noko-models-1\nrevision=1\nroute=codex\nuser=fake-a\n")

	replaced_reads_are_complete_or_busy(t)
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
		copied := bytes_of(file_path(s.home))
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
		home := fixture(t)
		defer remove_tree(home)
		status, _ := put(home, "fake-a")
		testing.expect_value(t, status, Status.Ready)
		s := Swapper{t = t, home = home, swap = swap}
		config, got := load_hooked(home, {&s, swap_opened}, context.temp_allocator)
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
	when FAULTS {
		home := fixture(t)
		defer remove_tree(home)
		status, _ := put(home, "fake-a")
		testing.expect_value(t, status, Status.Ready)
		before := bytes_of(file_path(home))
		for f in ([]Fault{.Create, .Write, .File_Sync, .Rename}) {
			inject_fault(f)
			got, _ := put(home, "fake-b")
			testing.expectf(t, got == .IO, "%v: %v", f, got)
			testing.expectf(t, bytes_of(file_path(home)) == before, "%v changed bytes", f)
			testing.expectf(t, !stray(home), "%v left a stage", f)
		}
		// A refused change keeps them too.
		got, why := put(home, "bad model")
		testing.expect(t, got == .Refused && why == .Bad_Model && bytes_of(file_path(home)) == before)
	}
}

@(test)
test_directory_sync_failure_is_uncertain :: proc(t: ^testing.T) {
	when FAULTS {
		home := fixture(t)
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
	home := fixture(t)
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
	testing.expect_value(t, bytes_of(file_path(home)), bad)
}

@(test)
test_a_user_set_between_fetch_and_commit_is_kept :: proc(t: ^testing.T) {
	home := fixture(t)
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
	before := bytes_of(file_path(home))
	refuse :: proc(ctx: rawptr, c: ^mc.Config) -> (mc.Config, mc.Reason) {
		next, _ := mc.apply_user(c, .Codex, "fake-refused")
		return next, .Exhausted
	}
	_, got, why = update(home, refuse, nil, context.temp_allocator)
	testing.expect(t, got == .Refused && why == .Exhausted)
	testing.expect_value(t, bytes_of(file_path(home)), before)
}
