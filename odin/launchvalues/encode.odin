package launchvalues

import "core:crypto/sha2"
import "core:strconv"
import "core:unicode/utf8"

Writer :: struct {
	buffer: []u8,
	used: int,
}

write :: proc(w: ^Writer, s: string) -> bool {
	if len(s) > len(w.buffer) - w.used {return false}
	w.used += copy(w.buffer[w.used:], s)
	return true
}

write_integer :: proc(w: ^Writer, n: i64) -> bool {
	buffer: [24]u8
	return write(w, strconv.write_int(buffer[:], n, 10))
}

write_text :: proc(w: ^Writer, s: string) -> bool {
	if !utf8.valid_string(s) {return false}
	write(w, `"`) or_return
	for c, i in transmute([]u8)s {
		switch c {
		case '"': write(w, `\"`) or_return
		case '\\': write(w, `\\`) or_return
		case '\b': write(w, `\b`) or_return
		case '\f': write(w, `\f`) or_return
		case '\n': write(w, `\n`) or_return
		case '\r': write(w, `\r`) or_return
		case '\t': write(w, `\t`) or_return
		case:
			if c < 0x20 {
				hex := "0123456789abcdef"
				escaped := [6]u8{'\\', 'u', '0', '0', hex[c >> 4], hex[c & 15]}
				write(w, string(escaped[:])) or_return
			} else {
				write(w, s[i:i + 1]) or_return
			}
		}
	}
	return write(w, `"`)
}

@(private)
sorted_members :: proc(v: Value, members: ^[MAX_MEMBERS]u32) -> int {
	count := 0
	cursor: u32
	for {
		key, child, ok := next(v, &cursor)
		if !ok {return count}
		key_index := child.index - 1
		pos := count
		for pos > 0 && text(at(v, members[pos - 1])) > key {
			members[pos] = members[pos - 1]
			pos -= 1
		}
		members[pos] = key_index
		count += 1
	}
}

// Input must be a parsed or validated view. Output borrows buffer.
write_value :: proc(w: ^Writer, v: Value) -> bool {
	switch kind(v) {
	case .Absent: return false
	case .Null: return write(w, "null")
	case .Bool: return write(w, "true" if boolean(v) else "false")
	case .Integer:
		n := integer(v) or_return
		return write_integer(w, n)
	case .Text: return write_text(w, text(v))
	case .Array:
		write(w, "[") or_return
		cursor: u32
		for {
			_, item, ok := next(v, &cursor)
			if !ok {break}
			if item.index != v.index + 1 {write(w, ",") or_return}
			write_value(w, item) or_return
		}
		return write(w, "]")
	case .Object:
		write(w, "{") or_return
		members: [MAX_MEMBERS]u32
		n := sorted_members(v, &members)
		for key, i in members[:n] {
			if i != 0 {write(w, ",") or_return}
			write_text(w, text(at(v, key))) or_return
			write(w, ":") or_return
			write_value(w, at(v, key + 1)) or_return
		}
		return write(w, "}")
	}
	return false
}

// Fixed-width big-endian framing; source text cannot supply structural bytes.
hash_number :: proc(ctx: ^sha2.Context_256, n: u64) {
	bytes: [8]u8
	for i in 0..<len(bytes) {bytes[i] = u8(n >> uint(8 * (len(bytes) - 1 - i)))}
	sha2.update(ctx, bytes[:])
}

hash_bytes :: proc(ctx: ^sha2.Context_256, bytes: []u8) {
	hash_number(ctx, u64(len(bytes)))
	sha2.update(ctx, bytes)
}

hash_text :: proc(ctx: ^sha2.Context_256, s: string) {
	hash_bytes(ctx, transmute([]u8)s)
}

// A typed tree commitment. Each value is self-delimiting and every container
// includes its member count. Input must be a parsed or validated view.
hash_value :: proc(ctx: ^sha2.Context_256, v: Value) {
	k := kind(v)
	tag := [1]u8{u8(k)}
	sha2.update(ctx, tag[:])
	switch k {
	case .Absent, .Null:
	case .Bool:
		hash_number(ctx, u64(boolean(v)))
	case .Integer:
		n, _ := integer(v)
		hash_number(ctx, u64(n))
	case .Text:
		hash_text(ctx, text(v))
	case .Array:
		count: u64
		for i := v.index + 1; i < v.tape[v.index].next; i = v.tape[i].next {count += 1}
		hash_number(ctx, count)
		for i := v.index + 1; i < v.tape[v.index].next; i = v.tape[i].next {
			hash_value(ctx, at(v, i))
		}
	case .Object:
		members: [MAX_MEMBERS]u32
		n := sorted_members(v, &members)
		hash_number(ctx, u64(n))
		for key in members[:n] {
			hash_text(ctx, text(at(v, key)))
			hash_value(ctx, at(v, key + 1))
		}
	}
}

digest :: proc(v: Value) -> [32]u8 {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	hash_value(&ctx, v)
	result: [32]u8
	sha2.final(&ctx, result[:])
	return result
}
