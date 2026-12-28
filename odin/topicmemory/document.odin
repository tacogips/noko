// The canonical redacted snapshot and its strict Markdown codec.
package topicmemory

import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import kn "../knowledge"

MAX_DOCUMENT :: 32 * 1024 * 1024
MAX_FIELD :: 4000
MAX_ENTRIES :: 500
EMPTY :: "## Instructions\n## Preferences\n## Notes\n## History\n"

Failure :: enum {
	Denied, None, Usage, Invalid, Allocation, Limit, Stale, Missing, Conflict,
	Unsafe, Busy, Corrupt, IO, Uncertain,
}

Section :: enum {Instructions, Preferences, Notes, History}
HEADINGS :: [4]string{"## Instructions", "## Preferences", "## Notes", "## History"}

Entry :: struct {
	section: Section,
	id, text: string,
}

// A trusted synchronous registration source. Strings are borrowed for the
// invocation. Empty registrations are invalid.
Redactor :: struct {
	literals: []string,
}

@(private)
Buffer :: struct {
	bytes: [dynamic]u8,
	limit: int,
	failure: Failure,
}

@(private)
put :: proc(b: ^Buffer, s: string) {
	if b.failure != .None {return}
	if len(s) > b.limit - len(b.bytes) {
		b.failure = .Limit
		return
	}
	if _, err := append(&b.bytes, ..transmute([]u8)s); err != nil {b.failure = .Allocation}
}

// JSON escaping shared by the stored representation and consumers.
escape_json :: proc(bytes: ^[dynamic]u8, text: string, limit: int) -> Failure {
	b := Buffer{bytes^, limit, .None}
	quoted(&b, text)
	bytes^ = b.bytes
	return b.failure
}

@(private)
quoted :: proc(b: ^Buffer, s: string) {
	put(b, "\"")
	start := 0
	for c, i in transmute([]u8)s {
		escape: string
		switch c {
		case '"': escape = "\\\""
		case '\\': escape = "\\\\"
		case:
			if c >= 32 {continue}
			hex := "0123456789abcdef"
			code := [6]u8{'\\', 'u', '0', '0', hex[c >> 4], hex[c & 15]}
			put(b, s[start:i])
			put(b, string(code[:]))
			start = i + 1
			continue
		}
		put(b, s[start:i])
		put(b, escape)
		start = i + 1
	}
	put(b, s[start:])
	put(b, "\"")
}

@(private)
json_space :: proc(s: ^string) {
	for len(s^) > 0 && (s^[0] == ' ' || s^[0] == '\t' || s^[0] == '\r') {s^ = s^[1:]}
}

@(private)
consume :: proc(s: ^string, byte: u8) -> bool {
	json_space(s)
	if len(s^) == 0 || s^[0] != byte {return false}
	s^ = s^[1:]
	return true
}

@(private)
hex_quad :: proc(s: ^string) -> (rune, bool) {
	if len(s^) < 4 {return 0, false}
	code: rune
	for c in transmute([]u8)s^[:4] {
		code *= 16
		switch {
		case c >= '0' && c <= '9': code += rune(c-'0')
		case c >= 'a' && c <= 'f': code += rune(c-'a'+10)
		case c >= 'A' && c <= 'F': code += rune(c-'A'+10)
		case: return 0, false
		}
	}
	s^ = s^[4:]
	return code, true
}

@(private)
unicode_escape :: proc(s: ^string) -> (rune, bool) {
	first, ok := hex_quad(s)
	if !ok {return 0, false}
	if first < 0xd800 || first >= 0xe000 {return first, true}
	if first >= 0xdc00 || !strings.has_prefix(s^, "\\u") {return 0, false}
	s^ = s^[2:]
	second, valid := hex_quad(s)
	if !valid || second < 0xdc00 || second >= 0xe000 {return 0, false}
	return 0x10000 + (first-0xd800)*1024 + (second-0xdc00), true
}

@(private)
take_string :: proc(s: ^string, a: mem.Allocator) -> (string, Failure) {
	if !consume(s, '"') {return "", .Invalid}
	decoded: [MAX_FIELD]u8 = ---
	n := 0
	for len(s^) > 0 {
		c := s^[0]
		s^ = s^[1:]
		if c == '"' {
			if !utf8.valid_string(string(decoded[:n])) {return "", .Invalid}
			value, err := strings.clone(string(decoded[:n]), a)
			return value, .None if err == nil else .Allocation
		}
		if c < 32 || n == len(decoded) {return "", .Invalid}
		if c == '\\' {
			if len(s^) == 0 {return "", .Invalid}
			c = s^[0]
			s^ = s^[1:]
			switch c {
			case 'u':
				r, ok := unicode_escape(s)
				if !ok || r == 0 {return "", .Invalid}
				bytes, size := utf8.encode_rune(r)
				if size > len(decoded)-n {return "", .Invalid}
				n += copy(decoded[n:], bytes[:size])
				continue
			case 'b': c = '\b'
			case 'f': c = '\f'
			case 'n': c = '\n'
			case 'r': c = '\r'
			case 't': c = '\t'
			case '"', '\\', '/':
			case: return "", .Invalid
			}
		}
		decoded[n] = c
		n += 1
	}
	return "", .Invalid
}

@(private)
entry_parse :: proc(line: string, a: mem.Allocator) -> (e: Entry, failure: Failure) {
	// Each byte can use at most six JSON bytes. Bound the encoded line before decoding.
	if len(line) > 12 * MAX_FIELD + 128 || !strings.has_prefix(line, "- ") {return {}, .Invalid}
	tail := line[2:]
	if !consume(&tail, '{') {return {}, .Invalid}
	have_id, have_text := false, false
	for i in 0..<2 {
		if i != 0 && !consume(&tail, ',') {return {}, .Invalid}
		key, key_failure := take_string(&tail, a)
		if key_failure != .None {return {}, key_failure}
		if !consume(&tail, ':') {return {}, .Invalid}
		value, value_failure := take_string(&tail, a)
		if value_failure != .None {return {}, value_failure}
		switch key {
		case "id":
			if have_id || value == "" {return {}, .Invalid}
			e.id, have_id = value, true
		case "text":
			if have_text {return {}, .Invalid}
			e.text, have_text = value, true
		case: return {}, .Invalid
		}
	}
	if !consume(&tail, '}') {return {}, .Invalid}
	json_space(&tail)
	if tail != "" || !have_id || !have_text {return {}, .Invalid}
	return e, .None
}

@(private)
redact :: proc(s: string, redactor: Redactor, a: mem.Allocator) -> (string, Failure) {
	// Match longest registered literal at each input position in one pass.
	b := Buffer{limit = MAX_FIELD, failure = .None}
	b.bytes.allocator = a
	start, i := 0, 0
	for i < len(s) {
		n := 0
		for secret in redactor.literals {
			if len(secret) > n && strings.has_prefix(s[i:], secret) {n = len(secret)}
		}
		if n == 0 {i += 1; continue}
		put(&b, s[start:i])
		put(&b, kn.REDACTED)
		i += n
		start = i
	}
	put(&b, s[start:])
	if b.failure != .None {return "", b.failure}
	out, why := kn.markdown_prepare(string(b.bytes[:]), a)
	if why == .Out_Of_Memory {return "", .Allocation}
	if why != .None || len(out) > MAX_FIELD {return "", .Invalid}
	for secret in redactor.literals {
		if strings.contains(out, secret) {return "", .Invalid}
	}
	return out, .None
}

// Entries and canonical bytes belong to the supplied operation arena.
// When stored is true, validate by requiring byte-identical normalization.
decode :: proc(input: string, redactor: Redactor, stored: bool, a: mem.Allocator) -> ([dynamic]Entry, string, Failure) {
	if len(input) > MAX_DOCUMENT {return nil, "", .Limit}
	if !utf8.valid_string(input) || !strings.has_suffix(input, "\n") {return nil, "", .Invalid}
	for secret in redactor.literals {
		if secret == "" || !utf8.valid_string(secret) {return nil, "", .Invalid}
	}
	entries: [dynamic]Entry
	entries.allocator = a
	b := Buffer{limit = MAX_DOCUMENT, failure = .None}
	b.bytes.allocator = a
	headings := HEADINGS
	section := -1
	history_count := 0
	tail := input
	for tail != "" {
		end := strings.index_byte(tail, '\n')
		line := tail[:end]
		tail = tail[end + 1:]
		if section + 1 < len(HEADINGS) && line == headings[section + 1] {
			section += 1
			put(&b, line)
			put(&b, "\n")
			continue
		}
		if section < 0 {return nil, "", .Invalid}
		e, parsed := entry_parse(line, a)
		if parsed != .None {return nil, "", parsed}
		e.section = Section(section)
		if e.section == .History {history_count += 1}
		if len(entries) >= MAX_ENTRIES || history_count > 50 {return nil, "", .Limit}
		f: Failure
		e.id, f = redact(e.id, redactor, a)
		if f != .None {return nil, "", f}
		e.text, f = redact(e.text, redactor, a)
		if f != .None {return nil, "", f}
		// Check both before and after redaction. A deterministic redactor
		// maps repeated raw IDs to repeated normalized IDs.
		for prior in entries {
			if prior.id == e.id {return nil, "", .Invalid}
		}
		if _, err := append(&entries, e); err != nil {return nil, "", .Allocation}
		put(&b, "- {\"id\":")
		quoted(&b, e.id)
		put(&b, ",\"text\":")
		quoted(&b, e.text)
		put(&b, "}\n")
		if b.failure != .None {return nil, "", b.failure}
	}
	if b.failure != .None {return nil, "", b.failure}
	destination := string(b.bytes[:])
	if section != len(HEADINGS) - 1 || (stored && destination != input) {return nil, "", .Invalid}
	return entries, destination, .None
}
