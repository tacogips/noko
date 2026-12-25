#+test
package pkgarchive

import "core:testing"

@(private = "file")
Memory :: struct {
	bytes: [dynamic]u8,
}

@(private = "file")
memory_write :: proc(data: rawptr, bytes: []u8) -> bool {
	_, err := append(&(^Memory)(data).bytes, ..bytes)
	return err == nil
}

@(private = "file")
memory_patch :: proc(data: rawptr, offset: u64, bytes: []u8) -> bool {
	m := (^Memory)(data)
	if offset + u64(len(bytes)) > u64(len(m.bytes)) {return false}
	copy(m.bytes[int(offset):], bytes)
	return true
}

@(private = "file")
memory_read :: proc(data: rawptr, offset: u64, into: []u8) -> bool {
	m := (^Memory)(data)
	copy(into, m.bytes[int(offset):])
	return true
}

@(private = "file")
sink :: proc(m: ^Memory) -> Sink {
	return {m, memory_write, memory_patch}
}

@(private = "file")
source :: proc(m: ^Memory) -> Source {
	return {m, memory_read, u64(len(m.bytes))}
}

@(private = "file")
collect :: proc(data: rawptr, chunk: []u8) -> bool {
	return memory_write(data, chunk)
}

@(test)
round_trip_keeps_modes_and_rejects_damage :: proc(t: ^testing.T) {
	content: Memory
	defer delete(content.bytes)
	for i in 0 ..< 3 * CHUNK + 7 {append(&content.bytes, u8(i * 31 % 251))}
	empty: Memory
	archive: Memory
	defer delete(archive.bytes)
	w: Writer
	writer_init(&w, sink(&archive))
	defer writer_destroy(&w)
	testing.expect(t, add_directory(&w, "dir", 0o755))
	testing.expect(t, add_file(&w, "dir/big", 0o755, source(&content)))
	testing.expect(t, add_file(&w, "empty", 0o644, source(&empty)))
	testing.expect(t, writer_finish(&w))

	entries, ok := read_entries(source(&archive), 10)
	defer entries_destroy(entries)
	testing.expect(t, ok)
	testing.expect_value(t, len(entries), 3)
	if len(entries) != 3 {return}
	testing.expect(t, entries[0].directory)
	testing.expect_value(t, entries[0].name, "dir")
	testing.expect_value(t, entries[1].mode, u32(0o755))
	testing.expect_value(t, entries[2].size, u64(0))
	out: Memory
	defer delete(out.bytes)
	testing.expect(t, extract(source(&archive), entries[1], {&out, collect}))
	testing.expect_value(t, string(out.bytes[:]), string(content.bytes[:]))
	testing.expect(t, extract(source(&archive), entries[2], {&out, collect}))

	// A wrong CRC and a damaged local header must each be refused.
	wrong := entries[1]
	wrong.crc ~= 1
	clear(&out.bytes)
	testing.expect(t, !extract(source(&archive), wrong, {&out, collect}))
	archive.bytes[14] ~= 1
	damaged, accepted := read_entries(source(&archive), 10)
	defer entries_destroy(damaged)
	testing.expect(t, !accepted)
}

@(test)
zip64_count_boundary_reopens :: proc(t: ^testing.T) {
	archive: Memory
	defer delete(archive.bytes)
	w: Writer
	writer_init(&w, sink(&archive))
	defer writer_destroy(&w)
	for _ in 0 ..< CLASSIC16 {
		if !add_directory(&w, "d", 0o700) {testing.fail(t)}
	}
	testing.expect(t, writer_finish(&w))
	// Sentinel counts in the classic record and the true count in ZIP64.
	tail := archive.bytes[len(archive.bytes) - END_SIZE:]
	testing.expect_value(t, get(tail, 10, 2), u64(CLASSIC16))
	entries, ok := read_entries(source(&archive), CLASSIC16)
	defer entries_destroy(entries)
	testing.expect(t, ok)
	testing.expect_value(t, len(entries), CLASSIC16)
	short, accepted := read_entries(source(&archive), CLASSIC16 - 1)
	defer entries_destroy(short)
	testing.expect(t, !accepted)
}

@(test)
zip64_offsets_use_the_central_extra_field :: proc(t: ^testing.T) {
	record: Memory
	defer delete(record.bytes)
	w: Writer
	writer_init(&w, sink(&record))
	defer writer_destroy(&w)
	far := u64(CLASSIC32) + 1
	testing.expect(t, emit_central(&w, {name = "asset", size = 8, compressed = 8, crc = 7, offset = far}))
	testing.expect_value(t, len(record.bytes), CENTRAL_SIZE + 5 + OFFSET_EXTRA)
	testing.expect_value(t, get(record.bytes[:], 42, 4), u64(CLASSIC32))
	testing.expect_value(t, get(record.bytes[:], 30, 2), u64(OFFSET_EXTRA))
	testing.expect_value(t, get(record.bytes[:], CENTRAL_SIZE + 9, 8), far)
	testing.expect_value(t, get(record.bytes[:], 20, 4), u64(8))
}
