package x

import "core:mem"
import "core:strings"
import soc "../soceffects"

@(private)
Buffer :: struct {
	builder: strings.Builder,
	limit: int,
	failed: bool,
}

@(private)
put :: proc(b: ^Buffer, text: string) {
	if b.failed {return}
	if len(text) > b.limit - strings.builder_len(b.builder) {
		b.failed = true
		return
	}
	_, err := strings.write_string(&b.builder, text)
	b.failed = err != nil
}

@(private)
byte :: proc(b: ^Buffer, c: u8) {
	one := [1]u8{c}
	put(b, string(one[:]))
}

@(private)
HEX := "0123456789ABCDEF"

@(private)
quoted :: proc(b: ^Buffer, text: string) {
	put(b, "\"")
	for c in transmute([]u8)text {
		switch {
		case c == '"' || c == '\\':
			byte(b, '\\')
			byte(b, c)
		case c < 32:
			put(b, "\\u00")
			byte(b, HEX[c >> 4])
			byte(b, HEX[c & 15])
		case:
			byte(b, c)
		}
	}
	put(b, "\"")
}

@(private)
escaped :: proc(b: ^Buffer, text: string) {
	for c in transmute([]u8)text {
		switch {
		case c >= 'a' && c <= 'z', c >= 'A' && c <= 'Z', c >= '0' && c <= '9',
		     c == '-' || c == '.' || c == '_' || c == '~':
			byte(b, c)
		case:
			byte(b, '%')
			byte(b, HEX[c >> 4])
			byte(b, HEX[c & 15])
		}
	}
}

@(private)
buffer_start :: proc(limit: int, allocator: mem.Allocator) -> Buffer {
	b := Buffer{limit = limit}
	_, err := strings.builder_init(&b.builder, 0, min(512, limit), allocator)
	b.failed = err != nil
	return b
}

@(private)
buffer_text :: proc(b: ^Buffer) -> string {
	return "" if b.failed else strings.to_string(b.builder)
}

@(private)
write_node :: proc(b: ^Buffer, n: soc.JSON_Node) {
	switch n.kind {
	case .Null: put(b, "null")
	case .Bool: put(b, "true" if n.flag else "false")
	case .Number: put(b, n.text)
	case .String: quoted(b, n.text)
	case .Array, .Object:
		object := n.kind == .Object
		put(b, "{" if object else "[")
		for item, i in n.items {
			if b.failed {break}
			if i != 0 {put(b, ",")}
			if object {
				quoted(b, n.keys[i])
				put(b, ":")
			}
			write_node(b, item)
		}
		put(b, "}" if object else "]")
	}
}
