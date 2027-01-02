package authusers

// Name, origin, identifier, time and JSON text rules.

import "core:strings"
import "core:unicode/utf8"

MAX_NAME_BYTES :: 100
MAX_HOST_BYTES :: 253
MAX_LABEL_BYTES :: 63

// The Unicode White_Space property.
is_white_space :: proc "contextless" (r: rune) -> bool {
	switch r {
	case 0x09 ..= 0x0D, 0x20, 0x85, 0xA0, 0x1680, 0x2000 ..= 0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000:
		return true
	}
	return false
}

is_control :: proc "contextless" (r: rune) -> bool {
	return r < 0x20 || (r >= 0x7F && r <= 0x9F)
}

// Borrow the part of `name` between leading and trailing white space.
trim_name :: proc(name: string) -> string {
	if !utf8.valid_string(name) {return name}
	first, last := -1, 0
	for r, i in name {
		if is_white_space(r) {continue}
		if first < 0 {first = i}
		last = i + utf8.rune_size(r)
	}
	if first < 0 {return ""}
	return name[first:last]
}

// A stored name is trimmed, bounded and has no control character.
valid_name :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > MAX_NAME_BYTES || !utf8.valid_string(name) {return false}
	for r in name {
		if is_control(r) {return false}
	}
	return len(trim_name(name)) == len(name)
}

// The canonical store identity of an admitted origin.
Origin :: struct {
	buf: [8 + MAX_HOST_BYTES + 6]u8,
	n:   int,
}

origin_text :: proc(origin: ^Origin) -> string {
	return string(origin.buf[:origin.n])
}

@(private)
is_alnum :: proc "contextless" (c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
}

@(private)
valid_label :: proc(label: string) -> bool {
	if len(label) == 0 || len(label) > MAX_LABEL_BYTES {return false}
	if !is_alnum(label[0]) || !is_alnum(label[len(label) - 1]) {return false}
	for i in 0 ..< len(label) {
		if !is_alnum(label[i]) && label[i] != '-' {return false}
	}
	return true
}

// A final label that reads as a number would make the host an IPv4 address.
@(private)
numeric_label :: proc(label: string) -> bool {
	digits := label
	hex := len(label) >= 2 && label[0] == '0' && (label[1] == 'x' || label[1] == 'X')
	if hex {digits = label[2:]}
	for i in 0 ..< len(digits) {
		c := digits[i]
		if c >= '0' && c <= '9' {continue}
		if hex && ((c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')) {continue}
		return false
	}
	return true
}

// Admit `https://DOMAIN[:PORT]` or `http://localhost[:PORT]`.
parse_origin :: proc(value: string) -> (out: Origin, ok: bool) {
	secure := strings.has_prefix(value, "https://")
	if !secure && !strings.has_prefix(value, "http://") {return {}, false}
	scheme := "https://" if secure else "http://"
	authority := value[len(scheme):]
	host := authority
	port := 0
	colon := strings.index_byte(authority, ':')
	if colon >= 0 {
		host = authority[:colon]
		digits := authority[colon + 1:]
		if len(digits) == 0 {return {}, false}
		for i in 0 ..< len(digits) {
			if digits[i] < '0' || digits[i] > '9' {return {}, false}
			port = port * 10 + int(digits[i] - '0')
			if port > 65535 {return {}, false}
		}
		if port == 0 {return {}, false}
	}
	if len(host) == 0 || len(host) > MAX_HOST_BYTES {return {}, false}
	start := 0
	for i in 0 ..= len(host) {
		if i != len(host) && host[i] != '.' {continue}
		label := host[start:i]
		if !valid_label(label) {return {}, false}
		if i == len(host) && numeric_label(label) {return {}, false}
		start = i + 1
	}
	out.n = copy(out.buf[:], scheme)
	for i in 0 ..< len(host) {
		c := host[i]
		if c >= 'A' && c <= 'Z' {c += 'a' - 'A'}
		out.buf[out.n] = c
		out.n += 1
	}
	if !secure && string(out.buf[len(scheme):out.n]) != "localhost" {return {}, false}
	default_port := 443 if secure else 80
	if port != 0 && port != default_port {
		out.buf[out.n] = ':'
		out.n += 1
		reversed: [5]u8
		count := 0
		for rest := port; rest > 0; rest /= 10 {
			reversed[count] = u8('0' + rest % 10)
			count += 1
		}
		for count > 0 {
			count -= 1
			out.buf[out.n] = reversed[count]
			out.n += 1
		}
	}
	return out, true
}

ID_TEXT_BYTES :: 36

format_id :: proc(id: Id) -> (out: [ID_TEXT_BYTES]u8) {
	hex := "0123456789abcdef"
	at := 0
	for b, i in id {
		if i == 4 || i == 6 || i == 8 || i == 10 {
			out[at] = '-'
			at += 1
		}
		out[at] = hex[b >> 4]
		out[at + 1] = hex[b & 15]
		at += 2
	}
	return
}

parse_id :: proc(text: string) -> (id: Id, ok: bool) {
	if len(text) != ID_TEXT_BYTES {return {}, false}
	at := 0
	for i in 0 ..< 16 {
		if i == 4 || i == 6 || i == 8 || i == 10 {
			if text[at] != '-' {return {}, false}
			at += 1
		}
		value: u8
		for _ in 0 ..< 2 {
			switch c := text[at]; c {
			case '0' ..= '9':
				value = value << 4 | (c - '0')
			case 'a' ..= 'f':
				value = value << 4 | (c - 'a' + 10)
			case 'A' ..= 'F':
				value = value << 4 | (c - 'A' + 10)
			case:
				return {}, false
			}
			at += 1
		}
		id[i] = value
	}
	return id, true
}

// Append one quoted JSON string.
write_json_string :: proc(b: ^strings.Builder, text: string) {
	hex := "0123456789abcdef"
	strings.write_byte(b, '"')
	for i in 0 ..< len(text) {
		switch c := text[i]; c {
		case '"':
			strings.write_string(b, "\\\"")
		case '\\':
			strings.write_string(b, "\\\\")
		case '\b':
			strings.write_string(b, "\\b")
		case '\f':
			strings.write_string(b, "\\f")
		case '\n':
			strings.write_string(b, "\\n")
		case '\r':
			strings.write_string(b, "\\r")
		case '\t':
			strings.write_string(b, "\\t")
		case:
			if c < 0x20 {
				strings.write_string(b, "\\u00")
				strings.write_byte(b, hex[c >> 4])
				strings.write_byte(b, hex[c & 15])
			} else {
				strings.write_byte(b, c)
			}
		}
	}
	strings.write_byte(b, '"')
}
