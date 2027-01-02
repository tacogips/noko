package voice

// A small strict JSON reader for the helper header and device inventory. It
// accepts exactly one value with optional surrounding white space. Duplicate
// keys keep the last value. Nesting is bounded.

import "core:strings"
import "core:unicode/utf8"

@(private)
MAX_DEPTH :: 32

@(private)
Json :: struct {
	text: string,
	pos:  int,
}

@(private)
json_space :: proc(j: ^Json) {
	for j.pos < len(j.text) {
		switch j.text[j.pos] {
		case ' ', '\t', '\r', '\n': j.pos += 1
		case: return
		}
	}
}

@(private)
json_peek :: proc(j: ^Json) -> u8 {
	json_space(j)
	return j.pos < len(j.text) ? j.text[j.pos] : 0
}

@(private)
json_take :: proc(j: ^Json, c: u8) -> bool {
	if json_peek(j) != c {return false}
	j.pos += 1
	return true
}

@(private)
json_hex4 :: proc(j: ^Json) -> (v: int, ok: bool) {
	if j.pos + 4 > len(j.text) {return 0, false}
	for _ in 0 ..< 4 {
		c := j.text[j.pos]
		switch c {
		case '0' ..= '9': v = v * 16 + int(c - '0')
		case 'a' ..= 'f': v = v * 16 + int(c - 'a') + 10
		case 'A' ..= 'F': v = v * 16 + int(c - 'A') + 10
		case: return 0, false
		}
		j.pos += 1
	}
	return v, true
}

// Reads a string. Decoded bytes are appended to out when it is not nil, and
// out.failed records a byte that did not fit.
@(private)
json_string :: proc(j: ^Json, out: ^Text) -> bool {
	if !json_take(j, '"') {return false}
	for j.pos < len(j.text) {
		c := j.text[j.pos]
		j.pos += 1
		if c == '"' {return true}
		if c < 0x20 {return false}
		if c != '\\' {
			if out != nil {text_byte(out, c)}
			continue
		}
		if j.pos >= len(j.text) {return false}
		e := j.text[j.pos]
		j.pos += 1
		r: int
		switch e {
		case '"', '\\', '/': r = int(e)
		case 'b': r = 8
		case 'f': r = 12
		case 'n': r = 10
		case 'r': r = 13
		case 't': r = 9
		case 'u':
			hi := json_hex4(j) or_return
			r = hi
			if hi >= 0xdc00 && hi <= 0xdfff {return false}
			if hi >= 0xd800 && hi <= 0xdbff {
				if j.pos + 2 > len(j.text) || j.text[j.pos] != '\\' || j.text[j.pos + 1] != 'u' {return false}
				j.pos += 2
				lo := json_hex4(j) or_return
				if lo < 0xdc00 || lo > 0xdfff {return false}
				r = 0x10000 + (hi - 0xd800) * 0x400 + (lo - 0xdc00)
			}
		case: return false
		}
		if out != nil {text_rune(out, rune(r))}
	}
	return false
}

@(private)
json_digits :: proc(j: ^Json) -> bool {
	start := j.pos
	for j.pos < len(j.text) && j.text[j.pos] >= '0' && j.text[j.pos] <= '9' {j.pos += 1}
	return j.pos > start
}

@(private)
json_number :: proc(j: ^Json) -> (text: string, ok: bool) {
	json_space(j)
	start := j.pos
	if j.pos < len(j.text) && j.text[j.pos] == '-' {j.pos += 1}
	if j.pos < len(j.text) && j.text[j.pos] == '0' {
		j.pos += 1
	} else if !json_digits(j) {
		return "", false
	}
	if j.pos < len(j.text) && j.text[j.pos] == '.' {
		j.pos += 1
		if !json_digits(j) {return "", false}
	}
	if j.pos < len(j.text) && (j.text[j.pos] == 'e' || j.text[j.pos] == 'E') {
		j.pos += 1
		if j.pos < len(j.text) && (j.text[j.pos] == '+' || j.text[j.pos] == '-') {j.pos += 1}
		if !json_digits(j) {return "", false}
	}
	return j.text[start:j.pos], true
}

@(private)
json_literal :: proc(j: ^Json, word: string) -> bool {
	json_space(j)
	if !strings.has_prefix(j.text[j.pos:], word) {return false}
	j.pos += len(word)
	return true
}

@(private)
json_skip :: proc(j: ^Json, depth: int) -> bool {
	if depth > MAX_DEPTH {return false}
	switch json_peek(j) {
	case '"': return json_string(j, nil)
	case 't': return json_literal(j, "true")
	case 'f': return json_literal(j, "false")
	case 'n': return json_literal(j, "null")
	case '[':
		j.pos += 1
		if json_take(j, ']') {return true}
		for {
			json_skip(j, depth + 1) or_return
			if json_take(j, ']') {return true}
			json_take(j, ',') or_return
		}
	case '{':
		j.pos += 1
		if json_take(j, '}') {return true}
		for {
			json_string(j, nil) or_return
			json_take(j, ':') or_return
			json_skip(j, depth + 1) or_return
			if json_take(j, '}') {return true}
			json_take(j, ',') or_return
		}
	case:
		_, ok := json_number(j)
		return ok
	}
}

@(private)
json_end :: proc(j: ^Json) -> bool {
	json_space(j)
	return j.pos == len(j.text)
}

// protocol 1, sampleRate 16000, channels 1 and format "s16le". Extra keys pass.
header_ok :: proc(line: []u8) -> bool {
	if len(line) >= MAX_HEADER_BYTES || !utf8.valid_string(string(line)) {return false}
	j := Json{text = string(line)}
	if !json_take(&j, '{') {return false}
	protocol, rate, channels, format: bool
	// Keys and the format are compared after decoding, in fixed storage.
	key_store, value_store: [MAX_HEADER_BYTES]u8
	if !json_take(&j, '}') {
		for {
			key := text_fixed(key_store[:])
			if !json_string(&j, &key) || key.failed || !json_take(&j, ':') {return false}
			name := text_string(&key)
			start := j.pos
			switch name {
			case "protocol", "sampleRate", "channels":
				text, is_number := json_number(&j)
				if !is_number {
					j.pos = start
					json_skip(&j, 1) or_return
				}
				switch name {
				case "protocol": protocol = is_number && text == "1"
				case "sampleRate": rate = is_number && text == "16000"
				case: channels = is_number && text == "1"
				}
			case "format":
				value := text_fixed(value_store[:])
				if json_peek(&j) == '"' {
					json_string(&j, &value) or_return
					format = !value.failed && text_string(&value) == "s16le"
				} else {
					json_skip(&j, 1) or_return
					format = false
				}
			case:
				json_skip(&j, 1) or_return
			}
			if json_take(&j, '}') {break}
			json_take(&j, ',') or_return
		}
	}
	return json_end(&j) && protocol && rate && channels && format
}
