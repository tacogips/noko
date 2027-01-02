// Package pkgarchive writes and verifies the ZIP layout of `.nokopkg` files:
// stored directories, level 6 raw DEFLATE files, UTF-8 names, the DOS epoch,
// Unix modes and ZIP64 records at the classic sentinels. It performs no file
// I/O of its own. Callers give byte streams and keep ownership of them.
package pkgarchive

import "core:c"
import "core:strings"

CHUNK :: 32 * 1024

@(private)
LOCAL_SIGNATURE :: 0x04034b50
@(private)
CENTRAL_SIGNATURE :: 0x02014b50
@(private)
END_SIGNATURE :: 0x06054b50
@(private)
END64_SIGNATURE :: 0x06064b50
@(private)
LOCATOR_SIGNATURE :: 0x07064b50
@(private)
LOCAL_SIZE :: 30
@(private)
CENTRAL_SIZE :: 46
@(private)
END_SIZE :: 22
@(private)
END64_SIZE :: 56
@(private)
LOCATOR_SIZE :: 20
@(private)
UTF8_FLAG :: 1 << 11
@(private)
DOS_DATE :: 33 // 1980-01-01
@(private)
CLASSIC16 :: 0xffff
@(private)
CLASSIC32 :: 0xffff_ffff
@(private)
OFFSET_EXTRA :: 12
@(private)
TYPE_DIRECTORY :: 0o040000
@(private)
TYPE_REGULAR :: 0o100000
@(private)
DOS_DIRECTORY :: 16

// Sequential output with one kind of backward patch.
Sink :: struct {
	data:  rawptr,
	write: proc(data: rawptr, bytes: []u8) -> bool,
	patch: proc(data: rawptr, offset: u64, bytes: []u8) -> bool,
}

// Exact random access reads. A short read is a failure.
Source :: struct {
	data: rawptr,
	read: proc(data: rawptr, offset: u64, into: []u8) -> bool,
	size: u64,
}

Entry :: struct {
	name:             string, // without the trailing slash of directories
	mode:             u32, // the nine permission bits
	directory:        bool,
	size, compressed: u64,
	crc:              u32,
	offset:           u64,
}

Writer :: struct {
	sink:    Sink,
	offset:  u64,
	entries: [dynamic]Entry,
}

@(private)
put :: proc(buffer: []u8, at: ^int, value: u64, width: int) {
	for i in 0 ..< width {
		buffer[at^ + i] = u8(value >> uint(8 * i))
	}
	at^ += width
}

@(private)
emit :: proc(w: ^Writer, bytes: []u8) -> bool {
	if len(bytes) == 0 {return true}
	if !w.sink.write(w.sink.data, bytes) {return false}
	w.offset += u64(len(bytes))
	return true
}

writer_init :: proc(w: ^Writer, sink: Sink, allocator := context.allocator) {
	w.sink = sink
	w.offset = 0
	w.entries = make([dynamic]Entry, allocator)
}

// Entry names are clones owned by the allocator of writer_init.
writer_destroy :: proc(w: ^Writer) {
	for e in w.entries {delete(e.name, w.entries.allocator)}
	delete(w.entries)
}

@(private)
wire_name_length :: proc(e: Entry) -> int {
	return len(e.name) + (1 if e.directory else 0)
}

@(private)
emit_name :: proc(w: ^Writer, e: Entry) -> bool {
	if !emit(w, transmute([]u8)e.name) {return false}
	slash := [1]u8{'/'}
	return !e.directory || emit(w, slash[:])
}

@(private)
emit_local :: proc(w: ^Writer, e: Entry) -> bool {
	header: [LOCAL_SIZE]u8
	at := 0
	put(header[:], &at, LOCAL_SIGNATURE, 4)
	put(header[:], &at, 20, 2)
	put(header[:], &at, UTF8_FLAG, 2)
	put(header[:], &at, 0 if e.directory else Z_DEFLATED, 2)
	put(header[:], &at, 0, 2)
	put(header[:], &at, DOS_DATE, 2)
	put(header[:], &at, 0, 4) // CRC and compressed size are patched later
	put(header[:], &at, 0, 4)
	put(header[:], &at, e.size, 4)
	put(header[:], &at, u64(wire_name_length(e)), 2)
	put(header[:], &at, 0, 2)
	return emit(w, header[:]) && emit_name(w, e)
}

@(private)
admits :: proc(name: string, size: u64) -> bool {
	return len(name) > 0 && len(name) < CLASSIC16 && size < CLASSIC32
}

add_directory :: proc(w: ^Writer, name: string, mode: u32) -> bool {
	if !admits(name, 0) {return false}
	owned, err := strings.clone(name, w.entries.allocator)
	if err != nil {return false}
	e := Entry{name = owned, mode = mode & 0o777, directory = true, offset = w.offset}
	if _, failed := append(&w.entries, e); failed != nil {
		delete(owned, w.entries.allocator)
		return false
	}
	return emit_local(w, e)
}

// Deflate everything the stream holds for the given flush mode.
@(private)
drain :: proc(w: ^Writer, stream: ^Z_Stream, flush: c.int, produced: ^u64) -> bool {
	out: [CHUNK]u8
	for {
		stream.next_out = raw_data(out[:])
		stream.avail_out = CHUNK
		status := deflate(stream, flush)
		if status != Z_OK && status != Z_STREAM_END && status != Z_BUF_ERROR {return false}
		count := CHUNK - int(stream.avail_out)
		if !emit(w, out[:count]) {return false}
		produced^ += u64(count)
		if status == Z_STREAM_END {return true}
		if stream.avail_out != 0 {
			return flush == Z_NO_FLUSH && stream.avail_in == 0
		}
	}
}

// Stream exactly content.size bytes of one regular file.
add_file :: proc(w: ^Writer, name: string, mode: u32, content: Source) -> bool {
	if !admits(name, content.size) {return false}
	owned, err := strings.clone(name, w.entries.allocator)
	if err != nil {return false}
	e := Entry{name = owned, mode = mode & 0o777, size = content.size, offset = w.offset}
	index := len(w.entries)
	if _, failed := append(&w.entries, e); failed != nil {
		delete(owned, w.entries.allocator)
		return false
	}
	if !emit_local(w, e) {return false}
	stream: Z_Stream
	if deflateInit2_(&stream, LEVEL, Z_DEFLATED, RAW_WINDOW_BITS, MEMORY_LEVEL, 0, zlibVersion(), size_of(Z_Stream)) != Z_OK {
		return false
	}
	defer deflateEnd(&stream)
	input: [CHUNK]u8
	done, produced: u64
	crc: u32
	for done < content.size {
		count := int(min(content.size - done, CHUNK))
		if !content.read(content.data, done, input[:count]) {return false}
		crc = crc_update(crc, input[:count])
		stream.next_in = raw_data(input[:])
		stream.avail_in = c.uint(count)
		if !drain(w, &stream, Z_NO_FLUSH, &produced) {return false}
		done += u64(count)
	}
	stream.avail_in = 0
	if !drain(w, &stream, Z_FINISH, &produced) {return false}
	if produced >= CLASSIC32 {return false}
	patch: [8]u8
	at := 0
	put(patch[:], &at, u64(crc), 4)
	put(patch[:], &at, produced, 4)
	if !w.sink.patch(w.sink.data, e.offset + 14, patch[:]) {return false}
	w.entries[index].crc = crc
	w.entries[index].compressed = produced
	return true
}

@(private)
emit_central :: proc(w: ^Writer, e: Entry) -> bool {
	wide := e.offset >= CLASSIC32
	version: u64 = 45 if wide else 20
	kind: u32 = TYPE_DIRECTORY if e.directory else TYPE_REGULAR
	external := (kind | e.mode) << 16
	if e.directory {external |= DOS_DIRECTORY}
	header: [CENTRAL_SIZE]u8
	at := 0
	put(header[:], &at, CENTRAL_SIGNATURE, 4)
	put(header[:], &at, 0x0300 | version, 2)
	put(header[:], &at, version, 2)
	put(header[:], &at, UTF8_FLAG, 2)
	put(header[:], &at, 0 if e.directory else Z_DEFLATED, 2)
	put(header[:], &at, 0, 2)
	put(header[:], &at, DOS_DATE, 2)
	put(header[:], &at, u64(e.crc), 4)
	put(header[:], &at, e.compressed, 4)
	put(header[:], &at, e.size, 4)
	put(header[:], &at, u64(wire_name_length(e)), 2)
	put(header[:], &at, OFFSET_EXTRA if wide else 0, 2)
	put(header[:], &at, 0, 2) // comment
	put(header[:], &at, 0, 2) // disk
	put(header[:], &at, 0, 2) // internal attributes
	put(header[:], &at, u64(external), 4)
	put(header[:], &at, CLASSIC32 if wide else e.offset, 4)
	if !emit(w, header[:]) || !emit_name(w, e) {return false}
	if !wide {return true}
	extra: [OFFSET_EXTRA]u8
	n := 0
	put(extra[:], &n, 1, 2)
	put(extra[:], &n, 8, 2)
	put(extra[:], &n, e.offset, 8)
	return emit(w, extra[:])
}

@(private)
emit_end :: proc(w: ^Writer, count, start, size: u64) -> bool {
	if count >= CLASSIC16 || start >= CLASSIC32 || size >= CLASSIC32 {
		at64 := w.offset
		record: [END64_SIZE + LOCATOR_SIZE]u8
		at := 0
		put(record[:], &at, END64_SIGNATURE, 4)
		put(record[:], &at, END64_SIZE - 12, 8)
		put(record[:], &at, 0x032d, 2)
		put(record[:], &at, 45, 2)
		put(record[:], &at, 0, 4)
		put(record[:], &at, 0, 4)
		put(record[:], &at, count, 8)
		put(record[:], &at, count, 8)
		put(record[:], &at, size, 8)
		put(record[:], &at, start, 8)
		put(record[:], &at, LOCATOR_SIGNATURE, 4)
		put(record[:], &at, 0, 4)
		put(record[:], &at, at64, 8)
		put(record[:], &at, 1, 4)
		if !emit(w, record[:]) {return false}
	}
	record: [END_SIZE]u8
	at := 0
	put(record[:], &at, END_SIGNATURE, 4)
	put(record[:], &at, 0, 2)
	put(record[:], &at, 0, 2)
	put(record[:], &at, min(count, CLASSIC16), 2)
	put(record[:], &at, min(count, CLASSIC16), 2)
	put(record[:], &at, min(size, CLASSIC32), 4)
	put(record[:], &at, min(start, CLASSIC32), 4)
	put(record[:], &at, 0, 2)
	return emit(w, record[:])
}

writer_finish :: proc(w: ^Writer) -> bool {
	start := w.offset
	for e in w.entries {
		if !emit_central(w, e) {return false}
	}
	return emit_end(w, u64(len(w.entries)), start, w.offset - start)
}
