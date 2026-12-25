#+test
package main

import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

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
