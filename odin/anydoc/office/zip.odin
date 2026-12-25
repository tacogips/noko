package anydoc_office

import "base:runtime"
import "core:compress"
import "core:compress/deflate"
import "core:hash"
import "core:io"
import "core:slice"
import "core:unicode/utf8"
import anydoc ".."

@(private)
Part :: struct {
	name:                             string, // borrows the input
	number:                           u64,
	method:                           u16,
	crc, compressed, inflated, local: u32,
}

@(private)
Selector :: enum u8 {
	Document,
	Slides,
	Sheets,
	Content,
}

// Flag bits 0, 6 and 13: encryption, strong encryption, encrypted directory.
@(private)
ENCRYPTED_FLAGS :: u16(0x2041)

@(private)
EOCD_SIZE :: 22
@(private)
CENTRAL_SIZE :: u64(46)
@(private)
LOCAL_SIZE :: u64(30)

// Offset of the end record whose comment reaches the end of the file exactly.
@(private)
end_record :: proc(input: []u8) -> (at: int, ok: bool) {
	lowest := max(0, len(input) - EOCD_WINDOW)
	for i := len(input) - EOCD_SIZE; i >= lowest; i -= 1 {
		if !starts(input[i:], "PK\x05\x06") {continue}
		comment := rd16(input, u64(i) + 20) or_return
		if i + EOCD_SIZE + int(comment) == len(input) {return i, true}
	}
	return 0, false
}

// The central directory rows of one selector, sorted. `store` is owned by the caller and is
// freed with its full length; only store[:count] is meaningful. Nil on failure.
@(private)
zip_parts :: proc(
	input: []u8,
	sel: Selector,
	allocator: runtime.Allocator,
) -> (
	store: []Part,
	count: int,
	f: anydoc.Failure,
) {
	at, found := end_record(input)
	if !found {return nil, 0, .Malformed}
	// The end record is complete, so these reads cannot fail.
	disk, _ := rd16(input, u64(at) + 4)
	directory_disk, _ := rd16(input, u64(at) + 6)
	on_disk, _ := rd16(input, u64(at) + 8)
	entries, _ := rd16(input, u64(at) + 10)
	size, _ := rd32(input, u64(at) + 12)
	offset, _ := rd32(input, u64(at) + 16)
	if disk != 0 || directory_disk != 0 {return nil, 0, .Unsupported}
	if int(entries) > MAX_ENTRIES {return nil, 0, .Limit}
	if offset == max(u32) {return nil, 0, .Unsupported}
	if on_disk != entries || !fits(u64(offset), u64(size), u64(at)) {return nil, 0, .Malformed}
	if entries == 0 {return nil, 0, .Malformed}
	directory, ok := cut(input, u64(offset), u64(size))
	if !ok {return nil, 0, .Malformed}

	rows, err := make([]Part, int(entries), allocator)
	if err != nil || len(rows) != int(entries) {
		delete(rows, allocator)
		return nil, 0, .Allocation
	}
	n, total, wf := walk_directory(directory, sel, rows)
	if wf == .None && MUTANT != "no_total" && total > MAX_INFLATED {wf = .Limit}
	if wf == .None {wf = order_parts(rows[:n])}
	if wf != .None {
		delete(rows, allocator)
		return nil, 0, wf
	}
	return rows, n, .None
}

@(private)
walk_directory :: proc(directory: []u8, sel: Selector, rows: []Part) -> (count: int, total: u64, f: anydoc.Failure) {
	pos: u64
	for _ in 0 ..< len(rows) {
		record, ok := cut(directory, pos, CENTRAL_SIZE)
		if !ok || !starts(record, "PK\x01\x02") {return 0, 0, .Malformed}
		flags, _ := rd16(record, 8)
		method, _ := rd16(record, 10)
		crc, _ := rd32(record, 16)
		compressed, _ := rd32(record, 20)
		inflated, _ := rd32(record, 24)
		name_length, _ := rd16(record, 28)
		extra_length, _ := rd16(record, 30)
		comment_length, _ := rd16(record, 32)
		local, _ := rd32(record, 42)
		length := CENTRAL_SIZE + u64(name_length) + u64(extra_length) + u64(comment_length)
		if !fits(pos, length, u64(len(directory))) {return 0, 0, .Malformed}
		name_bytes, name_ok := cut(directory, pos + CENTRAL_SIZE, u64(name_length))
		if !name_ok {return 0, 0, .Malformed}
		pos += length
		if flags & ENCRYPTED_FLAGS != 0 {return 0, 0, .Encrypted}
		name := string(name_bytes)
		if !utf8.valid_string(name) {return 0, 0, .Malformed}
		number, keep := selected(name, sel)
		if !keep {continue}
		rows[count] = Part {
			name       = name,
			number     = number,
			method     = method,
			crc        = crc,
			compressed = compressed,
			inflated   = inflated,
			local      = local,
		}
		count += 1
		total += u64(inflated) // at most 10,000 terms below 2^32
	}
	return count, total, .None
}

@(private)
selected :: proc(name: string, sel: Selector) -> (number: u64, keep: bool) {
	prefix: string
	switch sel {
	case .Document:
		return 0, name == "word/document.xml"
	case .Content:
		return 0, name == "content.xml"
	case .Slides:
		prefix = "ppt/slides/slide"
	case .Sheets:
		if name == SHARED_STRINGS {return 0, true}
		prefix = "xl/worksheets/sheet"
	}
	suffix :: ".xml"
	if len(name) < len(prefix) + len(suffix) || name[:len(prefix)] != prefix || name[len(name) - len(suffix):] != suffix {
		return 0, false
	}
	digits := name[len(prefix):len(name) - len(suffix)]
	if len(digits) < 1 || len(digits) > 18 {return 0, true}
	value: u64
	for i in 0 ..< len(digits) {
		c := digits[i]
		if c < '0' || c > '9' {return 0, true}
		value = value * 10 + u64(c - '0')
	}
	return value, true
}

// Ascending number, then name. No row or a repeated name is refused.
@(private)
order_parts :: proc(parts: []Part) -> anydoc.Failure {
	if len(parts) == 0 {return .Malformed}
	slice.sort_by(parts, proc(a, b: Part) -> bool {
		if MUTANT != "slide_order" && a.number != b.number {return a.number < b.number}
		return a.name < b.name
	})
	for i in 1 ..< len(parts) {
		if parts[i].name == parts[i - 1].name {return .Malformed}
	}
	return .None
}

@(private)
Inflate_Sink :: struct {
	bytes:   []u8,
	written: int,
}

// Refuses more bytes than the declared size; the buffer never grows.
@(private)
inflate_write :: proc(data: rawptr, mode: io.Stream_Mode, bytes: []byte, offset: i64, whence: io.Seek_From) -> (i64, io.Error) {
	if mode == .Query {return io.query_utility({.Query, .Write})}
	if mode != .Write {return 0, .Unsupported}
	sink := (^Inflate_Sink)(data) // lifetime: the frame of inflate_exact
	rest := sink.bytes[sink.written:]
	if len(bytes) > len(rest) {return 0, .Buffer_Full}
	sink.written += copy(rest, bytes)
	return i64(len(bytes)), nil
}

// Inflate exactly len(dst) bytes and use all of `payload`.
@(private)
inflate_exact :: proc(payload, dst: []u8, allocator: runtime.Allocator) -> anydoc.Failure {
	sink := Inflate_Sink {
		bytes = dst,
	}
	input := payload
	ctx := compress.init_context_from_slice(&input)
	err := deflate.decompress_raw_to_writer(
		{procedure = inflate_write, data = &sink},
		&ctx,
		len(dst),
		{max_output_size = len(dst)},
		allocator,
	)
	if _, failed := err.(runtime.Allocator_Error); failed {return .Allocation}
	if err != nil || len(ctx.window) != 0 || sink.written != len(dst) {return .Malformed}
	return .None
}

// One part, charged, inflated and verified. `data` is owned by the caller; it is nil for an
// empty part and on failure.
@(private)
zip_load :: proc(
	input: []u8,
	p: Part,
	b: ^anydoc.Budget,
	l: anydoc.Limits,
	allocator: runtime.Allocator,
) -> (
	data: []u8,
	f: anydoc.Failure,
) {
	header, ok := cut(input, u64(p.local), LOCAL_SIZE)
	if !ok || !starts(header, "PK\x03\x04") {return nil, .Malformed}
	flags, _ := rd16(header, 6)
	method, _ := rd16(header, 8)
	name_length, _ := rd16(header, 26)
	extra_length, _ := rd16(header, 28)
	if flags & ENCRYPTED_FLAGS != 0 {return nil, .Encrypted}
	if method != p.method {return nil, .Malformed}
	name, name_ok := cut(input, u64(p.local) + LOCAL_SIZE, u64(name_length))
	if !name_ok || string(name) != p.name {return nil, .Malformed}
	start := u64(p.local) + LOCAL_SIZE + u64(name_length) + u64(extra_length)
	payload, payload_ok := cut(input, start, u64(p.compressed))
	if !payload_ok {return nil, .Malformed}
	// The declared size is bounded by zip_parts; the check here keeps that local.
	if u64(p.inflated) > MAX_INFLATED {return nil, .Limit}
	if !anydoc.charge_work(b, l, u64(p.compressed) + PART_PASSES * u64(p.inflated)) {return nil, .Limit}
	if p.method != 0 && p.method != 8 {return nil, .Unsupported}
	if p.method == 0 && p.compressed != p.inflated {return nil, .Malformed}

	size := int(p.inflated)
	buffer: []u8
	if size > 0 {
		made, err := make([]u8, size, allocator)
		// This toolchain can return a short array without an error.
		if err != nil || len(made) != size {
			delete(made, allocator)
			return nil, .Allocation
		}
		buffer = made
	}
	result := anydoc.Failure.None
	if p.method == 0 {
		copy(buffer, payload)
	} else {
		result = inflate_exact(payload, buffer, allocator)
	}
	if result == .None && MUTANT != "skip_crc" && hash.crc32(buffer) != p.crc {result = .Malformed}
	if result != .None {
		delete(buffer, allocator)
		return nil, result
	}
	return buffer, .None
}
