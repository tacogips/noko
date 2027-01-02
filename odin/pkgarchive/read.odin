// Strict verification of an archive this package wrote. Every header, bound,
// expanded length and CRC is checked. General archive admission is out of scope.
package pkgarchive

import "core:c"
import "core:strings"

@(private)
get :: proc(buffer: []u8, at, width: int) -> u64 {
	value: u64
	for i in 0 ..< width {
		value |= u64(buffer[at + i]) << uint(8 * i)
	}
	return value
}

@(private)
read_exact :: proc(source: Source, offset: u64, into: []u8) -> bool {
	if offset > source.size || u64(len(into)) > source.size - offset {return false}
	return len(into) == 0 || source.read(source.data, offset, into)
}

@(private)
Directory :: struct {
	count, start, size: u64,
}

@(private)
read_end :: proc(source: Source, comment: u64 = 0) -> (d: Directory, ok: bool) {
	if source.size < END_SIZE || source.size - END_SIZE < comment {return}
	end_at := source.size - END_SIZE - comment
	record: [END_SIZE]u8
	if !read_exact(source, end_at, record[:]) {return}
	if get(record[:], 0, 4) != END_SIGNATURE || get(record[:], 4, 4) != 0 || get(record[:], 20, 2) != comment {return}
	count := get(record[:], 10, 2)
	if get(record[:], 8, 2) != count {return}
	d = {count, get(record[:], 16, 4), get(record[:], 12, 4)}
	limit := end_at
	if count == CLASSIC16 || d.start == CLASSIC32 || d.size == CLASSIC32 {
		if end_at < END64_SIZE + LOCATOR_SIZE {return d, false}
		wide: [END64_SIZE + LOCATOR_SIZE]u8
		limit = end_at - len(wide)
		if !read_exact(source, limit, wide[:]) {return d, false}
		if get(wide[:], 0, 4) != END64_SIGNATURE || get(wide[:], 4, 8) != END64_SIZE - 12 {return d, false}
		if get(wide[:], END64_SIZE, 4) != LOCATOR_SIGNATURE || get(wide[:], END64_SIZE + 8, 8) != limit {return d, false}
		if get(wide[:], 24, 8) != get(wide[:], 32, 8) {return d, false}
		d = {get(wide[:], 32, 8), get(wide[:], 48, 8), get(wide[:], 40, 8)}
	}
	return d, d.start <= limit && d.size == limit - d.start
}

// Entries in central order. Local records must be contiguous from offset zero
// and agree with their central records. Names are owned by the result.
read_entries :: proc(source: Source, max_entries: int, allocator := context.allocator) -> (entries: [dynamic]Entry, ok: bool) {
	entries = make([dynamic]Entry, allocator)
	d := read_end(source) or_return
	if d.count > u64(max_entries) {return}
	at := d.start
	position: u64
	for _ in 0 ..< d.count {
		header: [CENTRAL_SIZE]u8
		if !read_exact(source, at, header[:]) {return}
		h := header[:]
		method := get(h, 10, 2)
		if get(h, 0, 4) != CENTRAL_SIGNATURE || get(h, 8, 2) != UTF8_FLAG {return}
		if get(h, 12, 2) != 0 || get(h, 14, 2) != DOS_DATE || get(h, 32, 2) != 0 || get(h, 34, 2) != 0 {return}
		e := Entry {
			crc        = u32(get(h, 16, 4)),
			compressed = get(h, 20, 4),
			size       = get(h, 24, 4),
			offset     = get(h, 42, 4),
		}
		name_length := int(get(h, 28, 2))
		extra_length := int(get(h, 30, 2))
		external := u32(get(h, 38, 4))
		unix := external >> 16
		e.directory = unix & 0o170000 == TYPE_DIRECTORY
		e.mode = unix & 0o777
		if !e.directory && unix & 0o170000 != TYPE_REGULAR {return}
		if (external & DOS_DIRECTORY != 0) != e.directory || method != (0 if e.directory else Z_DEFLATED) {return}
		if name_length == 0 || (extra_length != 0 && extra_length != OFFSET_EXTRA) {return}
		rest := make([]u8, name_length + extra_length, context.temp_allocator)
		if len(rest) != name_length + extra_length || !read_exact(source, at + CENTRAL_SIZE, rest) {return}
		if (e.offset == CLASSIC32) != (extra_length == OFFSET_EXTRA) {return}
		if extra_length == OFFSET_EXTRA {
			x := rest[name_length:]
			if get(x, 0, 2) != 1 || get(x, 2, 2) != 8 {return}
			e.offset = get(x, 4, 8)
		}
		wire := rest[:name_length]
		if e.directory {
			if wire[len(wire) - 1] != '/' || e.size != 0 || e.compressed != 0 || e.crc != 0 {return}
		}
		if e.offset != position {return}
		local: [LOCAL_SIZE]u8
		if !read_exact(source, position, local[:]) {return}
		l := local[:]
		if get(l, 0, 4) != LOCAL_SIGNATURE || get(l, 6, 2) != UTF8_FLAG || get(l, 8, 2) != method {return}
		if get(l, 10, 2) != 0 || get(l, 12, 2) != DOS_DATE || get(l, 28, 2) != 0 {return}
		if u32(get(l, 14, 4)) != e.crc || get(l, 18, 4) != e.compressed || get(l, 22, 4) != e.size {return}
		if int(get(l, 26, 2)) != name_length {return}
		local_name := make([]u8, name_length, context.temp_allocator)
		if len(local_name) != name_length || !read_exact(source, position + LOCAL_SIZE, local_name) {return}
		if string(local_name) != string(wire) {return}
		position += LOCAL_SIZE + u64(name_length) + e.compressed
		if position > d.start {return}
		trimmed := wire[:name_length - 1] if e.directory else wire
		name, err := strings.clone(string(trimmed), allocator)
		if err != nil {return}
		e.name = name
		if _, failed := append(&entries, e); failed != nil {
			delete(name, allocator)
			return
		}
		at += CENTRAL_SIZE + u64(name_length + extra_length)
	}
	return entries, position == d.start && at == d.start + d.size
}

entries_destroy :: proc(entries: [dynamic]Entry) {
	for e in entries {delete(e.name, entries.allocator)}
	delete(entries)
}

// Receives expanded content in order.
Consumer :: struct {
	data:    rawptr,
	consume: proc(data: rawptr, chunk: []u8) -> bool,
}

// Expand one file entry, requiring the exact compressed length, expanded
// length and CRC. Bytes already consumed are untrusted until this returns true.
extract :: proc(source: Source, e: Entry, to: Consumer) -> bool {
	if e.directory {return false}
	at := e.offset + LOCAL_SIZE + u64(len(e.name))
	return expand(source, at, e.compressed, e.size, e.crc, to)
}

// Inflate one raw deflate stream that starts at `at`.
@(private)
expand :: proc(source: Source, at, compressed, size: u64, crc: u32, to: Consumer) -> bool {
	at := at
	stream: Z_Stream
	if inflateInit2_(&stream, RAW_WINDOW_BITS, zlibVersion(), size_of(Z_Stream)) != Z_OK {return false}
	defer inflateEnd(&stream)
	input, output: [CHUNK]u8
	left := compressed
	produced: u64
	seen: u32
	for {
		if stream.avail_in == 0 && left > 0 {
			count := int(min(left, CHUNK))
			if !read_exact(source, at, input[:count]) {return false}
			at += u64(count)
			left -= u64(count)
			stream.next_in = raw_data(input[:])
			stream.avail_in = c.uint(count)
		}
		stream.next_out = raw_data(output[:])
		stream.avail_out = CHUNK
		status := inflate(&stream, Z_NO_FLUSH)
		if status != Z_OK && status != Z_STREAM_END {return false}
		count := CHUNK - int(stream.avail_out)
		produced += u64(count)
		if produced > size {return false}
		seen = crc_update(seen, output[:count])
		if count > 0 && !to.consume(to.data, output[:count]) {return false}
		if status == Z_STREAM_END {break}
		if count == 0 && stream.avail_in == 0 && left == 0 {return false}
	}
	return stream.avail_in == 0 && left == 0 && produced == size && seen == crc
}
