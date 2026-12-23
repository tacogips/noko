package authcli

// The admitted TOML subset of the Noko config file
// (docs/migration/noko-local-user-management.md). Every construct outside the
// subset refuses the whole file. All memory comes from the caller arena.

import au "../authusers"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"

@(private)
Kind :: enum u8 {
	String,
	Bool,
	Integer,
	Array,
}

@(private)
Entry :: struct {
	table, key: string,
	kind:       Kind,
	text:       string, // decoded value of a string
}

@(private)
Name_Use :: enum u8 {
	Value,
	Header,
	Implicit_Table,
}

@(private)
Toml :: struct {
	data:      string,
	at:        int,
	allocator: mem.Allocator,
	table:     string,
	names:     map[string]Name_Use,
	headers:   [dynamic]string,
	entries:   [dynamic]Entry,
}

@(private)
peek :: proc(p: ^Toml) -> u8 {
	return p.data[p.at] if p.at < len(p.data) else 0
}

@(private)
skip_blank :: proc(p: ^Toml) {
	for p.at < len(p.data) && (p.data[p.at] == ' ' || p.data[p.at] == '\t') {p.at += 1}
}

@(private)
eat_byte :: proc(p: ^Toml, c: u8) -> bool {
	if p.at >= len(p.data) || p.data[p.at] != c {return false}
	p.at += 1
	return true
}

// An optional comment and a line end, or the end of the file.
@(private)
line_end :: proc(p: ^Toml) -> bool {
	skip_blank(p)
	if eat_byte(p, '#') {
		for p.at < len(p.data) {
			c := p.data[p.at]
			if c == '\n' || c == '\r' {break}
			if (c < 0x20 && c != '\t') || c == 0x7F {return false}
			p.at += 1
		}
	}
	if p.at >= len(p.data) {return true}
	_ = eat_byte(p, '\r')
	return eat_byte(p, '\n')
}

@(private)
bare_name :: proc(p: ^Toml) -> (string, bool) {
	start := p.at
	loop: for p.at < len(p.data) {
		switch p.data[p.at] {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_', '-':
			p.at += 1
		case:
			break loop
		}
	}
	return p.data[start:p.at], p.at > start
}

@(private)
string_value :: proc(p: ^Toml) -> (text: string, ok: bool) {
	quote := peek(p)
	if quote != '"' && quote != '\'' {return "", false}
	// Multiline strings are outside the subset.
	if p.at + 2 < len(p.data) && p.data[p.at + 1] == quote && p.data[p.at + 2] == quote {return "", false}
	p.at += 1
	b := strings.builder_make(p.allocator)
	for p.at < len(p.data) {
		c := p.data[p.at]
		p.at += 1
		if c == quote {return strings.to_string(b), true}
		if (c < 0x20 && c != '\t') || c == 0x7F {return "", false}
		if c != '\\' || quote == '\'' {
			strings.write_byte(&b, c)
			continue
		}
		if p.at >= len(p.data) {return "", false}
		escape := p.data[p.at]
		p.at += 1
		switch escape {
		case 'b':
			strings.write_byte(&b, '\b')
		case 't':
			strings.write_byte(&b, '\t')
		case 'n':
			strings.write_byte(&b, '\n')
		case 'f':
			strings.write_byte(&b, '\f')
		case 'r':
			strings.write_byte(&b, '\r')
		case '"', '\\':
			strings.write_byte(&b, escape)
		case 'u', 'U':
			width := 4 if escape == 'u' else 8
			if p.at + width > len(p.data) {return "", false}
			value: u32
			for _ in 0 ..< width {
				switch d := p.data[p.at]; d {
				case '0' ..= '9':
					value = value << 4 | u32(d - '0')
				case 'a' ..= 'f':
					value = value << 4 | u32(d - 'a' + 10)
				case 'A' ..= 'F':
					value = value << 4 | u32(d - 'A' + 10)
				case:
					return "", false
				}
				p.at += 1
			}
			if value > 0x10FFFF || (value >= 0xD800 && value <= 0xDFFF) {return "", false}
			encoded, size := utf8.encode_rune(rune(value))
			strings.write_string(&b, string(encoded[:size]))
		case:
			return "", false
		}
	}
	return "", false
}

// A decimal integer that fits a signed 64 bit value.
@(private)
integer_value :: proc(p: ^Toml) -> bool {
	negative := eat_byte(p, '-')
	if !negative {_ = eat_byte(p, '+')}
	limit := u64(max(i64))
	if negative {limit += 1}
	first := peek(p)
	if first < '0' || first > '9' {return false}
	value: u64
	count := 0
	for {
		c := peek(p)
		if c >= '0' && c <= '9' {
			if count > 0 && first == '0' {return false}
			digit := u64(c - '0')
			if value > (limit - digit) / 10 {return false}
			value = value * 10 + digit
			count += 1
			p.at += 1
		} else if c == '_' {
			p.at += 1
			if d := peek(p); d < '0' || d > '9' {return false}
		} else {
			return true
		}
	}
}

// Blank space, newlines and comments between array elements.
@(private)
array_space :: proc(p: ^Toml) -> bool {
	for {
		skip_blank(p)
		switch peek(p) {
		case '#', '\r', '\n':
			if !line_end(p) {return false}
		case:
			return true
		}
	}
}

@(private)
value_of :: proc(p: ^Toml, entry: ^Entry) -> bool {
	switch peek(p) {
	case '"', '\'':
		entry.kind = .String
		text, ok := string_value(p)
		entry.text = text
		return ok
	case '[':
		entry.kind = .Array
		p.at += 1
		for {
			if !array_space(p) {return false}
			if eat_byte(p, ']') {return true}
			if _, ok := string_value(p); !ok {return false}
			if !array_space(p) {return false}
			if eat_byte(p, ']') {return true}
			if !eat_byte(p, ',') {return false}
		}
	case 't', 'f':
		entry.kind = .Bool
		word, _ := bare_name(p)
		return word == "true" || word == "false"
	}
	entry.kind = .Integer
	return integer_value(p)
}

@(private)
header_line :: proc(p: ^Toml) -> bool {
	first := bare_name(p) or_return
	name := first
	if eat_byte(p, '.') {
		second := bare_name(p) or_return
		name = strings.concatenate({first, ".", second}, p.allocator)
		if use, found := p.names[first]; found {
			if use == .Value {return false}
		} else {
			p.names[first] = .Implicit_Table
		}
	}
	if !eat_byte(p, ']') {return false}
	if use, found := p.names[name]; found && use != .Implicit_Table {return false}
	p.names[name] = .Header
	p.table = name
	append(&p.headers, name)
	return line_end(p)
}

@(private)
key_line :: proc(p: ^Toml) -> bool {
	key := bare_name(p) or_return
	skip_blank(p)
	if !eat_byte(p, '=') {return false}
	skip_blank(p)
	full := key
	if p.table != "" {full = strings.concatenate({p.table, ".", key}, p.allocator)}
	if full in p.names {return false}
	p.names[full] = .Value
	entry := Entry{table = p.table, key = key}
	if !value_of(p, &entry) {return false}
	append(&p.entries, entry)
	return line_end(p)
}

@(private)
parse_toml :: proc(data: string, allocator: mem.Allocator) -> (p: Toml, ok: bool) {
	p.data = data
	p.allocator = allocator
	p.names = make(map[string]Name_Use, 16, allocator)
	p.headers = make([dynamic]string, allocator)
	p.entries = make([dynamic]Entry, allocator)
	if !utf8.valid_string(data) {return p, false}
	for p.at < len(p.data) {
		skip_blank(&p)
		switch peek(&p) {
		case '#', '\r', '\n':
			if !line_end(&p) {return p, false}
		case '[':
			p.at += 1
			if !header_line(&p) {return p, false}
		case:
			if p.at >= len(p.data) {break}
			if !key_line(&p) {return p, false}
		}
	}
	return p, true
}

@(private)
Settings :: struct {
	database, artifact_root, event_root, web_auth_root: string,
}

// A path with at least `depth` named components and no "..".
@(private)
admitted_path :: proc(path: string, depth: int) -> bool {
	if len(path) == 0 || path[0] != '/' {return false}
	for i in 0 ..< len(path) {
		if path[i] < 0x20 || path[i] == 0x7F {return false}
	}
	named := 0
	rest := path
	for part in strings.split_iterator(&rest, "/") {
		if part == ".." {return false}
		if part != "" && part != "." {named += 1}
	}
	return named >= depth
}

@(private)
plain_word :: proc(text: string) -> bool {
	for r in text {
		if au.is_white_space(r) {return false}
	}
	return len(text) > 0
}

// Strict rules of the known tables. Other keys and tables are ignored.
@(private)
admit_tables :: proc(p: ^Toml) -> (s: Settings, ok: bool) {
	for header in p.headers {
		if strings.has_prefix(header, "paths.") || strings.has_prefix(header, "tools.") {return {}, false}
	}
	for entry in p.entries {
		string_entry := entry.kind == .String
		switch entry.table {
		case "":
			if entry.key == "paths" || entry.key == "tools" {return {}, false}
		case "paths":
			if !string_entry {return {}, false}
			// The database needs a filename below a non-root parent.
			depth := 2 if entry.key == "database" else 1
			if !admitted_path(entry.text, depth) {return {}, false}
			switch entry.key {
			case "database":
				s.database = entry.text
			case "artifact_root":
				s.artifact_root = entry.text
			case "event_root":
				s.event_root = entry.text
			case "web_auth_root":
				s.web_auth_root = entry.text
			case:
				return {}, false
			}
		case "tools":
			if entry.key != "git_executable" && entry.key != "voice_helper_path" {return {}, false}
			if !string_entry || !admitted_path(entry.text, 0) {return {}, false}
		case "plugin":
			if entry.key == "catalog" {return {}, false}
		case "plugin.catalog":
			switch entry.key {
			case "url", "registry_id":
				if !string_entry {return {}, false}
			case "keys":
				if entry.kind != .Array {return {}, false}
			case:
				return {}, false
			}
		case "sandbox":
			if entry.key == "default_container" {return {}, false}
		case "sandbox.default_container":
			if !string_entry {return {}, false}
			switch entry.key {
			case "profile", "image":
				if !plain_word(entry.text) {return {}, false}
			case "runtime":
				if entry.text != "apple-container" && entry.text != "docker" && entry.text != "podman" {return {}, false}
			case:
				return {}, false
			}
		}
	}
	return s, true
}
