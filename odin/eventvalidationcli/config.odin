package eventvalidationcli

// A narrow reader of the historical config.toml. It accepts a strict TOML
// subset: tables with bare dotted names, bare keys, one line basic or literal
// strings, integers, booleans and one line string arrays. Anything else is
// refused. Only paths.event_root is returned. No configured resource is read.

import "core:strings"
import "core:unicode/utf8"

@(private)
MAX_LINES :: 4096

// The Rust syntax rule for configured absolute paths.
@(private)
absolute_ok :: proc(path: string) -> bool {
	if len(path) == 0 || path[0] != '/' || strings.index_byte(path, 0) >= 0 || strings.index_byte(path, '\\') >= 0 {
		return false
	}
	rest := path
	for {
		at := strings.index_byte(rest, '/')
		part := rest if at < 0 else rest[:at]
		if part == ".." {
			return false
		}
		if at < 0 {
			return true
		}
		rest = rest[at + 1:]
	}
}

@(private)
bare_ok :: proc(key: string) -> bool {
	if len(key) == 0 {
		return false
	}
	for i in 0 ..< len(key) {
		c := key[i]
		if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-') {
			return false
		}
	}
	return true
}

@(private)
table_name_ok :: proc(name: string) -> bool {
	rest := name
	for {
		at := strings.index_byte(rest, '.')
		if at < 0 {
			return bare_ok(rest)
		}
		if !bare_ok(rest[:at]) {
			return false
		}
		rest = rest[at + 1:]
	}
}

@(private)
trailing_ok :: proc(rest: string) -> bool {
	tail := strings.trim_left(rest, " \t")
	return tail == "" || tail[0] == '#'
}

// Parses one quoted string at the start of text. The result borrows from text
// or from the temporary allocator.
@(private)
quoted :: proc(text: string) -> (value: string, rest: string, ok: bool) {
	if len(text) < 2 || (text[0] != '"' && text[0] != '\'') {
		return
	}
	quote := text[0]
	if len(text) >= 3 && text[1] == quote && text[2] == quote {
		return // multi line strings are not supported
	}
	out := strings.builder_make(context.temp_allocator)
	for i := 1; i < len(text); i += 1 {
		c := text[i]
		if c == quote {
			return strings.to_string(out), text[i + 1:], true
		}
		if (c < 0x20 && c != '\t') || c == 0x7f {
			return
		}
		if c == '\\' && quote == '"' {
			i += 1
			if i >= len(text) {
				return
			}
			switch text[i] {
			case '"', '\\':
				c = text[i]
			case 'n':
				c = '\n'
			case 't':
				c = '\t'
			case 'r':
				c = '\r'
			case 'b':
				c = '\b'
			case 'f':
				c = '\f'
			case:
				return
			}
		}
		strings.write_byte(&out, c)
	}
	return
}

@(private)
Value_Kind :: enum u8 {
	String,
	Other, // integer or boolean
	Strings,
}

@(private)
value_of :: proc(text: string) -> (kind: Value_Kind, value: string, ok: bool) {
	if text == "" {
		return
	}
	switch text[0] {
	case '"', '\'':
		parsed, rest, good := quoted(text)
		return .String, parsed, good && trailing_ok(rest)
	case '[':
		rest := strings.trim_left(text[1:], " \t")
		for {
			if rest != "" && rest[0] == ']' {
				return .Strings, "", trailing_ok(rest[1:])
			}
			_, after, good := quoted(rest)
			if !good {
				return
			}
			rest = strings.trim_left(after, " \t")
			if rest != "" && rest[0] == ',' {
				rest = strings.trim_left(rest[1:], " \t")
			} else if rest == "" || rest[0] != ']' {
				return
			}
		}
	}
	word := text
	if hash := strings.index_byte(word, '#'); hash >= 0 {
		word = word[:hash]
	}
	word = strings.trim_right(word, " \t")
	if word == "true" || word == "false" {
		return .Other, "", true
	}
	digits := word
	if len(digits) > 0 && (digits[0] == '+' || digits[0] == '-') {
		digits = digits[1:]
	}
	if len(digits) == 0 || len(digits) > 18 || (len(digits) > 1 && digits[0] == '0') {
		return
	}
	for i in 0 ..< len(digits) {
		if digits[i] < '0' || digits[i] > '9' {
			return
		}
	}
	return .Other, "", true
}

@(private)
url_ok :: proc(url: string) -> bool {
	secure := strings.has_prefix(url, "https://")
	if !secure && !strings.has_prefix(url, "http://") {
		return false
	}
	for r in url {
		if r <= ' ' || r == 0x7f || r == '\\' {
			return false
		}
	}
	rest := url[8 if secure else 7:]
	end := strings.index_any(rest, "/?#")
	authority := rest if end < 0 else rest[:end]
	host, port := authority, ""
	if strings.has_prefix(authority, "[") {
		close_at := strings.index_byte(authority, ']')
		if close_at < 0 || authority[:close_at + 1] != "[::1]" {
			return false
		}
		host, port = authority[:close_at + 1], authority[close_at + 1:]
	} else {
		if colon := strings.index_byte(authority, ':'); colon >= 0 {
			host, port = authority[:colon], authority[colon:]
		}
		if len(host) == 0 || len(host) > 253 {
			return false
		}
		for i in 0 ..< len(host) {
			c := host[i]
			if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '.') {
				return false
			}
		}
	}
	if port != "" {
		if port[0] != ':' || len(port) < 2 || len(port) > 6 {
			return false
		}
		n := 0
		for i in 1 ..< len(port) {
			if port[i] < '0' || port[i] > '9' {
				return false
			}
			n = n * 10 + int(port[i] - '0')
		}
		if n > 65535 {
			return false
		}
	}
	return secure || host == "127.0.0.1" || strings.equal_fold(host, "localhost") || host == "[::1]"
}

// The admitted tables deny unknown keys and check their values.
@(private)
setting_ok :: proc(table, key: string, kind: Value_Kind, value: string) -> bool {
	switch table {
	case "":
		return key != "paths" && key != "tools" && key != "plugin" && key != "sandbox"
	case "paths":
		switch key {
		case "database", "artifact_root", "event_root", "web_auth_root":
			return kind == .String && absolute_ok(value)
		}
		return false
	case "tools":
		switch key {
		case "git_executable", "voice_helper_path":
			return kind == .String && absolute_ok(value)
		}
		return false
	case "plugin":
		return key != "catalog"
	case "plugin.catalog":
		switch key {
		case "url":
			return kind == .String && url_ok(value)
		case "registry_id":
			return kind == .String
		case "keys":
			return kind == .Strings
		}
		return false
	case "sandbox":
		return key != "default_container"
	case "sandbox.default_container":
		switch key {
		case "profile", "image":
			return kind == .String
		case "runtime":
			return kind == .String && (value == "docker" || value == "podman" || value == "apple-container")
		}
		return false
	}
	return true
}

// A subtable of a strict table is an unknown field, even when it is empty.
@(private)
table_admitted :: proc(table: string) -> bool {
	for strict in ([4]string{"paths.", "tools.", "plugin.catalog.", "sandbox.default_container."}) {
		if strings.has_prefix(table, strict) {
			return false
		}
	}
	return true
}

// override is empty when the file does not set paths.event_root. It is cloned
// into allocator. ok is false for malformed, conflicting or unsupported input.
parse_config :: proc(text: string, allocator := context.allocator) -> (override: string, ok: bool) {
	if !utf8.valid_string(text) {
		return "", false
	}
	seen := make(map[string]bool, 16, context.temp_allocator)
	table := ""
	selected := ""
	lines := 0
	rest := text
	for len(rest) > 0 {
		lines += 1
		if lines > MAX_LINES {
			return "", false
		}
		end := strings.index_byte(rest, '\n')
		line := rest if end < 0 else rest[:end]
		rest = "" if end < 0 else rest[end + 1:]
		line = strings.trim(strings.trim_suffix(line, "\r"), " \t")
		if line == "" || line[0] == '#' {
			continue
		}
		if line[0] == '[' {
			close_at := strings.index_byte(line, ']')
			if close_at < 0 || !trailing_ok(line[close_at + 1:]) {
				return "", false
			}
			table = line[1:close_at]
			if !table_name_ok(table) || !table_admitted(table) {
				return "", false
			}
			id := strings.concatenate({"[", table}, context.temp_allocator)
			if id in seen || table in seen {
				return "", false
			}
			seen[id] = true
			continue
		}
		equals := strings.index_byte(line, '=')
		if equals < 0 {
			return "", false
		}
		key := strings.trim_right(line[:equals], " \t")
		if !bare_ok(key) {
			return "", false
		}
		kind, value, good := value_of(strings.trim_left(line[equals + 1:], " \t"))
		if !good || !setting_ok(table, key, kind, value) {
			return "", false
		}
		// A key may not repeat and may not also name a table.
		full := key if table == "" else strings.concatenate({table, ".", key}, context.temp_allocator)
		if full in seen || strings.concatenate({"[", full}, context.temp_allocator) in seen {
			return "", false
		}
		seen[full] = true
		if table == "paths" && key == "event_root" {
			selected = value
		}
	}
	// selected borrows from the temporary allocator.
	cloned, err := strings.clone(selected, allocator)
	if err != nil {
		return "", false
	}
	return cloned, true
}
