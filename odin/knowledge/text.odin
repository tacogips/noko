package knowledge

import "core:crypto/sha2"
import "core:mem"
import "core:unicode"
import "core:unicode/utf8"

content_id_of :: proc(data: []u8) -> Content_ID {
	ctx: sha2.Context_256
	out: Content_ID
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	sha2.final(&ctx, out[:])
	return out
}

HEX_DIGITS := "0123456789abcdef"

content_hex :: proc(id: Content_ID) -> (out: [64]u8) {
	for b, i in id {
		out[2 * i] = HEX_DIGITS[b >> 4]
		out[2 * i + 1] = HEX_DIGITS[b & 15]
	}
	return
}

content_parse :: proc(text: string) -> (id: Content_ID, ok: bool) {
	if len(text) != 64 {return {}, false}
	nibble :: proc(c: u8) -> (u8, bool) {
		switch {
		case c >= '0' && c <= '9': return c - '0', true
		case c >= 'a' && c <= 'f': return c - 'a' + 10, true
		}
		return 0, false
	}
	for i in 0 ..< 32 {
		hi, hok := nibble(text[2 * i])
		lo, lok := nibble(text[2 * i + 1])
		if !hok || !lok {return {}, false}
		id[i] = hi << 4 | lo
	}
	return id, true
}

// Copy borrowed text into caller-chosen storage.
dup :: proc(text: string, a: mem.Allocator) -> (string, bool) {
	if len(text) == 0 {return "", true}
	buf, err := mem.alloc_bytes(len(text), 1, a)
	if err != .None {return "", false}
	copy(buf, text)
	return string(buf), true
}

drop :: proc(text: string, a: mem.Allocator) {
	if len(text) > 0 {delete(text, a)}
}

is_space :: proc(c: u8) -> bool {
	return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\v' || c == '\f'
}

trim :: proc(text: string) -> string {
	lo, hi := 0, len(text)
	for lo < hi && is_space(text[lo]) {lo += 1}
	for hi > lo && is_space(text[hi - 1]) {hi -= 1}
	return text[lo:hi]
}

// Exact UTF-8 with no NUL, within the bound.
utf8_clean :: proc(text: string, max: int) -> bool {
	if len(text) > max {return false}
	for c in transmute([]u8)text {
		if c == 0 {return false}
	}
	return utf8.valid_string(text)
}

// Names and tag values: clean, nonblank, at most 256 bytes.
name_valid :: proc(text: string) -> bool {
	return utf8_clean(text, MAX_NAME) && len(trim(text)) > 0
}

// Folding for reserved chat-log markers: ASCII case, separators and
// whitespace (including common Unicode spaces) are all ignored.
chat_alias :: proc(text: string) -> bool {
	want := "chatlog"
	k := 0
	for r in text {
		switch r {
		case ' ', '\t', '\n', '\r', '\v', '\f', '-', '_', '.', 0xA0, 0x3000, 0x2000 ..= 0x200B, 0xFEFF:
			continue
		}
		c := r
		if c >= 'A' && c <= 'Z' {c += 32}
		if k >= len(want) || c != rune(want[k]) {return false}
		k += 1
	}
	return k == len(want)
}

// Trusted ingest may carry reserved chat-log markers; nobody may carry the
// reserved owner: prefix.
topic_check :: proc(topic: string, trusted := false) -> Reason {
	if !name_valid(topic) {return .Invalid_Topic}
	if len(topic) >= len(RESERVED_OWNER) && topic[:len(RESERVED_OWNER)] == RESERVED_OWNER {return .Invalid_Topic}
	if !trusted && chat_alias(topic) {return .Reserved_Marker}
	return .None
}

tag_less :: proc(a, b: Tag) -> bool {
	if a.class != b.class {return a.class < b.class}
	if a.custom != b.custom {return a.custom < b.custom}
	return a.value < b.value
}

tag_equal :: proc(a, b: Tag) -> bool {
	return a.class == b.class && a.custom == b.custom && a.value == b.value
}

tag_check :: proc(t: Tag, trusted := false) -> Reason {
	if u8(t.class) > u8(Tag_Class.Custom) {return .Invalid_Tag}
	if t.class == .Custom {
		if !trusted && chat_alias(t.custom) {return .Reserved_Marker}
		if len(t.custom) < 1 || len(t.custom) > MAX_CUSTOM_CLASS {return .Invalid_Tag}
		for c in transmute([]u8)t.custom {
			if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-') {return .Invalid_Tag}
		}
	} else if len(t.custom) != 0 {
		return .Invalid_Tag
	}
	if !name_valid(t.value) {return .Invalid_Tag}
	if !trusted && t.class == .Category && chat_alias(t.value) {return .Reserved_Marker}
	if t.class == .Topic {
		if len(t.value) >= len(RESERVED_OWNER) && t.value[:len(RESERVED_OWNER)] == RESERVED_OWNER {return .Invalid_Tag}
		if !trusted && chat_alias(t.value) {return .Reserved_Marker}
	}
	return .None
}

// Validate borrowed tags and return an owned, sorted, duplicate-free copy.
tags_clone :: proc(tags: []Tag, a: mem.Allocator, trusted := false) -> (out: []Tag, why: Reason) {
	if len(tags) > MAX_TAGS {return nil, .Too_Large}
	for t in tags {
		if r := tag_check(t, trusted); r != .None {return nil, r}
	}
	order: [MAX_TAGS]Tag
	n := 0
	for t in tags {
		i := n
		for i > 0 && tag_less(t, order[i - 1]) {
			order[i] = order[i - 1]
			i -= 1
		}
		order[i] = t
		n += 1
	}
	m := 0
	for i in 0 ..< n {
		if m > 0 && tag_equal(order[m - 1], order[i]) {continue}
		order[m] = order[i]
		m += 1
	}
	n = m
	if n == 0 {return nil, .None}
	buf, err := make([]Tag, n, a)
	if err != .None {return nil, .Out_Of_Memory}
	for i in 0 ..< n {
		c, ok1 := dup(order[i].custom, a)
		v, ok2 := dup(order[i].value, a)
		if !ok1 || !ok2 {
			drop(c, a)
			drop(v, a)
			tags_release(buf, a) // zeroed tail rows release as empty; frees buf once
			return nil, .Out_Of_Memory
		}
		buf[i] = Tag{order[i].class, c, v}
	}
	return buf, .None
}

tags_release :: proc(tags: []Tag, a: mem.Allocator) {
	for t in tags {
		drop(t.custom, a)
		drop(t.value, a)
	}
	if len(tags) > 0 {delete(tags, a)}
}

tags_copy :: proc(tags: []Tag, a: mem.Allocator) -> (out: []Tag, ok: bool) {
	if len(tags) == 0 {return nil, true}
	buf, err := make([]Tag, len(tags), a)
	if err != .None {return nil, false}
	for t, i in tags {
		c, ok1 := dup(t.custom, a)
		v, ok2 := dup(t.value, a)
		if !ok1 || !ok2 {
			drop(c, a)
			drop(v, a)
			tags_release(buf, a) // zeroed tail rows release as empty; frees buf once
			return nil, false
		}
		buf[i] = Tag{t.class, c, v}
	}
	return buf, true
}

@(private)
token_char :: proc(c: u8) -> bool {
	return c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '-' || c == '_'
}

// One pass over a borrowed document. A synthetic secret is "sk-" at a token
// boundary followed by at least eight token characters. With dst empty only
// the output length is computed.
@(private)
redact_pass :: proc(text: string, dst: []u8) -> int {
	out, i := 0, 0
	for i < len(text) {
		if i + 3 <= len(text) && text[i] == 's' && text[i + 1] == 'k' && text[i + 2] == '-' && (i == 0 || !token_char(text[i - 1])) {
			j := i + 3
			for j < len(text) && token_char(text[j]) {j += 1}
			if j - i - 3 >= 8 {
				if len(dst) > 0 {copy(dst[out:], REDACTED)}
				out += len(REDACTED)
				i = j
				continue
			}
		}
		if len(dst) > 0 {dst[out] = text[i]}
		out += 1
		i += 1
	}
	return out
}

// Validate and redact Markdown into owned storage. The bound applies to the
// borrowed input and to the stored result.
markdown_prepare :: proc(text: string, a: mem.Allocator) -> (out: string, why: Reason) {
	if len(text) > MAX_MARKDOWN {return "", .Too_Large}
	if !utf8_clean(text, MAX_MARKDOWN) {return "", .Invalid_Text}
	n := redact_pass(text, nil)
	if n > MAX_MARKDOWN {return "", .Too_Large}
	if n == 0 {return "", .None}
	buf, err := mem.alloc_bytes(n, 1, a)
	if err != .None {return "", .Out_Of_Memory}
	redact_pass(text, buf)
	return string(buf), .None
}

// The first line beginning "# " wins, else the first nonempty line. Result
// borrows the document and is at most 200 bytes on a rune boundary.
derive_title :: proc(markdown: string) -> string {
	cap_title :: proc(s: string) -> string {
		if len(s) <= MAX_TITLE {return s}
		end := MAX_TITLE
		for end > 0 && (s[end] & 0xC0) == 0x80 {end -= 1}
		return s[:end]
	}
	first := ""
	have := false
	start := 0
	for start <= len(markdown) {
		end := start
		for end < len(markdown) && markdown[end] != '\n' {end += 1}
		line := markdown[start:end]
		if len(line) >= 2 && line[0] == '#' && line[1] == ' ' {return cap_title(trim(line[2:]))}
		if !have {
			t := trim(line)
			if len(t) > 0 {
				first = t
				have = true
			}
		}
		start = end + 1
	}
	return cap_title(first)
}

// Letters and digits of any script count; punctuation, symbols and spaces
// separate. Japanese text is preserved.
@(private)
slug_rune :: proc(r: rune) -> bool {
	switch {
	case r < 0x80: return r >= '0' && r <= '9' || r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z'
	case r < 0xC0, r == 0xD7, r == 0xF7: return false
	case r >= 0x2000 && r <= 0x2BFF: return false // punctuation, arrows, math, symbols
	case r >= 0x3000 && r <= 0x3004, r >= 0x3008 && r <= 0x3020, r == 0x3030, r == 0x30FB: return false
	case r >= 0xFE00 && r <= 0xFE6F, r == 0xFFFD, r >= 0xD800 && r <= 0xDFFF: return false
	case r >= 0xFF01 && r <= 0xFF0F, r >= 0xFF1A && r <= 0xFF20, r >= 0xFF3B && r <= 0xFF40, r >= 0xFF5B && r <= 0xFF65: return false
	case r >= 0x1F000 && r <= 0x1FFFF: return false
	}
	return true
}

@(private)
Slug_Sink :: struct {
	compare: bool,
	buf:     []u8,
	at:      int,
	ok:      bool,
}

@(private)
slug_emit :: proc(s: ^Slug_Sink, bytes: []u8) {
	if s.at + len(bytes) > len(s.buf) {
		s.ok = false
		return
	}
	for b, i in bytes {
		if s.compare {
			if s.buf[s.at + i] != b {s.ok = false}
		} else {
			s.buf[s.at + i] = b
		}
	}
	s.at += len(bytes)
}

@(private)
slug_walk :: proc(title: string, s: ^Slug_Sink) {
	pending := false
	s.ok = true
	for r in trim(title) {
		if slug_rune(r) {
			if pending && s.at > 0 {slug_emit(s, []u8{'-'})}
			pending = false
			enc, n := utf8.encode_rune(unicode.to_lower(r))
			slug_emit(s, enc[:n])
		} else {
			pending = true
		}
	}
}

// Lowercased title slug with punctuation runs collapsed to one hyphen.
slug_of :: proc(title: string, a: mem.Allocator) -> (string, bool) {
	buf, err := mem.alloc_bytes(len(title) * 2 + 4, 1, a)
	if err != .None {return "", false}
	s := Slug_Sink{buf = buf}
	slug_walk(title, &s)
	if !s.ok {
		delete(buf, a)
		return "", false
	}
	if s.at == 0 {
		// An empty slug owns nothing: drop() never frees zero-length text.
		delete(buf, a)
		return "", true
	}
	return string(buf[:s.at]), true
}

// Compare the slug of title against an already computed slug without
// allocating.
slug_matches :: proc(title: string, want: string) -> bool {
	s := Slug_Sink{compare = true, buf = transmute([]u8)want}
	slug_walk(title, &s)
	return s.ok && s.at == len(want)
}
