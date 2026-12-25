#+test
package main

import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strings"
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

// The names in `dir`, which shows that no temporary file is left.
@(private = "file")
count_entries :: proc(t: ^testing.T, dir: string, a: mem.Allocator) -> int {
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
recording_disk :: proc(r: ^Recorded) -> Disk {
	return {
		data = r,
		make_directory = proc(data: rawptr, path: string) -> bool {return record(data, path)},
		create = proc(data: rawptr, path: string, content: []u8) -> bool {return record(data, path)},
		rename = proc(data: rawptr, from, to: string) -> bool {return record(data, from, to)},
		remove = proc(data: rawptr, path: string) -> bool {return record(data, path)},
		// Reading a fixture changes nothing, so its path is not checked.
		load = proc(data: rawptr, path: string) -> ([]u8, bool) {return nil, record(data)},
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
	called:       int,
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
		if !joined {return}
		os.remove(target)
		if swap.remove {
			continue
		}
		source_buffer: [2048]u8
		source := fmt.bprintf(source_buffer[:], "%s/%s/%s", FIXTURES, swap.variant, program)
		if content, err := os.read_entire_file(source, context.temp_allocator); err == nil {
			write_new(target, content, {.Read_User, .Write_User, .Execute_User})
		}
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
	}
	rows := []Row{
		// The wrong version was captured: the right one appearing later is not used.
		{captured = "0.2.0", later = "0.1.0", code = EXIT_FAILED, entries = 0},
		{captured = "0.1.0", later = "0.2.0", code = EXIT_OK, entries = 2},
		// This program answers only when its sibling is beside the program started.
		{captured = "sibling", remove = true, code = EXIT_OK, entries = 2},
	}
	for row, i in rows {
		bin := fmt.aprintf("%s/bin%d", dir, i, allocator = a)
		out := fmt.aprintf("%s/out%d", dir, i, allocator = a)
		ws, ws_made := private_child(dir, fmt.aprintf("ws%d", i, allocator = a), a)
		if !testing.expect(t, ws_made && os.make_directory(bin) == nil && os.make_directory(out) == nil) ||
		   !testing.expect(t, place_programs(bin, row.captured, a)) {
			return
		}
		swap := Swap{bin = bin, variant = row.later, remove = row.remove}
		args, _, parsed := parse_args({"archive", "--catalog", "packaging/homebrew/units.toml", "--unit", "noko", "--version", "0.1.0", "--bin-dir", bin, "--out-dir", out})
		testing.expect(t, parsed)
		args.workspace = ws
		code := run_archive(args, a, {data = &swap, call = swap_inputs})
		testing.expectf(t, code == row.code, "row %d: exit %d", i, code)
		testing.expect_value(t, swap.called, 1)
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
