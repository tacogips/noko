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

// Closes for real and reports an error for the close numbered fail_at.
@(private = "file")
Close_Fault :: struct {
	fail_at, closes, broken: int, // broken counts closes of a closed descriptor
}

@(private = "file")
fault_release :: proc(data: rawptr, fd: posix.FD) -> bool {
	f := (^Close_Fault)(data)
	f.closes += 1
	real := posix.close(fd) == .OK
	if !real {f.broken += 1}
	return real && f.closes != f.fail_at
}

@(private = "file")
refused_close :: proc(t: ^testing.T, home: string, area: Area, create: bool, fail_at, closes: int) {
	fault := Close_Fault{fail_at = fail_at}
	release_seam = {&fault, fault_release}
	defer release_seam = {}
	testing.expect_value(t, admit(home, area, create), Status.IO)
	testing.expect_value(t, fault.closes, closes)
	testing.expect_value(t, fault.broken, 0)
}

@(test)
walk_reads_create_nothing :: proc(t: ^testing.T) {
	home := fixture(t, "read")
	defer free_all(context.temp_allocator)
	defer remove_tree(home)
	for area in Area {
		testing.expect_value(t, admit(home, area, false), Status.Absent)
	}
	// The one parent of an absent area is HOME.
	refused_close(t, home, .App, false, 1, 1)
	{
		fault := Close_Fault{fail_at = 1}
		release_seam = {&fault, fault_release}
		defer release_seam = {}
		fd, status, why := open_explained(home, .App, false)
		testing.expect_value(t, status, Status.IO)
		testing.expect_value(t, fd, i32(-1))
		testing.expect_value(t, why, Refusal{"HOME", .Release})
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

	// Three parents and the folder itself. A failed parent also releases the
	// child that was already open.
	for fail_at in 1 ..= 3 {
		refused_close(t, home, .Profiles, false, fail_at, fail_at + 1)
	}
	refused_close(t, home, .Profiles, false, 4, 4)
	refused_close(t, home, .Profiles, true, 2, 3)
	testing.expect_value(t, admit(home, .Profiles, false), Status.Ready)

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

@(private = "file")
remove_new_tree :: proc(home: string) {
	for leaf in ([]string{"/.noko/nokoapp/catalog/config", "/.noko/nokoapp/catalog/store", "/.noko/nokoapp/catalog",
		             "/.noko/nokoapp/runs", "/.noko/nokoapp", "/.noko", ""}) {
		remove_dir(strings.concatenate({home, leaf}, context.temp_allocator))
	}
}

@(test)
catalog_and_run_areas_are_created_private :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	for mask in ([]u16{0o777, 0}) {
		home := fixture(t, "areas")
		{
			previous := posix.umask(transmute(posix.mode_t)mask)
			defer posix.umask(previous)
			testing.expect_value(t, admit(home, .Catalog_Config, true), Status.Ready)
			testing.expect_value(t, admit(home, .Catalog_Store, true), Status.Ready)
			testing.expect_value(t, admit(home, .Runs, true), Status.Ready)
		}
		for leaf in ([]string{"/.noko", "/.noko/nokoapp", "/.noko/nokoapp/catalog", "/.noko/nokoapp/catalog/config",
			             "/.noko/nokoapp/catalog/store", "/.noko/nokoapp/runs"}) {
			mode, present := mode_of(strings.concatenate({home, leaf}, context.temp_allocator))
			testing.expectf(t, present && mode == 0o040700, "mask %o %s %o", mask, leaf, mode)
		}
		remove_new_tree(home)
	}
}

@(test)
refusals_name_the_folder_and_the_cause :: proc(t: ^testing.T) {
	home := fixture(t, "why")
	defer free_all(context.temp_allocator)
	defer remove_new_tree(home)
	cpath :: proc(home, leaf: string) -> cstring {
		return strings.clone_to_cstring(strings.concatenate({home, leaf}, context.temp_allocator), context.temp_allocator)
	}
	check :: proc(t: ^testing.T, home: string, part: string, cause: Cause, loc := #caller_location) {
		fd, status, why := open_explained(home, .Catalog_Store, true)
		testing.expect_value(t, status, Status.Unsafe, loc = loc)
		testing.expect_value(t, fd, i32(-1), loc = loc)
		testing.expect_value(t, why.part, part, loc = loc)
		testing.expect_value(t, why.cause, cause, loc = loc)
	}
	_, ready, zero := open_explained(home, .Runs, false)
	testing.expect_value(t, ready, Status.Absent)
	testing.expect_value(t, zero, Refusal{})
	_, no_home, none := open_explained("", .Runs, true)
	testing.expect_value(t, no_home, Status.No_Home)
	testing.expect_value(t, none, Refusal{})

	check(t, "relative", "HOME", .Spelling)
	check(t, strings.concatenate({home, "/absent"}, context.temp_allocator), "HOME", .Open)

	testing.expect(t, posix.chmod(cpath(home, ""), transmute(posix.mode_t)u16(0o770)) == .OK)
	check(t, home, "HOME", .Mode)
	testing.expect(t, posix.chmod(cpath(home, ""), transmute(posix.mode_t)u16(0o700)) == .OK)

	fd := posix.open(cpath(home, "/.noko"), {.CREAT, .WRONLY}, {.IRUSR, .IWUSR})
	testing.expect(t, fd >= 0)
	posix.close(fd)
	check(t, home, ".noko", .Not_Directory)
	testing.expect(t, posix.unlink(cpath(home, "/.noko")) == .OK)

	testing.expect(t, posix.symlink(cpath(home, ""), cpath(home, "/.noko")) == .OK)
	check(t, home, ".noko", .Not_Directory)
	testing.expect(t, posix.unlink(cpath(home, "/.noko")) == .OK)

	testing.expect(t, posix.mkdir(cpath(home, "/.noko"), transmute(posix.mode_t)u16(0o700)) == .OK)
	testing.expect(t, posix.chmod(cpath(home, "/.noko"), transmute(posix.mode_t)u16(0o755)) == .OK)
	check(t, home, ".noko", .Mode)
	// A mode that forbids opening is still reported as a mode problem.
	testing.expect(t, posix.chmod(cpath(home, "/.noko"), transmute(posix.mode_t)u16(0o000)) == .OK)
	check(t, home, ".noko", .Mode)
	testing.expect(t, posix.chmod(cpath(home, "/.noko"), transmute(posix.mode_t)u16(0o700)) == .OK)

	testing.expect_value(t, cause_text(.Mode), "must be private (mode 0700)")
	testing.expect_value(t, cause_text(.Not_Directory), "is a link or is not a folder")
	testing.expect_value(t, refusal_of({mode = 0o040755, uid = 0, euid = 501}, true), Cause.Owner)
}
