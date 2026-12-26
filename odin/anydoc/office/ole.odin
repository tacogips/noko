// The compound file container of Word 97 and PowerPoint 97.
package anydoc_office

import "base:runtime"
import anydoc ".."

@(private)
END_OF_CHAIN :: u32(0xffff_fffe)
@(private)
NO_STREAM :: u32(0xffff_ffff)
@(private)
LAST_SECTOR :: u32(0xffff_fffa)
@(private)
DIRECTORY_ENTRY :: u64(128)
@(private)
MINI_SECTOR :: u64(64)
@(private)
MINI_CUTOFF :: u64(4096)
// Asks chain_read for the whole chain.
@(private)
WHOLE :: max(u64)

@(private)
Compound :: struct {
	input:                      []u8, // borrowed
	sector:                     u64, // 512 or 4096
	sectors:                    u64, // len(input) / sector
	fat:                        []u32, // owned: sector numbers of the FAT
	directory:                  []u8, // owned
	root_start, mini_fat_start: u32,
	mini_fat_count:             u32, // sectors of the mini FAT, from the header
	root_size:                  u64, // bytes of the mini stream
	allocator:                  runtime.Allocator,
}

@(private)
sector_data :: proc(c: ^Compound, id: u32) -> (data: []u8, ok: bool) {
	// id < 2^32 and sector <= 4096: no wrap (proofs/Office.lean, sector_no_wrap).
	return cut(c.input, (u64(id) + 1) * c.sector, c.sector)
}

@(private)
next_sector :: proc(c: ^Compound, id: u32) -> (next: u32, ok: bool) {
	per := c.sector / 4
	index := u64(id) / per
	if index >= u64(len(c.fat)) {return 0, false}
	data := sector_data(c, c.fat[index]) or_return
	return rd32(data, (u64(id) % per) * 4)
}

// `want` bytes of the chain at `start`, or all of it for WHOLE. The result is owned by the
// caller and is exactly as long as its allocation; nil when empty or on failure.
@(private)
chain_read :: proc(
	c: ^Compound,
	start: u32,
	want: u64,
	b: ^anydoc.Budget,
	l: anydoc.Limits,
) -> (
	data: []u8,
	f: anydoc.Failure,
) {
	// First walk: validate and count. The step limit ends a cycle.
	count: u64
	for id := start; id != END_OF_CHAIN; count += 1 {
		if id > LAST_SECTOR || count >= c.sectors {return nil, .Malformed}
		if _, ok := sector_data(c, id); !ok {return nil, .Malformed}
		next, ok := next_sector(c, id)
		if !ok {return nil, .Malformed}
		id = next
	}
	length := count * c.sector
	if length > MAX_STREAM {return nil, .Limit}
	size := length if want == WHOLE else want
	if size > length {return nil, .Malformed}
	if !anydoc.charge_work(b, l, length) {return nil, .Limit}
	if size == 0 {return nil, .None}
	buffer, err := make([]u8, int(size), c.allocator)
	if err != nil || len(buffer) != int(size) {
		delete(buffer, c.allocator)
		return nil, .Allocation
	}
	id := start
	done := 0
	for done < len(buffer) {
		part, ok := sector_data(c, id)
		if ok {
			done += copy(buffer[done:], part)
			if done < len(buffer) {id, ok = next_sector(c, id)}
		}
		if !ok {
			delete(buffer, c.allocator)
			return nil, .Malformed
		}
	}
	return buffer, .None
}

// `size` bytes of a mini chain. Mini stream and mini FAT live only for this call.
@(private)
mini_read :: proc(
	c: ^Compound,
	start: u32,
	size: u64,
	b: ^anydoc.Budget,
	l: anydoc.Limits,
) -> (
	data: []u8,
	f: anydoc.Failure,
) {
	// The declared size is judged before it can be mistaken for WHOLE.
	if c.root_size > MAX_STREAM {return nil, .Limit}
	table, tf := chain_read(c, c.mini_fat_start, WHOLE, b, l)
	if tf != .None {return nil, tf}
	defer delete(table, c.allocator)
	if u64(len(table)) != u64(c.mini_fat_count) * c.sector {return nil, .Malformed}
	// Exactly the declared bytes: no mini sector lies outside the root's extent.
	stream, sf := chain_read(c, c.root_start, c.root_size, b, l)
	if sf != .None {return nil, sf}
	defer delete(stream, c.allocator)

	entries := u64(len(table)) / 4
	count: u64
	for id := start; id != END_OF_CHAIN; count += 1 {
		if id > LAST_SECTOR || count >= entries || u64(id) >= entries {return nil, .Malformed}
		if _, ok := cut(stream, u64(id) * MINI_SECTOR, MINI_SECTOR); !ok {return nil, .Malformed}
		next, ok := rd32(table, u64(id) * 4)
		if !ok {return nil, .Malformed}
		id = next
	}
	length := count * MINI_SECTOR
	if length > MAX_STREAM {return nil, .Limit}
	if size > length {return nil, .Malformed}
	if !anydoc.charge_work(b, l, length) {return nil, .Limit}
	if size == 0 {return nil, .None}
	buffer, err := make([]u8, int(size), c.allocator)
	if err != nil || len(buffer) != int(size) {
		delete(buffer, c.allocator)
		return nil, .Allocation
	}
	id := start
	done := 0
	for done < len(buffer) {
		part, ok := cut(stream, u64(id) * MINI_SECTOR, MINI_SECTOR)
		if ok {
			done += copy(buffer[done:], part)
			if done < len(buffer) {id, ok = rd32(table, u64(id) * 4)}
		}
		if !ok {
			delete(buffer, c.allocator)
			return nil, .Malformed
		}
	}
	return buffer, .None
}

// Reads the FAT sector list and the directory. Call ole_destroy whatever the result is.
@(private)
ole_open :: proc(
	c: ^Compound,
	input: []u8,
	b: ^anydoc.Budget,
	l: anydoc.Limits,
	allocator: runtime.Allocator,
) -> anydoc.Failure {
	c^ = {
		input     = input, // lifetime: borrowed until ole_destroy, inside convert
		allocator = allocator,
	}
	header, ok := cut(input, 0, 512)
	if !ok || !starts(header, "\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1") {return .Malformed}
	version, _ := rd16(header, 26)
	byte_order, _ := rd16(header, 28)
	shift, _ := rd16(header, 30)
	mini_shift, _ := rd16(header, 32)
	sized := (version == 3 && shift == 9) || (version == 4 && shift == 12)
	if byte_order != 0xfffe || !sized || mini_shift != 6 {return .Malformed}
	c.sector = u64(1) << shift
	c.sectors = u64(len(input)) / c.sector
	fat_count, _ := rd32(header, 44)
	directory_start, _ := rd32(header, 48)
	c.mini_fat_start, _ = rd32(header, 60)
	c.mini_fat_count, _ = rd32(header, 64)
	difat_id, _ := rd32(header, 68)
	difat_count, _ := rd32(header, 72)
	if u64(fat_count) > c.sectors || u64(difat_count) > c.sectors || fat_count == 0 {return .Malformed}

	fat, err := make([]u32, int(fat_count), allocator)
	if err != nil || len(fat) != int(fat_count) {
		delete(fat, allocator)
		return .Allocation
	}
	c.fat = fat // owned by c from here
	have := 0
	for i in 0 ..< 109 {
		if have == len(fat) {break}
		id, _ := rd32(header, u64(76 + i * 4))
		if id != NO_STREAM {
			fat[have] = id
			have += 1
		}
	}
	for _ in 0 ..< difat_count {
		if have == len(fat) {break}
		data, data_ok := sector_data(c, difat_id)
		if !data_ok {return .Malformed}
		for i in 0 ..< c.sector / 4 - 1 {
			if have == len(fat) {break}
			id, _ := rd32(data, i * 4)
			if id != NO_STREAM {
				fat[have] = id
				have += 1
			}
		}
		difat_id, _ = rd32(data, c.sector - 4)
	}
	if have != len(fat) {return .Malformed}

	directory, df := chain_read(c, directory_start, WHOLE, b, l)
	if df != .None {return df}
	c.directory = directory // owned by c from here
	if u64(len(directory)) < DIRECTORY_ENTRY || directory[66] != 5 {return .Malformed}
	c.root_start, _ = rd32(directory, 116)
	c.root_size = entry_size(c, directory[:DIRECTORY_ENTRY])
	return .None
}

// Safe after a failed open and when repeated.
@(private)
ole_destroy :: proc(c: ^Compound) {
	if c.fat != nil {delete(c.fat, c.allocator)}
	if c.directory != nil {delete(c.directory, c.allocator)}
	c^ = {}
}

// A stream that is a direct child of the root storage, by its exact name (ASCII here).
@(private)
ole_find :: proc(c: ^Compound, name: string) -> (entry: int, found: bool, f: anydoc.Failure) {
	entries := u64(len(c.directory)) / DIRECTORY_ENTRY
	child, ok := rd32(c.directory, 76)
	if !ok {return 0, false, .Malformed}
	stack: [64]u32
	stack[0] = child
	depth := 1
	visits: u64
	for depth > 0 {
		depth -= 1
		id := stack[depth]
		if id == NO_STREAM {continue}
		visits += 1
		if u64(id) >= entries || visits > entries {return 0, false, .Malformed}
		record, record_ok := cut(c.directory, u64(id) * DIRECTORY_ENTRY, DIRECTORY_ENTRY)
		if !record_ok {return 0, false, .Malformed}
		if record[66] == 2 {
			length, _ := rd16(record, 64)
			if length < 2 || length > 64 || length % 2 != 0 {return 0, false, .Malformed}
			if int(length) == len(name) * 2 + 2 {
				same := true
				for i in 0 ..< len(name) {
					if record[i * 2] != name[i] || record[i * 2 + 1] != 0 {same = false}
				}
				if same {return int(id), true, .None}
			}
		}
		for at in ([?]u64{68, 72}) {
			sibling, _ := rd32(record, at)
			if sibling == NO_STREAM {continue}
			if depth == len(stack) {return 0, false, .Malformed}
			stack[depth] = sibling
			depth += 1
		}
	}
	return 0, false, .None
}

// The declared size of a directory entry. Version 3 (512 byte sectors) leaves the high word
// undefined; version 4 counts both words.
@(private)
entry_size :: proc(c: ^Compound, record: []u8) -> u64 {
	low, _ := rd32(record, 120)
	if c.sector != 4096 {return u64(low)}
	high, _ := rd32(record, 124)
	return u64(high) << 32 | u64(low)
}

// The bytes of one stream, owned by the caller and exactly as long as its declared size.
@(private)
ole_read :: proc(c: ^Compound, entry: int, b: ^anydoc.Budget, l: anydoc.Limits) -> (data: []u8, f: anydoc.Failure) {
	record, ok := cut(c.directory, u64(entry) * DIRECTORY_ENTRY, DIRECTORY_ENTRY)
	if !ok {return nil, .Malformed}
	start, _ := rd32(record, 116)
	size := entry_size(c, record)
	if size > MAX_STREAM {return nil, .Limit}
	if size == 0 {return nil, .None}
	if size < MINI_CUTOFF {return mini_read(c, start, size, b, l)}
	return chain_read(c, start, size, b, l)
}
