package specialistcli

// Canonical JSON for request payloads and replies. Object keys are written in
// byte order and the last duplicate wins. Number tokens are kept as written.

import "core:slice"
import "core:strings"
import "core:unicode/utf8"

MAX_DEPTH :: 128

// The exact number of bytes write_string adds for text, for a caller that must
// reserve a builder in one checked allocation.
quoted_len :: proc(text: string) -> int {
	n := 2
	for i in 0 ..< len(text) {
		switch text[i] {
		case '"', '\\', '\b', '\f', '\n', '\r', '\t':
			n += 2
		case 0 ..< 0x20:
			n += 6
		case:
			n += 1
		}
	}
	return n
}

write_string :: proc(b: ^strings.Builder, text: string) {
	digits := "0123456789abcdef"
	strings.write_byte(b, '"')
	for i in 0 ..< len(text) {
		c := text[i]
		switch c {
		case '"', '\\':
			strings.write_byte(b, '\\')
			strings.write_byte(b, c)
		case '\b':
			strings.write_string(b, `\b`)
		case '\f':
			strings.write_string(b, `\f`)
		case '\n':
			strings.write_string(b, `\n`)
		case '\r':
			strings.write_string(b, `\r`)
		case '\t':
			strings.write_string(b, `\t`)
		case:
			if c < 0x20 {
				strings.write_string(b, `\u00`)
				strings.write_byte(b, digits[c >> 4])
				strings.write_byte(b, digits[c & 0xf])
			} else {
				strings.write_byte(b, c)
			}
		}
	}
	strings.write_byte(b, '"')
}

@(private)
Scan :: struct {
	text: string,
	at:   int,
}

@(private)
skip_space :: proc(s: ^Scan) {
	for s.at < len(s.text) {
		switch s.text[s.at] {
		case ' ', '\t', '\n', '\r':
			s.at += 1
		case:
			return
		}
	}
}

@(private)
take :: proc(s: ^Scan, c: u8) -> bool {
	skip_space(s)
	if s.at < len(s.text) && s.text[s.at] == c {
		s.at += 1
		return true
	}
	return false
}

@(private)
hex4 :: proc(s: ^Scan) -> (value: rune, ok: bool) {
	if s.at + 4 > len(s.text) {return 0, false}
	for _ in 0 ..< 4 {
		c := s.text[s.at]
		digit: rune
		switch c {
		case '0' ..= '9':
			digit = rune(c - '0')
		case 'a' ..= 'f':
			digit = rune(c - 'a') + 10
		case 'A' ..= 'F':
			digit = rune(c - 'A') + 10
		case:
			return 0, false
		}
		value = value * 16 + digit
		s.at += 1
	}
	return value, true
}

// Decodes one string after its opening quote into the temporary allocator.
@(private)
scan_string :: proc(s: ^Scan) -> (result: string, ok: bool) {
	b := strings.builder_make(context.temp_allocator)
	for s.at < len(s.text) {
		c := s.text[s.at]
		s.at += 1
		if c == '"' {return strings.to_string(b), true}
		if c < 0x20 {return "", false}
		if c != '\\' {
			strings.write_byte(&b, c)
			continue
		}
		if s.at >= len(s.text) {return "", false}
		escape := s.text[s.at]
		s.at += 1
		switch escape {
		case '"', '\\', '/':
			strings.write_byte(&b, escape)
		case 'b':
			strings.write_byte(&b, '\b')
		case 'f':
			strings.write_byte(&b, '\f')
		case 'n':
			strings.write_byte(&b, '\n')
		case 'r':
			strings.write_byte(&b, '\r')
		case 't':
			strings.write_byte(&b, '\t')
		case 'u':
			point := hex4(s) or_return
			if point >= 0xdc00 && point <= 0xdfff {return "", false}
			if point >= 0xd800 && point <= 0xdbff {
				if !strings.has_prefix(s.text[s.at:], `\u`) {return "", false}
				s.at += 2
				low := hex4(s) or_return
				if low < 0xdc00 || low > 0xdfff {return "", false}
				point = 0x10000 + (point - 0xd800) * 0x400 + (low - 0xdc00)
			}
			strings.write_rune(&b, point)
		case:
			return "", false
		}
	}
	return "", false
}

@(private)
digits_at :: proc(s: ^Scan) -> int {
	start := s.at
	for s.at < len(s.text) && s.text[s.at] >= '0' && s.text[s.at] <= '9' {
		s.at += 1
	}
	return s.at - start
}

@(private)
scan_number :: proc(s: ^Scan) -> bool {
	if s.at < len(s.text) && s.text[s.at] == '-' {s.at += 1}
	if s.at < len(s.text) && s.text[s.at] == '0' {
		s.at += 1
	} else if digits_at(s) == 0 {
		return false
	}
	if s.at < len(s.text) && s.text[s.at] == '.' {
		s.at += 1
		if digits_at(s) == 0 {return false}
	}
	if s.at < len(s.text) && (s.text[s.at] == 'e' || s.text[s.at] == 'E') {
		s.at += 1
		if s.at < len(s.text) && (s.text[s.at] == '+' || s.text[s.at] == '-') {s.at += 1}
		if digits_at(s) == 0 {return false}
	}
	return true
}

@(private)
Member :: struct {
	key, value: string,
	order:      int,
}

@(private)
member_less :: proc(a, b: Member) -> bool {
	if a.key != b.key {return a.key < b.key}
	return a.order < b.order
}

@(private)
scan_value :: proc(s: ^Scan, out: ^strings.Builder, depth: int) -> bool {
	if depth > MAX_DEPTH {return false}
	skip_space(s)
	if s.at >= len(s.text) {return false}
	switch s.text[s.at] {
	case '"':
		s.at += 1
		text := scan_string(s) or_return
		write_string(out, text)
		return true
	case '[':
		s.at += 1
		strings.write_byte(out, '[')
		if !take(s, ']') {
			for {
				scan_value(s, out, depth + 1) or_return
				if take(s, ']') {break}
				if !take(s, ',') {return false}
				strings.write_byte(out, ',')
			}
		}
		strings.write_byte(out, ']')
		return true
	case '{':
		s.at += 1
		members := make([dynamic]Member, context.temp_allocator)
		if !take(s, '}') {
			for {
				if !take(s, '"') {return false}
				key := scan_string(s) or_return
				if !take(s, ':') {return false}
				value := strings.builder_make(context.temp_allocator)
				scan_value(s, &value, depth + 1) or_return
				append(&members, Member{key, strings.to_string(value), len(members)})
				if take(s, '}') {break}
				if !take(s, ',') {return false}
			}
		}
		slice.sort_by(members[:], member_less)
		strings.write_byte(out, '{')
		first := true
		for member, i in members {
			if i + 1 < len(members) && members[i + 1].key == member.key {continue}
			if !first {strings.write_byte(out, ',')}
			first = false
			write_string(out, member.key)
			strings.write_byte(out, ':')
			strings.write_string(out, member.value)
		}
		strings.write_byte(out, '}')
		return true
	}
	for word in ([3]string{"true", "false", "null"}) {
		if strings.has_prefix(s.text[s.at:], word) {
			s.at += len(word)
			strings.write_string(out, word)
			return true
		}
	}
	start := s.at
	scan_number(s) or_return
	strings.write_string(out, s.text[start:s.at])
	return true
}

// Writes the canonical form of one complete JSON document. Scratch memory is
// taken from the temporary allocator.
canonical :: proc(text: string, out: ^strings.Builder) -> bool {
	if !utf8.valid_string(text) {return false}
	s := Scan{text = text}
	scan_value(&s, out, 0) or_return
	skip_space(&s)
	return s.at == len(s.text)
}

// The readers below take canonical text only and return exact canonical slices.

// One member of a canonical object.
json_member :: proc(object, key: string) -> (value: string, found: bool) {
	s := Scan{text = object}
	if !take(&s, '{') || take(&s, '}') {return "", false}
	for {
		take(&s, '"') or_return
		name := scan_string(&s) or_return
		take(&s, ':') or_return
		start := s.at
		ignored := strings.builder_make(context.temp_allocator)
		scan_value(&s, &ignored, 0) or_return
		if name == key {return s.text[start:s.at], true}
		take(&s, ',') or_return
	}
}

// The items of a canonical array, in the temporary allocator.
json_elements :: proc(array: string) -> (items: [dynamic]string, ok: bool) {
	items = make([dynamic]string, context.temp_allocator)
	s := Scan{text = array}
	if !take(&s, '[') {return items, false}
	if take(&s, ']') {return items, true}
	for {
		start := s.at
		ignored := strings.builder_make(context.temp_allocator)
		if !scan_value(&s, &ignored, 0) {return items, false}
		append(&items, s.text[start:s.at])
		if take(&s, ']') {return items, true}
		if !take(&s, ',') {return items, false}
	}
}

// The decoded text of a canonical string value.
json_text :: proc(value: string) -> (string, bool) {
	s := Scan{text = value}
	if !take(&s, '"') {return "", false}
	text, ok := scan_string(&s)
	return text, ok && s.at == len(s.text)
}

// The historical request payload. variables must already be canonical.
payload :: proc(b: ^strings.Builder, workflow, config, variables: string) {
	strings.write_string(b, `{"specialistConfig":`)
	write_string(b, config)
	strings.write_string(b, `,"variables":`)
	strings.write_string(b, variables)
	strings.write_string(b, `,"workflow":`)
	write_string(b, workflow)
	strings.write_byte(b, '}')
}
