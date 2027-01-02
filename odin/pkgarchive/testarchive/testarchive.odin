// Package archives for tests: built by the real writer into memory, and the
// entry lists that every host must refuse before it extracts anything.
package testarchive

import "base:runtime"
import zip ".."

Item :: struct {
	name, text: string,
	directory:  bool,
}

// Entries to add to an otherwise admitted package, and the refusal they cause.
Conflict :: struct {
	name:  string,
	items: [2]Item,
	want:  string,
}

CONFLICTS :: [5]Conflict {
	{"repeated folder", {{name = "pkg/extra", directory = true}, {name = "pkg/extra", directory = true}}, "unsafe package archive path"},
	{"folder case alias", {{name = "pkg/Sub/one", text = "1"}, {name = "pkg/sub/two", text = "2"}}, "duplicate normalized package path"},
	{"folder Unicode alias", {{name = "pkg/caf\u00e9/one", text = "1"}, {name = "pkg/cafe\u0301/two", text = "2"}}, "duplicate normalized package path"},
	{"wrapper case alias", {{name = "PKG/one", text = "1"}, {name = "PKG/two", text = "2"}}, "duplicate normalized package path"},
	{"file and folder", {{name = "pkg/both", text = "1"}, {name = "pkg/both/inner", text = "2"}}, "duplicate normalized package path"},
}

@(private)
Memory :: struct {
	bytes:     [dynamic]u8,
	allocator: runtime.Allocator,
}

@(private)
append_bytes :: proc(data: rawptr, chunk: []u8) -> bool {
	m := (^Memory)(data)
	added, error := append(&m.bytes, ..chunk)
	return added == len(chunk) && error == nil
}

@(private)
patch_bytes :: proc(data: rawptr, offset: u64, chunk: []u8) -> bool {
	m := (^Memory)(data)
	if offset > u64(len(m.bytes)) || u64(len(chunk)) > u64(len(m.bytes)) - offset {return false}
	copy(m.bytes[offset:], chunk)
	return true
}

@(private)
read_text :: proc(data: rawptr, offset: u64, into: []u8) -> bool {
	text := (^string)(data)^
	if offset > u64(len(text)) || u64(len(into)) > u64(len(text)) - offset {return false}
	copy(into, text[offset:])
	return true
}

// The archive of base and then extra, in that order. An empty name is skipped.
// The bytes live in allocator.
build :: proc(base, extra: []Item, allocator := context.allocator) -> (archive: []u8, ok: bool) {
	memory := Memory{allocator = allocator}
	memory.bytes = make([dynamic]u8, allocator)
	w: zip.Writer
	zip.writer_init(&w, {&memory, append_bytes, patch_bytes}, allocator)
	defer zip.writer_destroy(&w)
	for items in ([2][]Item{base, extra}) {
		for item in items {
			if item.name == "" {continue}
			if item.directory {
				zip.add_directory(&w, item.name, 0o755) or_return
				continue
			}
			text := item.text
			// lifetime: text outlives the call that reads it.
			zip.add_file(&w, item.name, 0o644, {&text, read_text, u64(len(text))}) or_return
		}
	}
	zip.writer_finish(&w) or_return
	return memory.bytes[:], true
}
