#+test
#+build darwin
package connector_googledocs

// The real upload reader against a descriptor that reports other bytes than the
// size of the file: short reads, EINTR, an early end and growth.

import "base:runtime"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

// Each step is one read: a byte count, 0 for the end, or -1 for EINTR.
@(private = "file")
Script :: struct {
	steps: []int,
	at:    int,
	given: int,
}

@(private = "file")
scripted :: proc(data: rawptr, fd: i32, buffer: []u8) -> int {
	s := (^Script)(data)
	if s.at >= len(s.steps) {return 0}
	step := s.steps[s.at]
	s.at += 1
	if step < 0 {
		posix.errno(.EINTR)
		return -1
	}
	bytes := "abcdefgh"
	n := copy(buffer, bytes[s.given:s.given + min(step, len(buffer))])
	s.given += n
	return n
}

// The entries of the fixture, all inside one new directory. Only what was
// confirmed to be created is removed.
@(private = "file")
Fixture :: struct {
	dir, path, empty, link:           string,
	made_path, made_empty, made_link: bool,
	operations:                       int, // on the file system
}

@(private = "file")
Make_Dir :: proc() -> (string, os.Error)

@(private = "file")
temp_dir :: proc() -> (string, os.Error) {
	return os.make_directory_temp("", "gdocs-read-*", context.temp_allocator)
}

// Stops at the first failure. No path is joined to a directory that is not there.
@(private = "file")
fixture_open :: proc(f: ^Fixture, make_dir: Make_Dir) -> bool {
	dir, derr := make_dir()
	if derr != nil || len(dir) == 0 {return false}
	f.dir = dir
	err: runtime.Allocator_Error
	if f.path, err = strings.concatenate({dir, "/four"}, context.temp_allocator); err != nil {return false}
	if f.empty, err = strings.concatenate({dir, "/empty"}, context.temp_allocator); err != nil {return false}
	if f.link, err = strings.concatenate({dir, "/link"}, context.temp_allocator); err != nil {return false}
	f.operations += 1
	if os.write_entire_file(f.path, "abcd") != nil {return false}
	f.made_path = true
	f.operations += 1
	if os.write_entire_file(f.empty, "") != nil {return false}
	f.made_empty = true
	f.operations += 1
	if os.symlink(f.path, f.link) != nil {return false}
	f.made_link = true
	return true
}

@(private = "file")
fixture_close :: proc(f: ^Fixture) {
	if f.made_link {
		f.operations += 1
		os.remove(f.link)
	}
	if f.made_path {
		f.operations += 1
		os.remove(f.path)
	}
	if f.made_empty {
		f.operations += 1
		os.remove(f.empty)
	}
	if len(f.dir) > 0 {
		f.operations += 1
		os.remove(f.dir)
	}
}

// A directory that fails or has no name leads to no file operation.
@(private = "file")
check_failed_setups :: proc(t: ^testing.T) {
	makers := [?]Make_Dir {
		proc() -> (string, os.Error) {return "", os.General_Error.Not_Exist},
		proc() -> (string, os.Error) {return "", nil},
	}
	for maker in makers {
		f: Fixture
		testing.expect(t, !fixture_open(&f, maker))
		fixture_close(&f)
		testing.expect(t, f.operations == 0 && f.path == "" && f.empty == "" && f.link == "")
	}
}

@(test)
an_early_end_is_not_a_whole_upload :: proc(t: ^testing.T) {
	check_failed_setups(t)
	f: Fixture
	defer fixture_close(&f)
	if !testing.expect(t, fixture_open(&f, temp_dir), "cannot create the fixture") {return}
	path, empty, link := f.path, f.empty, f.link
	cases := [?]struct {
		steps: []int,
		limit: u64,
		st:    Status,
	} {
		{{1, 0}, 100, .Invalid_Argument}, // the file shrank after its size was read
		{{-1, 1, 3, 0}, 100, .Ok}, // EINTR and short reads
		{{4, 1}, 100, .Invalid_Argument}, // the file grew
		{{4, 1}, 4, .Input_Too_Large}, // it grew past the limit
	}
	for c in cases {
		script := Script{steps = c.steps}
		data, st := read_input(path, c.limit, context.temp_allocator, {scripted, &script})
		testing.expectf(t, st == c.st, "%v: %v", c.steps, st)
		testing.expect_value(t, string(data), "abcd" if c.st == .Ok else "")
		testing.expect_value(t, script.at, len(c.steps))
	}
	data, st := read_input(empty, 100, context.temp_allocator)
	testing.expect(t, st == .Ok && len(data) == 0)
	_, st = read_input(link, 100, context.temp_allocator)
	testing.expect_value(t, st, Status.Invalid_Argument)
}
