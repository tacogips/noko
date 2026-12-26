#+test
package main

import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "../../packaging"

// The directory tests/cli_package/fixtures.py built. The task builds it first.
FIXTURES :: #config(RELEASE_FIXTURES, "")

@(test)
arguments :: proc(t: ^testing.T) {
	args, _, ok := parse_args({"archive", "--version", "0.1.0", "--unit", "noko", "--out-dir", "o", "--bin-dir", "b", "--catalog", "c"})
	testing.expect(t, ok, "a full archive command is refused")
	testing.expect_value(t, args.command, Command.Archive)
	testing.expect_value(t, args.values[.Catalog], "c")
	testing.expect_value(t, args.values[.Unit], "noko")
	testing.expect_value(t, args.values[.Version], "0.1.0")
	testing.expect_value(t, args.values[.Bin_Dir], "b")
	testing.expect_value(t, args.values[.Out_Dir], "o")

	formula, _, formula_ok := parse_args({"formula", "--pinned", "--catalog", "c", "--formula", "noko", "--version", "1.0.0", "--dist", "d", "--out-dir", "o"})
	testing.expect(t, formula_ok && formula.pinned, "a pinned formula command is refused")

	Row :: struct {
		argv:    []string,
		subject: string,
	}
	for row, i in ([]Row{
		{{}, "command"},
		{{"publish"}, "publish"},
		{{"check"}, "--catalog"},
		{{"check", "--catalog"}, "--catalog"},
		{{"check", "--catalog", "a", "--catalog", "b"}, "--catalog"},
		{{"check", "--catalog", "--unit"}, "--catalog"},
		{{"check", "--catalog", ""}, "--catalog"},
		{{"check", "--catalog=a"}, "--catalog=a"},
		{{"check", "--catalog", "a", "--unit", "noko"}, "--unit"},
		{{"check", "--catalog", "a", "extra"}, "extra"},
		{{"check", "--catalog", "a", "--pinned"}, "--pinned"},
		{{"archive", "--catalog", "c", "--unit", "noko", "--version", "1.0.0", "--out-dir", "o"}, "--bin-dir"},
		{{"formula", "--pinned", "--pinned"}, "--pinned"},
	}) {
		_, subject, accepted := parse_args(row.argv)
		testing.expectf(t, !accepted && subject == row.subject, "row %d: accepted=%v subject=%q", i, accepted, subject)
	}
}

// A new private directory under TMPDIR, removed by the caller.
@(private = "file")
private_directory :: proc(t: ^testing.T, a: mem.Allocator) -> string {
	dir, err := os.make_directory_temp("", "noko-release-test.*", a)
	testing.expectf(t, err == nil, "temporary directory: %v", err)
	return err == nil ? dir : ""
}

@(private = "file")
text_of :: proc(dir, name: string, a: mem.Allocator) -> string {
	path := strings.concatenate({dir, "/", name}, a) or_else ""
	data, err := os.read_entire_file(path, a)
	return err == nil ? string(data) : ""
}

// How the fixture helpers touch the disk, so that a test can record what they
// attempt. A nil procedure means the real one.
@(private = "file")
Disk :: struct {
	data:           rawptr,
	make_directory: proc(data: rawptr, path: string) -> bool,
	create:         proc(data: rawptr, path: string, content: []u8) -> bool,
	rename:         proc(data: rawptr, from, to: string) -> bool,
	remove:         proc(data: rawptr, path: string) -> bool,
	load:           proc(data: rawptr, path: string) -> ([]u8, bool),
	identify:       proc(data: rawptr, path: string) -> ([2]u128, bool), // device and inode
	list:           proc(data: rawptr, path: string) -> (int, bool), // how many entries
}

@(private = "file")
disk_make_directory :: proc(disk: Disk, path: string, permissions := os.Permissions{.Read_User, .Write_User, .Execute_User}) -> bool {
	if disk.make_directory != nil {return disk.make_directory(disk.data, path)}
	return os.make_directory(path, permissions) == nil
}

@(private = "file")
disk_create :: proc(disk: Disk, path: string, content: []u8) -> bool {
	if disk.create != nil {return disk.create(disk.data, path, content)}
	return write_new(path, content, {.Read_User, .Write_User, .Execute_User})
}

@(private = "file")
disk_rename :: proc(disk: Disk, from, to: string) -> bool {
	if disk.rename != nil {return disk.rename(disk.data, from, to)}
	return os.rename(from, to) == nil
}

@(private = "file")
disk_remove :: proc(disk: Disk, path: string) -> bool {
	if disk.remove != nil {return disk.remove(disk.data, path)}
	return os.remove(path) == nil
}

@(private = "file")
disk_load :: proc(disk: Disk, path: string, a: mem.Allocator) -> ([]u8, bool) {
	if disk.load != nil {return disk.load(disk.data, path)}
	data, err := os.read_entire_file(path, a)
	return data, err == nil
}

@(private = "file")
disk_identify :: proc(disk: Disk, path: string, a: mem.Allocator) -> ([2]u128, bool) {
	if disk.identify != nil {return disk.identify(disk.data, path)}
	info, err := os.lstat(path, a)
	if err != nil {return {}, false}
	return {u128(info.device), u128(info.inode)}, true
}

@(private = "file")
disk_list :: proc(disk: Disk, path: string, a: mem.Allocator) -> (int, bool) {
	if disk.list != nil {return disk.list(disk.data, path)}
	entries, err := os.read_all_directory_by_path(path, a)
	return len(entries), err == nil
}

// A file of another writer at path, which is free, through disk.
@(private = "file")
disk_rival :: proc(disk: Disk, path, text: string, a: mem.Allocator) -> ([2]u128, bool) {
	if path == "" || !disk_create(disk, path, transmute([]u8)text) {return {}, false}
	id, found := disk_identify(disk, path, a)
	return id, found && id != {}
}

// parent/name, refused when either part is empty or the join fails, so that no
// helper ever works on a path at the filesystem root.
@(private = "file")
child_path :: proc(parent, name: string, a: mem.Allocator) -> (string, bool) {
	if parent == "" || name == "" {return "", false}
	path, err := strings.concatenate({parent, "/", name}, a)
	return path, err == nil && len(path) == len(parent) + 1 + len(name)
}

// A new directory only this user can use. Nothing is attempted after a failure.
@(private = "file")
private_child :: proc(parent, name: string, a: mem.Allocator, disk := Disk{}) -> (string, bool) {
	path, joined := child_path(parent, name, a)
	if !joined {return "", false}
	if !disk_make_directory(disk, path) {return "", false}
	return path, true
}

// The names in `dir`, which shows that no temporary file is left. -1 for a path
// that was lost.
@(private = "file")
count_entries :: proc(t: ^testing.T, dir: string, a: mem.Allocator) -> int {
	if dir == "" {return -1}
	entries, err := os.read_all_directory_by_path(dir, a)
	testing.expectf(t, err == nil, "list: %v", err)
	return len(entries)
}

@(test)
publish_new_and_same :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	dir := private_directory(t, a)
	if dir == "" {
		return
	}
	defer os.remove_all(dir)
	first := transmute([]u8)string("first bytes")
	outcome, fault := publish(dir, "f", first, false, a)
	testing.expect_value(t, fault, Fault.None)
	testing.expect_value(t, outcome, Outcome.Written)
	again, again_fault := publish(dir, "f", first, false, a)
	testing.expect_value(t, again_fault, Fault.None)
	testing.expect_value(t, again, Outcome.Unchanged)
	testing.expect_value(t, text_of(dir, "f", a), "first bytes")
	testing.expect_value(t, count_entries(t, dir, a), 1)
	fixture_helpers_stop_at_the_first_failure(t, dir, a)
}

// Records every step the fixture helpers attempt and refuses the chosen one.
@(private = "file")
Recorded :: struct {
	prefix:  string,
	steps:   int,
	refuse:  int, // 1-based step, 0 none
	outside: int, // changes of a path not below prefix
	content: []u8, // what a read returns
}

@(private = "file")
record :: proc(data: rawptr, changed: ..string) -> bool {
	r := (^Recorded)(data)
	r.steps += 1
	for path in changed {
		if !strings.has_prefix(path, r.prefix) {r.outside += 1}
	}
	return r.steps != r.refuse
}

@(private = "file")
is_fixture_source :: proc(path: string) -> bool {
	if len(path) <= len(FIXTURES) || path[:len(FIXTURES)] != FIXTURES || path[len(FIXTURES)] != '/' {return false}
	// Without a fixture directory only the named variant counts.
	return FIXTURES != "" || strings.has_prefix(path, "/0.1.0/")
}

@(private = "file")
recording_disk :: proc(r: ^Recorded) -> Disk {
	return {
		data = r,
		make_directory = proc(data: rawptr, path: string) -> bool {return record(data, path)},
		create = proc(data: rawptr, path: string, content: []u8) -> bool {return record(data, path)},
		rename = proc(data: rawptr, from, to: string) -> bool {return record(data, from, to)},
		remove = proc(data: rawptr, path: string) -> bool {return record(data, path)},
		// Reading a source fixture changes nothing and lies outside the private
		// tree. Every other read is checked like a change.
		load = proc(data: rawptr, path: string) -> ([]u8, bool) {
			if is_fixture_source(path) {return nil, record(data)}
			return (^Recorded)(data).content, record(data, path)
		},
		list = proc(data: rawptr, path: string) -> (int, bool) {return 1, record(data, path)},
		identify = proc(data: rawptr, path: string) -> ([2]u128, bool) {return {1, 1}, record(data, path)},
	}
}

@(private = "file")
refuse_join :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	#partial switch mode {
	case .Free, .Free_All: return nil, nil
	}
	return nil, .Out_Of_Memory
}

// Refuses the refuse-th allocation and passes every other one on.
@(private = "file")
Nth :: struct {
	backing:      mem.Allocator,
	seen, refuse: int,
}

@(private = "file")
nth_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	self := (^Nth)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		self.seen += 1
		if self.seen == self.refuse {return nil, .Out_Of_Memory}
	}
	return self.backing.procedure(self.backing.data, mode, size, alignment, old, old_size, loc)
}

@(private = "file")
fixture_helpers_stop_at_the_first_failure :: proc(t: ^testing.T, dir: string, a: mem.Allocator) {
	r := Recorded{prefix = strings.concatenate({dir, "/"}, a) or_else "?"}
	disk := recording_disk(&r)
	starved := mem.Allocator{refuse_join, nil}

	// A refused join and an empty parent attempt nothing.
	_, joined := private_child(dir, "child", starved, disk)
	testing.expect(t, !joined && !place_programs(dir, "0.1.0", starved, disk))
	_, rooted := private_child("", "child", a, disk)
	testing.expect(t, !rooted && !place_programs("", "0.1.0", a, disk))
	testing.expect_value(t, r.steps, 0)

	// A refused directory yields no path, and placing into it places nothing.
	r.refuse = 1
	path, made := private_child(dir, "child", a, disk)
	testing.expect(t, !made && path == "")
	testing.expect(t, !place_programs(path, "0.1.0", a, disk))
	testing.expect(t, r.steps == 1 && r.outside == 0)

	stage, staged := child_path(dir, "stage", a)
	if !testing.expect(t, staged) {return}
	Substitution :: struct {
		name: string,
		run:  proc(x: ^Interference, stage: string) -> bool,
	}
	for item in ([]Substitution{{"take the stage name", take_stage_name}, {"replace a member", replace_member}, {"add a child", add_child}}) {
		healthy := Recorded{prefix = r.prefix}
		x := Interference{t = t, a = a, disk = recording_disk(&healthy)}
		testing.expectf(t, item.run(&x, stage), "%s: healthy", item.name)
		testing.expectf(t, healthy.steps > 0 && healthy.outside == 0, "%s: healthy steps", item.name)

		// Each step refused in turn is the last one attempted.
		for step in 1 ..= healthy.steps {
			refused := Recorded{prefix = r.prefix, refuse = step}
			y := Interference{t = t, a = a, disk = recording_disk(&refused)}
			testing.expectf(t, !item.run(&y, stage), "%s: step %d ignored", item.name, step)
			testing.expectf(t, refused.steps == step && refused.outside == 0 && y.kept == "", "%s: step %d, %d attempted", item.name, step, refused.steps)
		}

		// Each clone and join refused in turn: nothing outside, nothing further.
		for ordinal in 1 ..< 100 {
			starving := Recorded{prefix = r.prefix}
			nth := Nth{backing = a, refuse = ordinal}
			z := Interference{t = t, a = mem.Allocator{nth_proc, &nth}, disk = recording_disk(&starving)}
			done := item.run(&z, stage)
			if nth.seen < ordinal {
				testing.expectf(t, done && ordinal > 1, "%s: no allocation was refused", item.name)
				break
			}
			testing.expectf(t, !done && z.kept == "" && starving.outside == 0 && starving.steps < healthy.steps, "%s: allocation %d", item.name, ordinal)
			// The first allocation holds the stage: nothing may follow its loss.
			if ordinal == 1 {
				testing.expectf(t, starving.steps == 0, "%s: acted without the stage", item.name)
			}
		}
	}
}

@(test)
publish_never_replaces :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	dir := private_directory(t, a)
	if dir == "" {
		return
	}
	defer os.remove_all(dir)
	_, fault := publish(dir, "f", transmute([]u8)string("old"), false, a)
	testing.expect_value(t, fault, Fault.None)
	// Longer, shorter and equally long bytes are all refused.
	for other in ([]string{"other bytes", "ol", "new"}) {
		_, other_fault := publish(dir, "f", transmute([]u8)other, false, a)
		testing.expectf(t, other_fault == .Exists, "%q: got %v", other, other_fault)
		testing.expect_value(t, text_of(dir, "f", a), "old")
	}
	testing.expect_value(t, count_entries(t, dir, a), 1)
	publish_requires_an_exact_match(t, a)
	publish_removes_only_its_own_temporary(t, a)
	redirect_fixture_stops_on_a_lost_path(t, a)
	contents_fixture_stops_on_a_lost_path(t, a)
	for replace in ([]bool{false, true}) {
		publish_stays_in_held_directories(t, replace, a)
	}
	publish_removes_only_its_own_directory(t, a)
}

// What another writer does while the existing file is compared.
@(private = "file")
Compare_Fault :: struct {
	grow, exchange:          bool,
	looked, sized, injected: int,
	content:                 []u8, // what the exchanged-in file holds
}

// Appends one byte through a second descriptor, so the reader's offset stays.
@(private = "file")
append_byte :: proc(dir: posix.FD, name: cstring) -> bool {
	fd := posix.openat(dir, name, {.WRONLY, .APPEND, .NOFOLLOW, .CLOEXEC})
	if fd < 0 {return false}
	suffix := [1]u8{'+'}
	written := posix.write(fd, raw_data(suffix[:]), 1) == 1
	return posix.close(fd) == .OK && written
}

// Keeps the file as `kept` and puts another regular file with the same bytes at
// its name.
@(private = "file")
exchange_file :: proc(dir: posix.FD, name: cstring, content: []u8) -> bool {
	if posix.renameat(dir, name, dir, "kept") != .OK {return false}
	fd := posix.openat(dir, name, {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
	if fd < 0 {return false}
	written := posix.write(fd, raw_data(content), uint(len(content))) == len(content)
	return posix.close(fd) == .OK && written
}

@(private = "file")
compare_hook :: proc(f: ^Compare_Fault) -> Write_Hook {
	return {compare = {
		data = f,
		looked = proc(data: rawptr, dir: posix.FD, name: cstring) {
			f := (^Compare_Fault)(data)
			f.looked += 1
			if f.exchange && exchange_file(dir, name, f.content) {f.injected += 1}
		},
		sized = proc(data: rawptr, dir: posix.FD, name: cstring) {
			f := (^Compare_Fault)(data)
			f.sized += 1
			if f.grow && append_byte(dir, name) {f.injected += 1}
		},
	}}
}

// An existing file is unchanged only when it is a regular file that was not
// exchanged and holds exactly the bytes up to its end.
@(private = "file")
publish_requires_an_exact_match :: proc(t: ^testing.T, a: mem.Allocator) {
	full, make_error := make([]u8, 32 * 1024, a)
	if !testing.expect(t, make_error == nil) {return}
	for &b, i in full {b = u8(i)}
	for data in ([][]u8{full, full[:0]}) {
		dir := private_directory(t, a)
		if dir == "" {return}
		defer os.remove_all(dir)
		path, joined := child_path(dir, "f", a)
		if !testing.expect(t, joined) {return}
		_, first := publish(dir, "f", data, false, a)
		original := placed_identity(path)
		if !testing.expect(t, first == .None && original != {}) {return}

		healthy: Compare_Fault
		same, same_fault := publish(dir, "f", data, false, a, compare_hook(&healthy))
		testing.expect_value(t, same_fault, Fault.None)
		testing.expect_value(t, same, Outcome.Unchanged)
		testing.expect(t, healthy.looked == 1 && healthy.sized == 1 && placed_identity(path) == original)

		grown := Compare_Fault{grow = true}
		_, grown_fault := publish(dir, "f", data, false, a, compare_hook(&grown))
		testing.expectf(t, grown_fault == .Exists, "%d bytes: grown file got %v", len(data), grown_fault)
		testing.expect_value(t, grown.injected, 1)
		testing.expect(t, placed_identity(path) == original)
		content, read_error := os.read_entire_file(path, a)
		testing.expect(t, read_error == nil && len(content) == len(data) + 1 && string(content[:len(data)]) == string(data) && content[len(data)] == '+')
		testing.expect_value(t, count_entries(t, dir, a), 1)
	}

	dir := private_directory(t, a)
	if dir == "" {return}
	defer os.remove_all(dir)
	path, path_joined := child_path(dir, "f", a)
	kept, kept_joined := child_path(dir, "kept", a)
	if !testing.expect(t, path_joined && kept_joined) {return}
	_, first := publish(dir, "f", full, false, a)
	original := placed_identity(path)
	if !testing.expect(t, first == .None && original != {}) {return}
	exchanged := Compare_Fault{exchange = true, content = full}
	_, got := publish(dir, "f", full, false, a, compare_hook(&exchanged))
	testing.expect_value(t, got, Fault.Exists)
	testing.expect(t, exchanged.injected == 1 && exchanged.sized == 0)
	now := placed_identity(path)
	testing.expect(t, now != {} && now != original)
	testing.expect(t, kept_as(kept, original, string(full)) && kept_as(path, now, string(full)))
	testing.expect_value(t, count_entries(t, dir, a), 2)

	// What is not a regular file is refused without being opened.
	link, link_joined := child_path(dir, "link", a)
	fifo, fifo_joined := child_path(dir, "fifo", a)
	sub, sub_joined := child_path(dir, "sub", a)
	if !testing.expect(t, link_joined && fifo_joined && sub_joined) {return}
	ckept, kept_error := strings.clone_to_cstring(kept, a)
	clink, link_error := strings.clone_to_cstring(link, a)
	cfifo, fifo_error := strings.clone_to_cstring(fifo, a)
	if !testing.expect(t, kept_error == nil && link_error == nil && fifo_error == nil) {return}
	if !testing.expect(t, posix.symlink(ckept, clink) == .OK && posix.mkfifo(cfifo, {.IRUSR, .IWUSR}) == .OK && os.make_directory(sub) == nil) {return}
	for name in ([]string{"link", "fifo", "sub"}) {
		refused: Compare_Fault
		_, other := publish(dir, name, full, false, a, compare_hook(&refused))
		testing.expectf(t, other == .Exists, "%s: got %v", name, other)
		testing.expectf(t, refused.looked == 0 && refused.sized == 0, "%s: opened", name)
	}
	testing.expect_value(t, count_entries(t, dir, a), 5)
}

// Where another writer takes the private directory's name during one publish.
@(private = "file")
Redirect_Point :: enum {
	Staged,  // before the staged file is created
	Publish, // before the staged file is checked
	Placing, // checked, just before the link or rename
}

// lifetime: every path lives in `a` and is made before the step that uses it.
@(private = "file")
Redirect :: struct {
	point:                         Redirect_Point,
	a:                             mem.Allocator,
	disk:                          Disk,
	broken:                        bool, // a path or a step was lost, nothing more is tried
	moves:                         int,
	// The output directory, where Placing moves it, and the paths below both.
	out, moved:                    string,
	out_file, moved_file:          string,
	out_held, moved_held:          string,
	// The private directory, and where it is after the output directory moved.
	holder, holder_stage:          string,
	moved_holder, moved_stage:     string,
	decoy, source:                 [2]u128,
}

@(private = "file")
prepare_redirect :: proc(f: ^Redirect, base: string) -> bool {
	f.out = child_path(base, "out", f.a) or_return
	f.moved = child_path(base, "moved", f.a) or_return
	f.out_file = child_path(f.out, "f", f.a) or_return
	f.moved_file = child_path(f.moved, "f", f.a) or_return
	f.out_held = child_path(f.out, "held", f.a) or_return
	f.moved_held = child_path(f.moved, "held", f.a) or_return
	return true
}

// Keeps the private directory's path and makes every path that depends on it.
@(private = "file")
prepare_holder :: proc(f: ^Redirect, path: string) -> bool {
	// It must be one name below the output directory.
	if f.out == "" || len(path) <= len(f.out) + 1 || path[:len(f.out)] != f.out || path[len(f.out)] != '/' {return false}
	leaf := path[len(f.out) + 1:]
	if strings.index_byte(leaf, '/') >= 0 {return false}
	holder, err := strings.clone(path, f.a)
	if err != nil || len(holder) != len(path) {return false}
	f.holder = holder
	f.holder_stage = child_path(holder, "stage", f.a) or_return
	f.moved_holder = child_path(f.moved, holder[len(f.out) + 1:], f.a) or_return
	f.moved_stage = child_path(f.moved_holder, "stage", f.a) or_return
	return true
}

// A file of another writer at path, which is free.
@(private = "file")
fixture_rival :: proc(f: ^Redirect, path, text: string) -> ([2]u128, bool) {
	return disk_rival(f.disk, path, text, f.a)
}

// Moves the directory at holder aside and puts another one at its name, with a
// decoy staged file when a path is given. False when any step failed.
@(private = "file")
substitute_holder :: proc(f: ^Redirect, holder, aside, decoy: string) -> bool {
	if holder == "" || aside == "" {return false}
	disk_rename(f.disk, holder, aside) or_return
	disk_make_directory(f.disk, holder) or_return
	if decoy != "" {
		f.decoy = fixture_rival(f, decoy, SENTINEL) or_return
	}
	return true
}

// The output directory moves and another takes its name. In the moved one
// another directory takes the private directory's name.
@(private = "file")
move_output :: proc(f: ^Redirect, temporary: string) -> bool {
	if temporary == "" || f.moved_holder == "" {return false}
	found: bool
	f.source, found = disk_identify(f.disk, temporary, f.a)
	if !found || f.source == {} {return false}
	disk_rename(f.disk, f.out, f.moved) or_return
	disk_make_directory(f.disk, f.out) or_return
	return substitute_holder(f, f.moved_holder, f.moved_held, f.moved_stage)
}

@(private = "file")
redirect_hook :: proc(f: ^Redirect) -> Write_Hook {
	return {
		data = f,
		staged = proc(data: rawptr, path: string) {
			f := (^Redirect)(data)
			if f.broken {return}
			if !prepare_holder(f, path) {
				f.broken = true
				return
			}
			if f.point != .Staged {return}
			if substitute_holder(f, f.holder, f.out_held, "") {f.moves += 1} else {f.broken = true}
		},
		publish = proc(data: rawptr, temporary: string) {
			f := (^Redirect)(data)
			if f.broken || f.point != .Publish {return}
			if substitute_holder(f, f.holder, f.out_held, f.holder_stage) {f.moves += 1} else {f.broken = true}
		},
		placing = proc(data: rawptr, temporary: string) {
			f := (^Redirect)(data)
			if f.broken || f.point != .Placing {return}
			if move_output(f, temporary) {f.moves += 1} else {f.broken = true}
		},
	}
}

// Calls the hooks in the order of one publication.
@(private = "file")
drive_redirect :: proc(f: ^Redirect, holder: string) {
	hook := redirect_hook(f)
	hook.staged(hook.data, holder)
	hook.publish(hook.data, f.holder_stage)
	hook.placing(hook.data, f.holder_stage)
}

// A lost path or a refused step ends the fixture: no later operation is tried
// and none reaches outside the private tree. The disk is a fake.
@(private = "file")
redirect_fixture_stops_on_a_lost_path :: proc(t: ^testing.T, a: mem.Allocator) {
	base := "/noko-release-fake"
	prefix := "/noko-release-fake/"
	holder := "/noko-release-fake/out/.f.1.tmp"
	for point in Redirect_Point {
		healthy := Recorded{prefix = prefix}
		f := Redirect{point = point, a = a, disk = recording_disk(&healthy)}
		if !testing.expect(t, prepare_redirect(&f, base)) {return}
		drive_redirect(&f, holder)
		testing.expectf(t, !f.broken && f.moves == 1 && healthy.steps > 0 && healthy.outside == 0, "%v: healthy", point)

		for step in 1 ..= healthy.steps {
			refused := Recorded{prefix = prefix, refuse = step}
			g := Redirect{point = point, a = a, disk = recording_disk(&refused)}
			if !testing.expect(t, prepare_redirect(&g, base)) {return}
			drive_redirect(&g, holder)
			testing.expectf(t, g.broken && g.moves == 0, "%v: step %d ignored", point, step)
			testing.expectf(t, refused.steps == step && refused.outside == 0, "%v: step %d, %d attempted", point, step, refused.steps)
		}

		// Every copy and join refused in turn, later ones allowed.
		for ordinal in 1 ..< 100 {
			starving := Recorded{prefix = prefix}
			nth := Nth{backing = a, refuse = ordinal}
			g := Redirect{point = point, a = mem.Allocator{nth_proc, &nth}, disk = recording_disk(&starving)}
			prepared := prepare_redirect(&g, base)
			if prepared {drive_redirect(&g, holder)}
			if nth.seen < ordinal {
				testing.expectf(t, prepared && !g.broken && g.moves == 1 && ordinal > 1, "%v: no allocation was refused", point)
				break
			}
			testing.expectf(t, !prepared || g.broken, "%v: allocation %d ignored", point, ordinal)
			testing.expectf(t, g.moves == 0 && starving.steps == 0 && starving.outside == 0, "%v: allocation %d, %d attempted", point, ordinal, starving.steps)
		}
	}

	// A private directory that is not directly below the output is refused.
	for wrong in ([]string{"", "/noko-release-fake/out", "/elsewhere/out/.f.1.tmp", "/noko-release-fake/out/a/b"}) {
		r := Recorded{prefix = prefix}
		f := Redirect{point = .Placing, a = a, disk = recording_disk(&r)}
		if !testing.expect(t, prepare_redirect(&f, base)) {return}
		drive_redirect(&f, wrong)
		testing.expectf(t, f.broken && r.steps == 0, "%q accepted", wrong)
	}
}

// The write and the publication go through the directories opened first. A name
// that leads elsewhere afterwards receives nothing and gives nothing away.
@(private = "file")
publish_stays_in_held_directories :: proc(t: ^testing.T, replace: bool, a: mem.Allocator) {
	for point in Redirect_Point {
		base := private_directory(t, a)
		if base == "" {
			return
		}
		defer os.remove_all(base)
		f := Redirect{point = point, a = a}
		if !testing.expect(t, prepare_redirect(&f, base) && disk_make_directory(f.disk, f.out)) {
			return
		}
		old: [2]u128
		if replace {
			placed: bool
			old, placed = fixture_rival(&f, f.out_file, "old")
			if !testing.expect(t, placed) {return}
		}
		_, got := publish(f.out, "f", transmute([]u8)string("payload"), replace, a, redirect_hook(&f))
		if !testing.expectf(t, !f.broken && f.moves == 1, "%v %v: %d moves", point, replace, f.moves) {return}

		if point == .Placing {
			testing.expectf(t, got == .None, "%v %v: %v", point, replace, got)
			testing.expectf(t, kept_as(f.moved_file, f.source, "payload"), "%v %v: the held destination", point, replace)
			testing.expectf(t, count_entries(t, f.out, a) == 0, "%v %v: the substituted parent", point, replace)
			testing.expectf(t, kept_as(f.moved_stage, f.decoy, SENTINEL), "%v %v: the decoy", point, replace)
			testing.expectf(t, count_entries(t, f.moved_held, a) == 0, "%v %v: the owned stage was left", point, replace)
			continue
		}
		testing.expectf(t, got == .Changed, "%v %v: %v", point, replace, got)
		if replace {
			testing.expectf(t, kept_as(f.out_file, old, "old"), "%v: the destination changed", point)
		} else {
			testing.expectf(t, f.out_file != "" && placed_identity(f.out_file) == {}, "%v: something was published", point)
		}
		testing.expectf(t, count_entries(t, f.out_held, a) == 0, "%v %v: the owned stage was left", point, replace)
		if point == .Staged {
			testing.expectf(t, placed_identity(f.holder) != {} && count_entries(t, f.holder, a) == 0, "%v: the substitute was written", replace)
		} else {
			testing.expectf(t, kept_as(f.holder_stage, f.decoy, SENTINEL), "%v: the decoy", replace)
		}
	}
}

// What another writer does around the removal of the private directory.
@(private = "file")
Holder_Fault :: struct {
	substitute, occupy: bool,
	substituted:        int,
	name:               [64]u8, // the private directory's name, NUL padded
	identity:           [2]u64, // device and inode of the substitute
}

@(private = "file")
object_at :: proc(dir: posix.FD, name: cstring) -> [2]u64 {
	st: posix.stat_t
	if posix.fstatat(dir, name, &st, {.SYMLINK_NOFOLLOW}) != .OK {return {}}
	return {u64(u32(st.st_dev)), u64(st.st_ino)}
}

@(private = "file")
holder_hook :: proc(f: ^Holder_Fault) -> Write_Hook {
	return {holder = {
		data = f,
		before = proc(data: rawptr, dir: posix.FD, name: cstring) {
			f := (^Holder_Fault)(data)
			copy(f.name[:len(f.name) - 1], string(name))
			if f.substitute && posix.renameat(dir, name, dir, "held") == .OK && posix.mkdirat(dir, name, {.IRUSR, .IWUSR, .IXUSR}) == .OK {
				f.identity = object_at(dir, name)
				f.substituted += 1
			}
		},
		restore = proc(data: rawptr, dir: posix.FD, name: cstring) {
			f := (^Holder_Fault)(data)
			if f.occupy && posix.mkdirat(dir, name, {.IRUSR, .IWUSR, .IXUSR}) == .OK {f.substituted += 1}
		},
	}}
}

// Whether some entry of dir is the object with this identity.
@(private = "file")
holds_object :: proc(dir: string, identity: [2]u64, a: mem.Allocator) -> bool {
	entries, err := os.read_all_directory_by_path(dir, a)
	if err != nil || identity == {} {return false}
	for entry in entries {
		path := child_path(dir, entry.name, a) or_return
		info, stat_err := os.lstat(path, a)
		if stat_err == nil && u64(info.inode) == identity[1] {return true}
	}
	return false
}

// Why the unrelated file was not set up.
@(private = "file")
Contents_Loss :: enum u8 {
	None,
	Path, // a copy or a join of the private directory's path was lost
	Placement, // the disk refused the file
}

// The unrelated file of another writer in the private directory.
@(private = "file")
Contents :: struct {
	a:            mem.Allocator,
	disk:         Disk,
	loss:         Contents_Loss,
	holder, keep: string, // lifetime: in `a`
	identity:     [2]u128,
}

// Keeps the private directory's path and places the file in it. Nothing is
// attempted on the disk once a path was lost.
@(private = "file")
place_contents :: proc(f: ^Contents, path: string) {
	holder, err := strings.clone(path, f.a)
	if err != nil || len(holder) != len(path) {
		f.loss = .Path
		return
	}
	// Joined from the caller's spelling, so each of the two checks stands alone.
	keep, joined := child_path(path, "keep", f.a)
	if !joined {
		f.loss = .Path
		return
	}
	f.holder, f.keep = holder, keep
	identity, placed := disk_rival(f.disk, keep, SENTINEL, f.a)
	if !placed {
		f.loss = .Placement
		return
	}
	f.identity = identity
}

// Whether the private directory holds exactly that file, unchanged.
@(private = "file")
contents_survived :: proc(f: ^Contents) -> bool {
	if f.loss != .None || f.holder == "" {return false}
	entries, listed := disk_list(f.disk, f.holder, f.a)
	if !listed || entries != 1 {return false}
	data, read := disk_load(f.disk, f.keep, f.a)
	if !read || string(data) != SENTINEL {return false}
	identity, found := disk_identify(f.disk, f.keep, f.a)
	return found && identity == f.identity
}

// Each step and each allocation of the fixture above, refused alone. The disk is
// a fake.
@(private = "file")
contents_fixture_stops_on_a_lost_path :: proc(t: ^testing.T, a: mem.Allocator) {
	prefix := "/noko-release-fake/"
	holder := "/noko-release-fake/out/.f.1.tmp"
	sentinel: string = SENTINEL
	healthy := Recorded{prefix = prefix, content = transmute([]u8)sentinel}
	f := Contents{a = a, disk = recording_disk(&healthy)}
	place_contents(&f, holder)
	testing.expect(t, f.loss == .None && contents_survived(&f))
	// Create, identify, list, read and identify, all below the private tree.
	testing.expect(t, healthy.steps == 5 && healthy.outside == 0)

	for step in 1 ..= healthy.steps {
		refused := Recorded{prefix = prefix, refuse = step, content = healthy.content}
		g := Contents{a = a, disk = recording_disk(&refused)}
		place_contents(&g, holder)
		testing.expectf(t, !contents_survived(&g), "step %d ignored", step)
		testing.expectf(t, refused.steps == step && refused.outside == 0, "step %d, %d attempted", step, refused.steps)
	}

	reached := 0
	for ordinal in 1 ..< 100 {
		starving := Recorded{prefix = prefix, content = healthy.content}
		nth := Nth{backing = a, refuse = ordinal}
		g := Contents{a = mem.Allocator{nth_proc, &nth}, disk = recording_disk(&starving)}
		place_contents(&g, holder)
		if nth.seen < ordinal {
			testing.expect(t, g.loss == .None && contents_survived(&g))
			break
		}
		reached += 1
		testing.expectf(t, g.loss == .Path, "allocation %d: %v", ordinal, g.loss)
		testing.expectf(t, starving.steps == 0 && g.identity == {} && !contents_survived(&g), "allocation %d: acted", ordinal)
	}
	// The copy of the directory's path and the join of the file's.
	testing.expect_value(t, reached, 2)
}

// Only the verified empty private directory is removed. A directory put at its
// name, contents of another writer and a directory below a parent that others
// may change are all left.
@(private = "file")
publish_removes_only_its_own_directory :: proc(t: ^testing.T, a: mem.Allocator) {
	data := transmute([]u8)string("payload")
	for occupy in ([]bool{false, true}) {
		dir := private_directory(t, a)
		if dir == "" {
			return
		}
		defer os.remove_all(dir)
		f := Holder_Fault{substitute = true, occupy = occupy}
		_, got := publish(dir, "f", data, false, a, holder_hook(&f))
		testing.expect_value(t, got, Fault.None)
		testing.expect_value(t, text_of(dir, "f", a), "payload")
		if !testing.expect_value(t, f.substituted, 2 if occupy else 1) {return}
		// The file, the moved directory, the substitute and, when the name was
		// taken again, its new occupant.
		testing.expect_value(t, count_entries(t, dir, a), 4 if occupy else 3)
		testing.expectf(t, holds_object(dir, f.identity, a), "occupy=%v: the substitute is gone", occupy)
		named, joined := child_path(dir, string(cstring(raw_data(f.name[:]))), a)
		if !testing.expect(t, joined) {return}
		now := placed_identity(named)
		testing.expectf(t, now != {} && (u64(now[1]) == f.identity[1]) == !occupy, "occupy=%v: the name", occupy)
	}

	// Contents of another writer keep the directory, without the owned stage.
	dir := private_directory(t, a)
	if dir == "" {
		return
	}
	defer os.remove_all(dir)
	contents := Contents{a = a}
	_, kept := publish(dir, "f", data, false, a, {
		data = &contents,
		staged = proc(data: rawptr, path: string) {place_contents((^Contents)(data), path)},
	})
	testing.expect_value(t, kept, Fault.None)
	if !testing.expect(t, contents.loss == .None && contents.identity != {}, "nothing was placed") {return}
	testing.expect_value(t, count_entries(t, dir, a), 2)
	testing.expect(t, contents_survived(&contents))

	// Others may change names in an open directory without the sticky bit.
	Row :: struct {
		mode:    posix.mode_t,
		entries: int,
	}
	rows := []Row{
		{{.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IWGRP, .IXGRP}, 2},
		{{.IRUSR, .IWUSR, .IXUSR, .IROTH, .IWOTH, .IXOTH}, 2},
		{{.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IWGRP, .IXGRP, .ISVXT}, 1},
	}
	for row in rows {
		shared := private_directory(t, a)
		if shared == "" {
			return
		}
		defer os.remove_all(shared)
		cshared, err := strings.clone_to_cstring(shared, a)
		if !testing.expect(t, err == nil && posix.chmod(cshared, row.mode) == .OK) {return}
		_, got := publish(shared, "f", data, false, a)
		testing.expect_value(t, got, Fault.None)
		testing.expectf(t, count_entries(t, shared, a) == row.entries, "%v", row.mode)
		testing.expect_value(t, text_of(shared, "f", a), "payload")
	}
}

// What the write steps of one publish do, and what another writer puts inside the
// private staging directory while it runs.
@(private = "file")
Write_Fault :: struct {
	rival:                                  bool, // takes the name before the open
	unidentified:                           bool, // takes it after the open, and the look fails
	swap:                                   bool, // takes it between the look and the capture
	compete:                                bool, // and again before the capture is restored
	changed:                                bool, // takes it just before publication
	relink:                                 bool, // links final to the consumed name
	short_write, failed_sync, failed_close: bool,
	writes, links:                          int,
	a:                                      mem.Allocator,
	path, holder:                           string, // the staged file and its directory, in `a`
	opened:                                 posix.FD,
	opened_inode:                           u64,
	placed, competitor:                     [2]u128, // device and inode
}

@(private = "file")
placed_identity :: proc(path: string) -> [2]u128 {
	info, err := os.lstat(path, context.temp_allocator)
	return {u128(info.device), u128(info.inode)} if err == nil else {}
}

// A file of another writer at path, which is free.
@(private = "file")
place_rival :: proc(path, text: string) -> [2]u128 {
	return placed_identity(path) if write_new(path, transmute([]u8)text) else {}
}

@(private = "file")
faulty_write_hook :: proc(f: ^Write_Fault) -> Write_Hook {
	return {
		data = f,
		staged = proc(data: rawptr, path: string) {
			f := (^Write_Fault)(data)
			holder, err := strings.clone(path, f.a)
			staged, joined := child_path(path, "stage", f.a)
			if err != nil || len(holder) != len(path) || !joined {return}
			f.holder, f.path = holder, staged
		},
		open = proc(data: rawptr, path: string) {
			f := (^Write_Fault)(data)
			if f.rival {f.placed = place_rival(path, SENTINEL)}
		},
		identify = proc(data: rawptr, path: string, fd: posix.FD) -> bool {
			f := (^Write_Fault)(data)
			if !f.unidentified {return true}
			f.opened = fd
			st: posix.stat_t
			if posix.fstat(f.opened, &st) == .OK {f.opened_inode = u64(st.st_ino)}
			if os.remove(path) == nil {f.placed = place_rival(path, SENTINEL)}
			return false
		},
		write = proc(data: rawptr, fd: posix.FD, bytes: []u8) -> int {
			f := (^Write_Fault)(data)
			f.writes += 1
			if f.short_write && f.writes > 1 {return 0}
			return int(posix.write(fd, raw_data(bytes), 1 if f.short_write else uint(len(bytes))))
		},
		sync = proc(data: rawptr, fd: posix.FD) -> bool {
			return posix.fsync(fd) == .OK && !(^Write_Fault)(data).failed_sync
		},
		close = proc(data: rawptr, fd: posix.FD) -> bool {
			return posix.close(fd) == .OK && !(^Write_Fault)(data).failed_close
		},
		publish = proc(data: rawptr, temporary: string) {
			f := (^Write_Fault)(data)
			if f.changed && os.remove(temporary) == nil {f.placed = place_rival(temporary, SENTINEL)}
		},
		published = proc(data: rawptr, temporary, final: string) {
			f := (^Write_Fault)(data)
			if f.relink && os.link(final, temporary) == nil {f.links += 1}
		},
		removal = {
			data = f,
			before = proc(data: rawptr, dir: posix.FD, name: cstring) {
				f := (^Write_Fault)(data)
				if f.swap && os.remove(f.path) == nil {f.placed = place_rival(f.path, SENTINEL)}
			},
			restore = proc(data: rawptr, dir: posix.FD, name: cstring) {
				f := (^Write_Fault)(data)
				if f.compete {f.competitor = place_rival(f.path, "competitor")}
			},
		},
	}
}

// The file still is the one placed, with its bytes.
@(private = "file")
kept_as :: proc(path: string, placed: [2]u128, text: string) -> bool {
	if path == "" || placed == {} {return false}
	content, err := os.read_entire_file(path, context.temp_allocator)
	return placed_identity(path) == placed && err == nil && string(content) == text
}

// A file another writer put in the staging directory is neither published nor
// removed, whenever it arrives. A temporary this publish made is removed after
// each failed step. A consumed name is never removed again, and the healthy link
// and replace leave one file.
@(private = "file")
publish_removes_only_its_own_temporary :: proc(t: ^testing.T, a: mem.Allocator) {
	dir := private_directory(t, a)
	if dir == "" {
		return
	}
	defer os.remove_all(dir)
	data := transmute([]u8)string("release bytes")
	for row in ([]Write_Fault{{short_write = true}, {failed_sync = true}, {failed_close = true}}) {
		fault := row
		fault.a = a
		_, got := publish(dir, "f", data, false, a, faulty_write_hook(&fault))
		testing.expect_value(t, got, Fault.Write)
		testing.expectf(t, count_entries(t, dir, a) == 0, "%v: something was left", row)
	}
	for row, index in ([]Write_Fault{
		{rival = true},
		{unidentified = true},
		{failed_sync = true, swap = true},
		{failed_sync = true, swap = true, compete = true},
		{changed = true},
	}) {
		fault := row
		fault.a = a
		_, got := publish(dir, "f", data, false, a, faulty_write_hook(&fault))
		testing.expectf(t, got == (.Changed if row.changed else .Write), "row %d: %v", index, got)
		// Only the staging directory is left: nothing was published.
		if !testing.expectf(t, fault.path != "" && count_entries(t, dir, a) == 1, "row %d: entries", index) {return}
		staging := fault.holder
		if !testing.expectf(t, staging != "", "row %d: no staging path", index) {return}
		if row.compete {
			aside, joined := child_path(staging, ".gone", a)
			if !testing.expect(t, joined) {return}
			testing.expectf(t, kept_as(aside, fault.placed, SENTINEL), "row %d: the captured rival changed", index)
			testing.expectf(t, kept_as(fault.path, fault.competitor, "competitor"), "row %d: the competitor changed", index)
		} else {
			testing.expectf(t, kept_as(fault.path, fault.placed, SENTINEL), "row %d: the rival was replaced or removed", index)
		}
		if row.unidentified {
			now: posix.stat_t
			testing.expectf(t, fault.opened_inode != 0 && (posix.fstat(fault.opened, &now) != .OK || u64(now.st_ino) != fault.opened_inode), "row %d: left open", index)
		}
		// The next publish finds the name taken and leaves it alone.
		_, taken := publish(dir, "f", data, false, a)
		testing.expect_value(t, taken, Fault.Write)
		if !testing.expect(t, os.remove_all(staging) == nil) {return}
	}

	healthy := Write_Fault{a = a}
	_, linked := publish(dir, "f", data, false, a, faulty_write_hook(&healthy))
	testing.expect_value(t, linked, Fault.None)
	testing.expect_value(t, count_entries(t, dir, a), 1)
	_, replaced := publish(dir, "f", transmute([]u8)string("newer bytes"), true, a)
	testing.expect_value(t, replaced, Fault.None)
	testing.expect_value(t, text_of(dir, "f", a), "newer bytes")
	testing.expect_value(t, count_entries(t, dir, a), 1)

	// After the rename the old name is not ours, also when it names the same file.
	relinked := Write_Fault{relink = true, a = a}
	_, again := publish(dir, "f", transmute([]u8)string("third bytes"), true, a, faulty_write_hook(&relinked))
	testing.expect_value(t, again, Fault.None)
	final, final_joined := child_path(dir, "f", a)
	if !testing.expect(t, final_joined && relinked.path != "") {return}
	testing.expect_value(t, relinked.links, 1)
	testing.expect(t, kept_as(relinked.path, placed_identity(final), "third bytes"), "the recreated name was removed")
	testing.expect_value(t, text_of(dir, "f", a), "third bytes")
}

@(test)
publish_replaces_stable :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	dir := private_directory(t, a)
	if dir == "" {
		return
	}
	defer os.remove_all(dir)
	_, fault := publish(dir, "f", transmute([]u8)string("old"), true, a)
	testing.expect_value(t, fault, Fault.None)
	same, same_fault := publish(dir, "f", transmute([]u8)string("old"), true, a)
	testing.expect_value(t, same_fault, Fault.None)
	testing.expect_value(t, same, Outcome.Unchanged)
	outcome, replace_fault := publish(dir, "f", transmute([]u8)string("newer"), true, a)
	testing.expect_value(t, replace_fault, Fault.None)
	testing.expect_value(t, outcome, Outcome.Written)
	testing.expect_value(t, text_of(dir, "f", a), "newer")
	testing.expect_value(t, count_entries(t, dir, a), 1)
}

@(private = "file")
Swap :: struct {
	bin, variant: string,
	remove:       bool,
	disk:         Disk,
	called:       int,
	changed:      int, // programs removed, and replaced unless remove
}

// The hook ran once and finished with both programs.
@(private = "file")
swap_done :: proc(swap: ^Swap) -> bool {
	return swap.called == 1 && swap.changed == 2
}

// Refuses one removal or one placement of the swap, 1-based, 0 none.
@(private = "file")
Swap_Fault :: struct {
	removes, creates:         int,
	fail_remove, fail_create: int,
}

@(private = "file")
swap_fault_disk :: proc(f: ^Swap_Fault) -> Disk {
	return {
		data = f,
		remove = proc(data: rawptr, path: string) -> bool {
			f := (^Swap_Fault)(data)
			f.removes += 1
			return f.removes != f.fail_remove && os.remove(path) == nil
		},
		create = proc(data: rawptr, path: string, content: []u8) -> bool {
			f := (^Swap_Fault)(data)
			f.creates += 1
			return f.creates != f.fail_create && write_new(path, content, {.Read_User, .Write_User, .Execute_User})
		},
	}
}

// Puts both programs of a fixture variant into bin, as new executable files. An
// existing name is never removed or replaced, and the first failure ends it.
@(private = "file")
place_programs :: proc(bin, variant: string, a: mem.Allocator, disk := Disk{}) -> bool {
	for program in ([]string{"noko", "noko-storage"}) {
		target, joined := child_path(bin, program, a)
		if !joined {return false}
		source, source_err := strings.concatenate({FIXTURES, "/", variant, "/", program}, a)
		if source_err != nil || len(source) != len(FIXTURES) + len(variant) + len(program) + 2 {return false}
		data := disk_load(disk, source, a) or_return
		disk_create(disk, target, data) or_return
	}
	return true
}

// After the capture: every input name now holds another program, or none.
@(private = "file")
swap_inputs :: proc(data: rawptr) {
	swap := (^Swap)(data)
	swap.called += 1
	for program in ([]string{"noko", "noko-storage"}) {
		// An empty directory would name a program at the filesystem root.
		target, joined := child_path(swap.bin, program, context.temp_allocator)
		if !joined || !disk_remove(swap.disk, target) {return}
		if !swap.remove {
			source, source_err := strings.concatenate({FIXTURES, "/", swap.variant, "/", program}, context.temp_allocator)
			if source_err != nil || len(source) != len(FIXTURES) + len(swap.variant) + len(program) + 2 {return}
			content, loaded := disk_load(swap.disk, source, context.temp_allocator)
			if !loaded || !disk_create(swap.disk, target, content) {return}
		}
		swap.changed += 1
	}
}

@(test)
swap_after_capture_probes_the_captured_bytes :: proc(t: ^testing.T) {
	if !testing.expect(t, FIXTURES != "", "build the fixtures and pass -define:RELEASE_FIXTURES=DIR") {
		return
	}
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	dir := private_directory(t, a)
	if dir == "" {
		return
	}
	defer os.remove_all(dir)

	// Placement is exclusive: a name that is taken survives and ends the placement.
	taken, taken_made := private_child(dir, "taken", a)
	if !testing.expect(t, taken_made) {
		return
	}
	sentinel, _ := child_path(taken, "noko", a)
	testing.expect(t, write_new(sentinel, transmute([]u8)string(SENTINEL)))
	testing.expect(t, !place_programs(taken, "0.1.0", a))
	testing.expect_value(t, text_of(taken, "noko", a), SENTINEL)
	testing.expect_value(t, count_entries(t, taken, a), 1)

	Row :: struct {
		captured, later: string,
		remove:          bool,
		code:            int,
		entries:         int,
		fault:           Swap_Fault,
		changed:         int,
	}
	rows := []Row{
		// The wrong version was captured: the right one appearing later is not used.
		{captured = "0.2.0", later = "0.1.0", code = EXIT_FAILED, entries = 0, changed = 2},
		{captured = "0.1.0", later = "0.2.0", code = EXIT_OK, entries = 2, changed = 2},
		// This program answers only when its sibling is beside the program started.
		{captured = "sibling", remove = true, code = EXIT_OK, entries = 2, changed = 2},
		// The archive is the expected one, yet the setup did not change the inputs
		// and the verdict must say so.
		{captured = "0.1.0", later = "0.2.0", code = EXIT_OK, entries = 2, fault = {fail_remove = 1}},
		{captured = "0.1.0", later = "0.2.0", code = EXIT_OK, entries = 2, fault = {fail_create = 2}, changed = 1},
	}
	for row, i in rows {
		bin := fmt.aprintf("%s/bin%d", dir, i, allocator = a)
		out := fmt.aprintf("%s/out%d", dir, i, allocator = a)
		ws, ws_made := private_child(dir, fmt.aprintf("ws%d", i, allocator = a), a)
		if !testing.expect(t, ws_made && os.make_directory(bin) == nil && os.make_directory(out) == nil) ||
		   !testing.expect(t, place_programs(bin, row.captured, a)) {
			return
		}
		fault := row.fault
		swap := Swap{bin = bin, variant = row.later, remove = row.remove, disk = swap_fault_disk(&fault)}
		args, _, parsed := parse_args({"archive", "--catalog", "packaging/homebrew/units.toml", "--unit", "noko", "--version", "0.1.0", "--bin-dir", bin, "--out-dir", out})
		testing.expect(t, parsed)
		args.workspace = ws
		code := run_archive(args, a, {data = &swap, call = swap_inputs})
		testing.expectf(t, code == row.code, "row %d: exit %d", i, code)
		testing.expectf(t, swap.called == 1 && swap.changed == row.changed, "row %d: %d calls, %d changed", i, swap.called, swap.changed)
		testing.expectf(t, swap_done(&swap) == (row.fault == Swap_Fault{}), "row %d: verdict", i)
		testing.expectf(t, count_entries(t, out, a) == row.entries, "row %d: entries", i)
		testing.expectf(t, count_entries(t, ws, a) == 0, "row %d: the workspace is not empty", i)
		if row.code != EXIT_OK {
			continue
		}

		// The archive is the one built from the captured fixture bytes.
		c, loaded := load_catalog("packaging/homebrew/units.toml", a)
		u, unit_err := packaging.find_unit(&c, "noko")
		if !testing.expect(t, loaded == EXIT_OK && unit_err == .None) {
			return
		}
		members: [2]packaging.Member
		for program, at in ([2]string{"noko", "noko-storage"}) {
			path := strings.concatenate({FIXTURES, "/", row.captured, "/", program}, a) or_else ""
			content, err := os.read_entire_file(path, a)
			testing.expect(t, err == nil)
			members[at] = {name = program, data = content}
		}
		expected, archive_err := packaging.write_archive(u, host_target(), members[:], a)
		name, name_err := packaging.archive_name(u, "0.1.0", host_target(), a)
		testing.expect(t, archive_err == .None && name_err == .None)
		testing.expect(t, text_of(out, name, a) == string(expected), "the archive does not hold the captured bytes")
	}
	archive_budget_bounds_each_read(t, dir, a)
}

// The program reads and the hooks of one archive run under a reduced budget.
@(private = "file")
Budget :: struct {
	backing:                 mem.Allocator,
	sizes:                   [2]int, // one more than each program, as it is allocated
	reads:                   int,
	captured, staged, started: int,
}

@(private = "file")
budget_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	self := (^Budget)(data)
	if mode == .Alloc && loc.procedure == "read_bounded" && (size == self.sizes[0] || size == self.sizes[1]) {
		self.reads += 1
	}
	return self.backing.procedure(self.backing.data, mode, size, alignment, old, old_size, loc)
}

// An exact fit is accepted. One byte less is refused before the program that
// does not fit is allocated, and before any hook or later program.
@(private = "file")
archive_budget_bounds_each_read :: proc(t: ^testing.T, dir: string, a: mem.Allocator) {
	bin, bin_made := private_child(dir, "budget-bin", a)
	if !testing.expect(t, bin_made) || !testing.expect(t, place_programs(bin, "0.1.0", a)) {
		return
	}
	sizes: [2]int
	for program, at in ([2]string{"noko", "noko-storage"}) {
		path, joined := child_path(bin, program, a)
		info, err := os.lstat(path, a)
		if !testing.expect(t, joined && err == nil && info.size > 0) {return}
		sizes[at] = int(info.size)
	}
	Row :: struct {
		budget, code, reads, hooks: int,
	}
	for row, i in ([]Row{
		{sizes[0] + sizes[1], EXIT_OK, 2, 1},
		{sizes[0] + sizes[1] - 1, EXIT_FAILED, 1, 0},
		{sizes[0] - 1, EXIT_FAILED, 0, 0},
	}) {
		out, out_made := private_child(dir, fmt.aprintf("budget-out%d", i, allocator = a), a)
		ws, ws_made := private_child(dir, fmt.aprintf("budget-ws%d", i, allocator = a), a)
		if !testing.expect(t, out_made && ws_made) {return}
		seen := Budget{backing = a, sizes = {sizes[0] + 1, sizes[1] + 1}}
		args, _, parsed := parse_args({"archive", "--catalog", "packaging/homebrew/units.toml", "--unit", "noko", "--version", "0.1.0", "--bin-dir", bin, "--out-dir", out})
		testing.expect(t, parsed)
		args.workspace = ws
		hooks := Capture_Hook{
			data = &seen,
			call = proc(data: rawptr) {(^Budget)(data).captured += 1},
			staged = proc(data: rawptr, stage: string) {(^Budget)(data).staged += 1},
			launched = proc(data: rawptr, stage: string) {(^Budget)(data).started += 1},
		}
		code := run_archive(args, mem.Allocator{budget_proc, &seen}, hooks, row.budget)
		testing.expectf(t, code == row.code, "row %d: exit %d", i, code)
		testing.expectf(t, seen.reads == row.reads, "row %d: %d programs read", i, seen.reads)
		testing.expectf(t, seen.captured == row.hooks && seen.staged == row.hooks && (seen.started > 0) == (row.hooks == 1), "row %d: hooks %v", i, seen)
		testing.expectf(t, count_entries(t, out, a) == (2 if row.code == EXIT_OK else 0), "row %d: entries", i)
		testing.expectf(t, count_entries(t, ws, a) == 0, "row %d: the workspace is not empty", i)
	}
}

@(private = "file")
Disturbance :: enum u8 {
	Stage_Before_Launch, // another directory takes the stage name
	Stage_During_Probe,
	Stage_During_Partial_Write,
	Member_Replaced,
	Unexpected_Child,
}

@(private = "file")
SENTINEL :: "another owner's bytes"

@(private = "file")
Interference :: struct {
	what:                       Disturbance,
	t:                          ^testing.T,
	a:                          mem.Allocator,
	hits, launches:             int,
	stage, moved, kept:         string, // kept is the file that must survive
	inode, device:              u128,
	disk:                       Disk,
}

// Writes the file that must survive. Each helper below stops at its first
// failure and reports it.
@(private = "file")
keep_sentinel :: proc(x: ^Interference, path: string) -> bool {
	disk_create(x.disk, path, transmute([]u8)string(SENTINEL)) or_return
	identity := disk_identify(x.disk, path, x.a) or_return
	x.kept = path
	x.device, x.inode = identity[0], identity[1]
	return true
}

// A copy of stage that outlives the hook, and the path of one child of it.
@(private = "file")
stage_child :: proc(x: ^Interference, stage, name: string) -> (held, child: string, ok: bool) {
	copied, err := strings.clone(stage, x.a)
	if stage == "" || err != nil || len(copied) != len(stage) {return}
	joined := child_path(copied, name, x.a) or_return
	return copied, joined, true
}

// Moves the stage aside and puts a directory of another owner at its name,
// holding programs that answer with the wanted version.
@(private = "file")
take_stage_name :: proc(x: ^Interference, stage: string) -> bool {
	x.hits += 1
	held, sentinel := stage_child(x, stage, "sentinel") or_return
	moved, err := strings.concatenate({held, ".moved"}, x.a)
	if err != nil || len(moved) != len(held) + len(".moved") {return false}
	disk_rename(x.disk, held, moved) or_return
	x.stage, x.moved = held, moved
	disk_make_directory(x.disk, held) or_return
	place_programs(held, "0.1.0", x.a, x.disk) or_return
	return keep_sentinel(x, sentinel)
}

@(private = "file")
replace_member :: proc(x: ^Interference, stage: string) -> bool {
	x.hits += 1
	held, member := stage_child(x, stage, "noko") or_return
	x.stage = held
	disk_remove(x.disk, member) or_return
	return keep_sentinel(x, member)
}

@(private = "file")
add_child :: proc(x: ^Interference, stage: string) -> bool {
	x.hits += 1
	held, extra := stage_child(x, stage, "unexpected") or_return
	x.stage = held
	return keep_sentinel(x, extra)
}

@(private = "file")
on_writing :: proc(data: rawptr, stage, name: string) {
	x := (^Interference)(data)
	if x.what == .Stage_During_Partial_Write && x.hits == 0 {testing.expect(x.t, take_stage_name(x, stage))}
}

@(private = "file")
on_staged :: proc(data: rawptr, stage: string) {
	x := (^Interference)(data)
	#partial switch x.what {
	case .Stage_Before_Launch:
		testing.expect(x.t, take_stage_name(x, stage))
	case .Member_Replaced:
		testing.expect(x.t, replace_member(x, stage))
	case .Unexpected_Child:
		testing.expect(x.t, add_child(x, stage))
	}
}

@(private = "file")
on_launched :: proc(data: rawptr, stage: string) {
	x := (^Interference)(data)
	x.launches += 1
	if x.what == .Stage_During_Probe && x.hits == 0 {testing.expect(x.t, take_stage_name(x, stage))}
}

// A stage name, member or child that changed refuses the archive, and nothing
// this command did not create is removed.
@(test)
a_disturbed_stage_is_refused_and_kept :: proc(t: ^testing.T) {
	if !testing.expect(t, FIXTURES != "", "build the fixtures and pass -define:RELEASE_FIXTURES=DIR") {
		return
	}
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	dir := private_directory(t, a)
	if dir == "" {
		return
	}
	defer os.remove_all(dir)

	for what in Disturbance {
		bin := fmt.aprintf("%s/bin-%v", dir, what, allocator = a)
		out := fmt.aprintf("%s/out-%v", dir, what, allocator = a)
		// Before the launch the captured program answers wrongly, so only a
		// substitute could make the command succeed.
		variant := "0.2.0" if what == .Stage_Before_Launch else "0.1.0"
		ws, ws_made := private_child(dir, fmt.aprintf("ws-%v", what, allocator = a), a)
		if !testing.expect(t, ws_made && os.make_directory(bin) == nil && os.make_directory(out) == nil) ||
		   !testing.expect(t, place_programs(bin, variant, a)) {
			return
		}
		x := Interference{what = what, t = t, a = a}
		hooks := Capture_Hook{data = &x, writing = on_writing, staged = on_staged, launched = on_launched}
		if what == .Stage_During_Partial_Write {hooks.write_limit = 8}
		args, _, parsed := parse_args({"archive", "--catalog", "packaging/homebrew/units.toml", "--unit", "noko", "--version", "0.1.0", "--bin-dir", bin, "--out-dir", out})
		testing.expect(t, parsed)
		args.workspace = ws
		code := run_archive(args, a, hooks)
		testing.expectf(t, code == EXIT_FAILED, "%v: exit %d", what, code)
		testing.expectf(t, x.hits == 1, "%v: the hook ran %d times", what, x.hits)
		if what == .Stage_Before_Launch || what == .Member_Replaced || what == .Stage_During_Partial_Write {
			testing.expectf(t, x.launches == 0, "%v: a program was started", what)
		}

		info, err := os.lstat(x.kept, a)
		testing.expectf(t, err == nil && u128(info.inode) == x.inode && u128(info.device) == x.device, "%v: the other file was replaced or removed", what)
		content, read_err := os.read_entire_file(x.kept, a)
		testing.expectf(t, read_err == nil && string(content) == SENTINEL, "%v: the other file changed", what)

		// No archive or checksum. The workspace keeps the stage and, when moved,
		// its old self.
		moved := x.moved != ""
		testing.expectf(t, count_entries(t, out, a) == 0, "%v: something was published", what)
		testing.expectf(t, count_entries(t, ws, a) == (2 if moved else 1), "%v: the workspace changed", what)
		if moved {
			// What this command created went through the held directory.
			testing.expectf(t, count_entries(t, x.moved, a) == 0, "%v: owned files remain", what)
			testing.expectf(t, count_entries(t, x.stage, a) == 3, "%v: the other directory changed", what)
		} else {
			testing.expectf(t, count_entries(t, x.stage, a) == 1, "%v: owned files remain beside the other one", what)
		}
	}
}

@(private = "file")
Taken :: struct {
	t:                      ^testing.T,
	a:                      mem.Allocator,
	hits, writes, launches: int,
	stage, moved:           string,
	made, put:              [2]u128, // device and inode
}

@(private = "file")
identity_at :: proc(t: ^testing.T, path: string, a: mem.Allocator) -> [2]u128 {
	info, err := os.lstat(path, a)
	if !testing.expectf(t, err == nil, "stat %s: %v", path, err) {return {}}
	return {u128(info.device), u128(info.inode)}
}

// Moves the created stage aside and puts an empty private directory of the same
// user at its name. Empty, so that nothing in it would stop a removal.
@(private = "file")
on_acquired :: proc(data: rawptr, stage: string) {
	x := (^Taken)(data)
	x.hits += 1
	x.stage = strings.clone(stage, x.a)
	x.moved = strings.concatenate({stage, ".moved"}, x.a)
	x.made = identity_at(x.t, x.stage, x.a)
	testing.expect(x.t, os.rename(x.stage, x.moved) == nil)
	testing.expect(x.t, os.make_directory(x.stage, {.Read_User, .Write_User, .Execute_User}) == nil)
	x.put = identity_at(x.t, x.stage, x.a)
}

@(private = "file")
count_write :: proc(data: rawptr, stage, name: string) {
	(^Taken)(data).writes += 1
}

@(private = "file")
count_launch :: proc(data: rawptr, stage: string) {
	(^Taken)(data).launches += 1
}

@(private = "file")
count_acquired :: proc(data: rawptr, stage: string) {
	(^Taken)(data).hits += 1
}

// The stage name is taken between its creation and its open: the other directory
// is not adopted, written, started from or removed.
@(test)
a_stage_taken_before_it_is_open_is_refused_and_untouched :: proc(t: ^testing.T) {
	if !testing.expect(t, FIXTURES != "", "build the fixtures and pass -define:RELEASE_FIXTURES=DIR") {
		return
	}
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	dir := private_directory(t, a)
	if dir == "" {
		return
	}
	defer os.remove_all(dir)
	bin, bin_made := private_child(dir, "bin", a)
	out, out_made := private_child(dir, "out", a)
	ws, ws_made := private_child(dir, "ws", a)
	// The wanted version: an adopted directory would let the command succeed.
	if !testing.expect(t, bin_made && out_made && ws_made) || !testing.expect(t, place_programs(bin, "0.1.0", a)) {
		return
	}
	decoy_name := fmt.aprintf(".stage.%d", os.get_pid(), allocator = a)
	decoy := strings.concatenate({out, "/", decoy_name}, a) or_else ""
	testing.expect(t, write_new(decoy, transmute([]u8)string(SENTINEL), {.Read_User, .Write_User}))

	x := Taken{t = t, a = a}
	args, _, parsed := parse_args({"archive", "--catalog", "packaging/homebrew/units.toml", "--unit", "noko", "--version", "0.1.0", "--bin-dir", bin, "--out-dir", out})
	testing.expect(t, parsed)
	args.workspace = ws
	code := run_archive(args, a, {data = &x, acquired = on_acquired, writing = count_write, launched = count_launch})

	testing.expect_value(t, code, EXIT_FAILED)
	if !testing.expect_value(t, x.hits, 1) {return}
	testing.expect_value(t, x.writes, 0)
	testing.expect_value(t, x.launches, 0)
	testing.expect(t, x.made != x.put, "the two directories are one")
	testing.expect(t, identity_at(t, x.moved, a) == x.made, "the created stage is gone")
	testing.expect(t, identity_at(t, x.stage, a) == x.put, "the other directory was removed or replaced")
	testing.expect_value(t, count_entries(t, x.moved, a), 0)
	testing.expect_value(t, count_entries(t, x.stage, a), 0)
	testing.expect_value(t, count_entries(t, ws, a), 2)
	// Only the decoy: no archive and no checksum.
	testing.expect_value(t, count_entries(t, out, a), 1)
	testing.expect_value(t, text_of(out, decoy_name, a), SENTINEL)
}

// A workspace that others could change, or that is the input or output, is
// refused before anything is created in it.
@(test)
an_unsafe_workspace_is_refused_before_writing :: proc(t: ^testing.T) {
	if !testing.expect(t, FIXTURES != "", "build the fixtures and pass -define:RELEASE_FIXTURES=DIR") {
		return
	}
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	dir := private_directory(t, a)
	if dir == "" {
		return
	}
	defer os.remove_all(dir)

	Kind :: enum {
		Unset,
		Missing,
		Group_Access,
		Link,
		Link_With_Slash,
		Output,
		Input,
	}
	for kind in Kind {
		bin, bin_made := private_child(dir, fmt.aprintf("bin-%v", kind, allocator = a), a)
		out, out_made := private_child(dir, fmt.aprintf("out-%v", kind, allocator = a), a)
		good, good_made := private_child(dir, fmt.aprintf("ws-%v", kind, allocator = a), a)
		if !testing.expect(t, bin_made && out_made && good_made) || !testing.expect(t, place_programs(bin, "0.1.0", a)) {
			return
		}
		ws := ""
		switch kind {
		case .Unset:
		case .Missing: ws = strings.concatenate({good, "/absent"}, a) or_else ""
		case .Group_Access:
			testing.expect(t, os.chmod(good, {.Read_User, .Write_User, .Execute_User, .Read_Group, .Execute_Group}) == nil)
			ws = good
		case .Link, .Link_With_Slash:
			link := strings.concatenate({good, ".link"}, a) or_else ""
			testing.expect(t, os.symlink(good, link) == nil)
			ws = link if kind == .Link else strings.concatenate({link, "/"}, a) or_else ""
		case .Output: ws = out
		case .Input: ws = bin
		}
		x := Taken{t = t, a = a}
		args, _, parsed := parse_args({"archive", "--catalog", "packaging/homebrew/units.toml", "--unit", "noko", "--version", "0.1.0", "--bin-dir", bin, "--out-dir", out})
		testing.expect(t, parsed)
		args.workspace = ws
		code := run_archive(args, a, {data = &x, acquired = count_acquired, writing = count_write})
		testing.expectf(t, code == EXIT_FAILED, "%v: exit %d", kind, code)
		testing.expectf(t, x.hits == 0 && x.writes == 0, "%v: the workspace was used", kind)
		testing.expectf(t, count_entries(t, out, a) == 0, "%v: something was published", kind)
		testing.expectf(t, count_entries(t, good, a) == 0, "%v: something was left", kind)
		testing.expectf(t, count_entries(t, bin, a) == 2, "%v: the input changed", kind)
	}
}

@(private = "file")
Closes :: struct {
	failing:          Close_Site,
	nth:              int, // the call at that site that fails, 0 for none
	calls:            [Close_Site]int,
	launches, reaped: int,
}

@(private = "file")
fail_close :: proc(data: rawptr, site: Close_Site) -> bool {
	x := (^Closes)(data)
	x.calls[site] += 1
	return site == x.failing && x.calls[site] == x.nth
}

@(private = "file")
closes_launched :: proc(data: rawptr, stage: string) {
	(^Closes)(data).launches += 1
}

@(private = "file")
closes_reaped :: proc(data: rawptr) {
	(^Closes)(data).reaped += 1
}

// A failed close on matching bytes publishes nothing, is not retried, and every
// started program is still waited for.
@(test)
a_failed_close_publishes_nothing :: proc(t: ^testing.T) {
	if !testing.expect(t, FIXTURES != "", "build the fixtures and pass -define:RELEASE_FIXTURES=DIR") {
		return
	}
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	dir := private_directory(t, a)
	if dir == "" {
		return
	}
	defer os.remove_all(dir)

	Row :: struct {
		failing:       Close_Site,
		nth, launches: int,
	}
	// Two members are read back before and after each start, so the third
	// comparison is the first one after a program ran.
	rows := []Row{{.Compare, 1, 0}, {.Compare, 3, 1}, {.Output, 1, 1}, {.Null, 1, 1}, {.Null, 0, -1}}
	for row, i in rows {
		bin, bin_made := private_child(dir, fmt.aprintf("bin%d", i, allocator = a), a)
		out, out_made := private_child(dir, fmt.aprintf("out%d", i, allocator = a), a)
		ws, ws_made := private_child(dir, fmt.aprintf("ws%d", i, allocator = a), a)
		if !testing.expect(t, bin_made && out_made && ws_made) || !testing.expect(t, place_programs(bin, "0.1.0", a)) {
			return
		}
		x := Closes{failing = row.failing, nth = row.nth}
		args, _, parsed := parse_args({"archive", "--catalog", "packaging/homebrew/units.toml", "--unit", "noko", "--version", "0.1.0", "--bin-dir", bin, "--out-dir", out})
		testing.expect(t, parsed)
		args.workspace = ws
		code := run_archive(args, a, {data = &x, launched = closes_launched, reaped = closes_reaped, close_fails = fail_close})
		testing.expectf(t, x.reaped == x.launches, "row %d: %d started, %d reaped", i, x.launches, x.reaped)
		testing.expectf(t, count_entries(t, ws, a) == 0, "row %d: the workspace is not empty", i)
		if row.nth == 0 {
			testing.expectf(t, code == EXIT_OK, "row %d: exit %d", i, code)
			testing.expectf(t, x.launches >= 1, "row %d: nothing was started", i)
			testing.expectf(t, x.calls[.Null] == x.launches && x.calls[.Output] == x.launches && x.calls[.Compare] == 4 * x.launches, "row %d: %v", i, x.calls)
			testing.expectf(t, count_entries(t, out, a) == 2, "row %d: entries", i)
			continue
		}
		testing.expectf(t, code == EXIT_FAILED, "row %d: exit %d", i, code)
		testing.expectf(t, x.launches == row.launches, "row %d: %d started", i, x.launches)
		// The failed close is the last one at its site.
		testing.expectf(t, x.calls[row.failing] == row.nth, "row %d: %v", i, x.calls)
		testing.expectf(t, count_entries(t, out, a) == 0, "row %d: something was published", i)
	}
}
