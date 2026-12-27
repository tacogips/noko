package knowledgecli

import kn "../knowledge"
import "core:mem"

@(private)
Source_Binding :: struct { uid: u32, device, inode: u64 }

@(private)
SOURCE_MAGIC :: "NKSC"
@(private)
SOURCE_SCHEMA :: 1
@(private)
SOURCE_HEADER :: 4 + 2 + 4 + 8 + 8 + 2
@(private)
SOURCE_DIGEST :: size_of(kn.Content_ID)
@(private)
SOURCE_BYTES :: 128 * 1024

@(private)
Source_Bytes :: struct { data: []u8, at: int, failed: bool }

@(private)
source_get :: proc(r: ^Source_Bytes, width: int) -> u64 {
	if r.failed || width > len(r.data) - r.at {
		r.failed = true
		return 0
	}
	n: u64
	for i in 0 ..< width {n |= u64(r.data[r.at + i]) << uint(i * 8)}
	r.at += width
	return n
}

// Text borrows the image, which must live through the last use of the row.
@(private)
source_get_text :: proc(r: ^Source_Bytes, limit: int) -> string {
	length := int(source_get(r, 2))
	if r.failed || length > limit || length > len(r.data) - r.at {
		r.failed = true
		return ""
	}
	text := string(r.data[r.at:r.at + length])
	r.at += length
	return text
}

@(private)
source_decode :: proc(data: []u8, binding: Source_Binding, cat: ^Source_Catalogue) -> Source_Error {
	if len(data) < SOURCE_HEADER + SOURCE_DIGEST || len(data) > SOURCE_BYTES {return .Corrupt}
	body := data[:len(data) - SOURCE_DIGEST]
	digest := kn.content_id_of(body)
	if string(digest[:]) != string(data[len(body):]) || string(body[:4]) != SOURCE_MAGIC {return .Corrupt}
	r := Source_Bytes{data = body, at = 4}
	if source_get(&r, 2) != SOURCE_SCHEMA {return .Corrupt}
	uid := u32(source_get(&r, 4))
	device := source_get(&r, 8)
	inode := source_get(&r, 8)
	if device == 0 || inode == 0 {return .Corrupt}
	if (Source_Binding{uid, device, inode}) != binding {return .Foreign}
	count := int(source_get(&r, 2))
	if count > SOURCE_COUNT {return .Capacity}
	prev := ""
	for i in 0 ..< count {
		name := source_get_text(&r, 64)
		gen := source_get(&r, 8)
		state := source_get(&r, 1)
		if !source_name_valid(name) || name <= prev || gen == 0 {return .Corrupt}
		row := Source_Row{name = name, generation = gen}
		switch state {
		case 1:
			row.scope.library = source_get_text(&r, kn.MAX_NAME)
			row.scope.notebook = source_get_text(&r, kn.MAX_NAME)
			switch source_get(&r, 1) {
			case 0:
			case 1: row.scope.topic = source_get_text(&r, kn.MAX_TOPIC)
			case: return .Corrupt
			}
			if !source_scope_valid(row.scope) {return .Corrupt}
		case 2:
			if gen < 2 {return .Corrupt}
			row.revoked = true
		case: return .Corrupt
		}
		cat.rows[i] = row
		prev = name
	}
	if r.failed || r.at != len(body) {return .Corrupt}
	cat.count = count
	return .None
}

@(private)
source_put :: proc(w: ^Source_Bytes, n: u64, width: int) {
	for i in 0 ..< width {w.data[w.at + i] = u8(n >> uint(8 * i))}
	w.at += width
}

@(private)
source_put_text :: proc(w: ^Source_Bytes, s: string) {
	source_put(w, u64(len(s)), 2)
	w.at += copy(w.data[w.at:], s)
}

@(private)
source_encode :: proc(cat: ^Source_Catalogue, binding: Source_Binding, a: mem.Allocator) -> ([]u8, Source_Error) {
	if cat.count > SOURCE_COUNT {return nil, .Capacity}
	size := SOURCE_HEADER + SOURCE_DIGEST
	for row in cat.rows[:cat.count] {
		width := 2 + len(row.name) + 8 + 1
		if !row.revoked {
			width += 2 + len(row.scope.library) + 2 + len(row.scope.notebook) + 1
			if t, present := row.scope.topic.?; present {width += 2 + len(t)}
		}
		if width > SOURCE_BYTES - size {return nil, .Capacity}
		size += width
	}
	data, err := make([]u8, size, a)
	if err != .None {return nil, .Memory}
	w := Source_Bytes{data = data, at = copy(data, SOURCE_MAGIC)}
	source_put(&w, SOURCE_SCHEMA, 2)
	source_put(&w, u64(binding.uid), 4)
	source_put(&w, binding.device, 8)
	source_put(&w, binding.inode, 8)
	source_put(&w, u64(cat.count), 2)
	for row in cat.rows[:cat.count] {
		source_put_text(&w, row.name)
		source_put(&w, row.generation, 8)
		source_put(&w, row.revoked ? 2 : 1, 1)
		if row.revoked {continue}
		source_put_text(&w, row.scope.library)
		source_put_text(&w, row.scope.notebook)
		if t, present := row.scope.topic.?; present {
			source_put(&w, 1, 1)
			source_put_text(&w, t)
		} else {
			source_put(&w, 0, 1)
		}
	}
	digest := kn.content_id_of(data[:w.at])
	copy(data[w.at:], digest[:])
	return data, .None
}
