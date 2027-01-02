#+test
package pkgarchive

import "core:slice"
import "core:testing"

// Real `git archive` output (git 2.56). Expected values come from Python's
// zipfile, not from this reader.
@(private = "file")
FIXTURE := #load("testdata/git_archive.zip")

@(private = "file")
REVISION :: "658473b8500678b22c5bf25978573e379c074f8b"

// Offsets in the fixture: records of the central directory and the end record.
@(private = "file")
CENTRAL_FIRST :: 373
@(private = "file")
CENTRAL_TEXT :: 693
@(private = "file")
CENTRAL_LAST :: 765
@(private = "file")
END_AT :: 835
@(private = "file")
COMMENT_AT :: 857

@(private = "file")
Bytes :: struct {
	bytes: []u8,
}

@(private = "file")
bytes_read :: proc(data: rawptr, offset: u64, into: []u8) -> bool {
	b := (^Bytes)(data)
	if offset > u64(len(b.bytes)) || u64(len(into)) > u64(len(b.bytes)) - offset {return false}
	copy(into, b.bytes[int(offset):])
	return true
}

@(private = "file")
over :: proc(b: ^Bytes) -> Source {
	return {b, bytes_read, u64(len(b.bytes))}
}

@(private = "file")
gather :: proc(data: rawptr, chunk: []u8) -> bool {
	_, err := append((^[dynamic]u8)(data), ..chunk)
	return err == nil
}

@(private = "file")
open_fixture :: proc(b: ^Bytes, path: string, max_entries := 100) -> (Git_Archive, Git_Status) {
	return read_git_archive(over(b), path, max_entries, context.allocator, context.allocator)
}

@(test)
git_archive_selects_one_folder :: proc(t: ^testing.T) {
	testing.expect_value(t, len(FIXTURE), 897)
	b := Bytes{FIXTURE}
	sub, status := open_fixture(&b, "pkg/sub")
	defer git_archive_destroy(&sub)
	testing.expect_value(t, status, Git_Status.Ok)
	testing.expect_value(t, sub.revision, REVISION)
	testing.expect_value(t, len(sub.entries), 2)
	if len(sub.entries) != 2 {return}
	text, run := sub.entries[0], sub.entries[1]
	testing.expect(t, text.name == "a.txt" && text.size == 41 && !text.stored && !text.executable && !text.directory)
	testing.expect(t, run.name == "run" && run.size == 10 && run.stored && run.executable && !run.directory)
	wanted := []string{"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n", "#!/bin/sh\n"}
	for e, i in sub.entries {
		content := make([dynamic]u8)
		defer delete(content)
		testing.expect(t, extract_git(over(&b), e, {&content, gather}))
		testing.expect_value(t, string(content[:]), wanted[i])
	}

	wide, wide_status := open_fixture(&b, "pkg")
	defer git_archive_destroy(&wide)
	testing.expect_value(t, wide_status, Git_Status.Ok)
	names := make([dynamic]string)
	defer delete(names)
	for e in wide.entries {append(&names, e.name)}
	testing.expect(t, slice.equal(names[:], []string{"sub", "sub/a.txt", "sub/run"}))

	for path in ([]string{"absent", "pkg/su"}) {
		none, none_status := open_fixture(&b, path)
		defer git_archive_destroy(&none)
		testing.expect_value(t, none_status, Git_Status.Ok)
		testing.expect_value(t, len(none.entries), 0)
	}
}

@(test)
git_archive_refuses_links_and_foreign_layouts :: proc(t: ^testing.T) {
	b := Bytes{FIXTURE}
	for path in ([]string{"", "other", "other/l/x", "pkg/sub/run/x"}) {
		result, status := open_fixture(&b, path)
		testing.expectf(t, status == .Unsafe && len(result.entries) == 0 && result.revision == "", "%q: %v", path, status)
		git_archive_destroy(&result)
	}
	limited, status := open_fixture(&b, "pkg/sub", 1)
	testing.expect_value(t, status, Git_Status.Too_Large)
	git_archive_destroy(&limited)

	Change :: struct {
		at:    int,
		value: u8,
	}
	changes := []Change {
		{COMMENT_AT, 'G'},
		{END_AT + 20, 39},
		{CENTRAL_FIRST + 8, FIXTURE[CENTRAL_FIRST + 8] | 1}, // encryption
		{CENTRAL_FIRST + 10, 9}, // method
		{CENTRAL_LAST + CENTRAL_SIZE, 's'}, // another wrapper folder
		{END_AT, FIXTURE[END_AT] ~ 1},
	}
	for change in changes {
		copied := slice.clone(FIXTURE)
		defer delete(copied)
		copied[change.at] = change.value
		damaged := Bytes{copied}
		result, refused := open_fixture(&damaged, "pkg/sub")
		testing.expectf(t, refused == .Invalid, "byte %d: %v", change.at, refused)
		git_archive_destroy(&result)
	}

	copied := slice.clone(FIXTURE)
	defer delete(copied)
	copied[CENTRAL_TEXT + 16] ~= 1
	wrong := Bytes{copied}
	result, read := open_fixture(&wrong, "pkg/sub")
	defer git_archive_destroy(&result)
	testing.expect_value(t, read, Git_Status.Ok)
	if len(result.entries) != 2 {return}
	content := make([dynamic]u8)
	defer delete(content)
	testing.expect(t, !extract_git(over(&wrong), result.entries[0], {&content, gather}))
}

@(test)
git_archive_survives_every_damage :: proc(t: ^testing.T) {
	for length in 0 ..< len(FIXTURE) {
		cut := Bytes{FIXTURE[:length]}
		result, status := open_fixture(&cut, "pkg/sub")
		testing.expectf(t, status != .Ok, "truncated to %d", length)
		git_archive_destroy(&result)
	}
	copied := slice.clone(FIXTURE)
	defer delete(copied)
	content := make([dynamic]u8)
	defer delete(content)
	for at in 0 ..< len(FIXTURE) {
		for mask in ([]u8{0x01, 0x80, 0xff}) {
			copied[at] = FIXTURE[at] ~ mask
			damaged := Bytes{copied}
			result, status := open_fixture(&damaged, "pkg/sub")
			if status == .Ok {
				for e in result.entries {
					clear(&content)
					if !e.directory && extract_git(over(&damaged), e, {&content, gather}) {
						testing.expectf(t, u64(len(content)) == e.size, "byte %d mask %x", at, mask)
					}
				}
			}
			git_archive_destroy(&result)
		}
		copied[at] = FIXTURE[at]
	}
}
