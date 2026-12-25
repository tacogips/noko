#+test
#+build darwin
package approot

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

// A private canonical directory below TMPDIR.
@(private = "file")
fixture :: proc(t: ^testing.T, label: string) -> string {
	base := os.get_env("TMPDIR", context.temp_allocator)
	if base == "" {base = "."}
	resolved: [4096]u8
	real := posix.realpath(strings.clone_to_cstring(base, context.temp_allocator), raw_data(resolved[:]))
	testing.expect(t, real != nil)
	dir := fmt.tprintf("%s/approot-%s-%d", string(real), label, posix.getpid())
	testing.expect(t, posix.mkdir(strings.clone_to_cstring(dir, context.temp_allocator), transmute(posix.mode_t)u16(0o700)) == .OK)
	return dir
}

@(private = "file")
mode_of :: proc(path: string) -> (u32, bool) {
	st: posix.stat_t
	if posix.lstat(strings.clone_to_cstring(path, context.temp_allocator), &st) != .OK {return 0, false}
	return u32(transmute(posix._mode_t)st.st_mode), true
}

@(private = "file")
remove_dir :: proc(path: string) {
	posix.rmdir(strings.clone_to_cstring(path, context.temp_allocator))
}

@(private = "file")
remove_tree :: proc(home: string) {
	for leaf in ([]string{"/.noko/nokoapp/profiles", "/.noko/nokoapp/memory", "/.noko/nokoapp", "/.noko", ""}) {
		remove_dir(strings.concatenate({home, leaf}, context.temp_allocator))
	}
}

@(test)
walk_reads_create_nothing :: proc(t: ^testing.T) {
	home := fixture(t, "read")
	defer free_all(context.temp_allocator)
	defer remove_tree(home)
	for area in Area {
		testing.expect_value(t, admit(home, area, false), Status.Absent)
	}
	_, present := mode_of(strings.concatenate({home, "/.noko"}, context.temp_allocator))
	testing.expect(t, !present)
	// An empty directory can be removed.
	testing.expect(t, posix.rmdir(strings.clone_to_cstring(home, context.temp_allocator)) == .OK)
	testing.expect_value(t, admit("", .App, false), Status.No_Home)
	testing.expect_value(t, admit("relative", .App, false), Status.Unsafe)
}

@(test)
walk_creates_private_directories_once :: proc(t: ^testing.T) {
	home := fixture(t, "create")
	defer free_all(context.temp_allocator)
	defer remove_tree(home)
	paths := []string{"/.noko", "/.noko/nokoapp", "/.noko/nokoapp/profiles", "/.noko/nokoapp/memory"}
	{
		previous := posix.umask(transmute(posix.mode_t)u16(0o777))
		defer posix.umask(previous)
		testing.expect_value(t, admit(home, .Profiles, true), Status.Ready)
		testing.expect_value(t, admit(home, .Memory, true), Status.Ready)
	}
	for leaf in paths {
		mode, present := mode_of(strings.concatenate({home, leaf}, context.temp_allocator))
		testing.expectf(t, present && mode == 0o040700, "%s %o", leaf, mode)
	}
	fd, status := open(home, .Profiles, true)
	testing.expect_value(t, status, Status.Ready)
	testing.expect(t, fd >= 0)
	posix.close(posix.FD(fd))

	app := strings.concatenate({home, "/.noko/nokoapp"}, context.temp_allocator)
	capp := strings.clone_to_cstring(app, context.temp_allocator)
	testing.expect(t, posix.chmod(capp, transmute(posix.mode_t)u16(0o755)) == .OK)
	for create in ([]bool{false, true}) {
		refused, why := open(home, .Profiles, create)
		testing.expect_value(t, why, Status.Unsafe)
		testing.expect_value(t, refused, i32(-1))
	}
	mode, _ := mode_of(app)
	testing.expect_value(t, mode, u32(0o040755))
	testing.expect(t, posix.chmod(capp, transmute(posix.mode_t)u16(0o700)) == .OK)
}
