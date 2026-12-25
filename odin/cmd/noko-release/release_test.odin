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

// A new directory only this user can use.
@(private = "file")
private_child :: proc(t: ^testing.T, parent, name: string, a: mem.Allocator) -> string {
	path := strings.concatenate({parent, "/", name}, a) or_else ""
	err := os.make_directory(path, {.Read_User, .Write_User, .Execute_User})
	testing.expectf(t, err == nil, "%s: %v", name, err)
	return path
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

// Puts both programs of a fixture variant into bin, as new executable files.
@(private = "file")
place_programs :: proc(t: ^testing.T, bin, variant: string, a: mem.Allocator) -> bool {
	for program in ([]string{"noko", "noko-storage"}) {
		source := strings.concatenate({FIXTURES, "/", variant, "/", program}, a) or_else ""
		target := strings.concatenate({bin, "/", program}, a) or_else ""
		data, err := os.read_entire_file(source, a)
		os.remove(target)
		if !testing.expectf(t, err == nil && write_new(target, data, {.Read_User, .Write_User, .Execute_User}), "cannot place %s", source) {
			return false
		}
	}
	return true
}

// After the capture: every input name now holds another program, or none.
@(private = "file")
swap_inputs :: proc(data: rawptr) {
	swap := (^Swap)(data)
	swap.called += 1
	for program in ([]string{"noko", "noko-storage"}) {
		buffer: [2048]u8
		target := fmt.bprintf(buffer[:], "%s/%s", swap.bin, program)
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
		ws := private_child(t, dir, fmt.aprintf("ws%d", i, allocator = a), a)
		if !testing.expect(t, os.make_directory(bin) == nil && os.make_directory(out) == nil) ||
		   !place_programs(t, bin, row.captured, a) {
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
}

@(private = "file")
keep_sentinel :: proc(x: ^Interference, path, content: string) {
	testing.expect(x.t, write_new(path, transmute([]u8)content, {.Read_User, .Write_User, .Execute_User}))
	info, err := os.lstat(path, x.a)
	testing.expectf(x.t, err == nil, "stat: %v", err)
	x.kept = path
	x.inode, x.device = u128(info.inode), u128(info.device)
}

// Moves the stage aside and puts a directory of another owner at its name,
// holding programs that answer with the wanted version.
@(private = "file")
take_stage_name :: proc(x: ^Interference, stage: string) {
	x.hits += 1
	x.stage = strings.clone(stage, x.a)
	x.moved = strings.concatenate({stage, ".moved"}, x.a)
	testing.expect(x.t, os.rename(stage, x.moved) == nil)
	testing.expect(x.t, os.make_directory(x.stage) == nil)
	place_programs(x.t, x.stage, "0.1.0", x.a)
	keep_sentinel(x, strings.concatenate({x.stage, "/sentinel"}, x.a), SENTINEL)
}

@(private = "file")
on_writing :: proc(data: rawptr, stage, name: string) {
	x := (^Interference)(data)
	if x.what == .Stage_During_Partial_Write && x.hits == 0 {take_stage_name(x, stage)}
}

@(private = "file")
on_staged :: proc(data: rawptr, stage: string) {
	x := (^Interference)(data)
	#partial switch x.what {
	case .Stage_Before_Launch:
		take_stage_name(x, stage)
	case .Member_Replaced:
		x.hits += 1
		x.stage = strings.clone(stage, x.a)
		member := strings.concatenate({stage, "/noko"}, x.a)
		testing.expect(x.t, os.remove(member) == nil)
		keep_sentinel(x, member, SENTINEL)
	case .Unexpected_Child:
		x.hits += 1
		x.stage = strings.clone(stage, x.a)
		keep_sentinel(x, strings.concatenate({stage, "/unexpected"}, x.a), SENTINEL)
	}
}

@(private = "file")
on_launched :: proc(data: rawptr, stage: string) {
	x := (^Interference)(data)
	x.launches += 1
	if x.what == .Stage_During_Probe && x.hits == 0 {take_stage_name(x, stage)}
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
		ws := private_child(t, dir, fmt.aprintf("ws-%v", what, allocator = a), a)
		if !testing.expect(t, os.make_directory(bin) == nil && os.make_directory(out) == nil) ||
		   !place_programs(t, bin, variant, a) {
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
	bin := private_child(t, dir, "bin", a)
	out := private_child(t, dir, "out", a)
	ws := private_child(t, dir, "ws", a)
	// The wanted version: an adopted directory would let the command succeed.
	if !place_programs(t, bin, "0.1.0", a) {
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
		bin := private_child(t, dir, fmt.aprintf("bin-%v", kind, allocator = a), a)
		out := private_child(t, dir, fmt.aprintf("out-%v", kind, allocator = a), a)
		good := private_child(t, dir, fmt.aprintf("ws-%v", kind, allocator = a), a)
		if !place_programs(t, bin, "0.1.0", a) {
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
