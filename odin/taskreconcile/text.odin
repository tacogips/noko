package taskreconcile

import "core:strings"

// The compact JSON string array of the selected sessions, without a newline.
render_sessions :: proc(ids: []string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_byte(&b, '[')
	for id, i in ids {
		if i > 0 {strings.write_byte(&b, ',')}
		write_json_string(&b, id)
	}
	strings.write_byte(&b, ']')
	return strings.to_string(b)
}

@(private)
write_json_string :: proc(b: ^strings.Builder, s: string) {
	hex := "0123456789abcdef"
	strings.write_byte(b, '"')
	for i in 0 ..< len(s) {
		c := s[i]
		switch c {
		case '"':  strings.write_string(b, "\\\"")
		case '\\': strings.write_string(b, "\\\\")
		case 0x08: strings.write_string(b, "\\b")
		case 0x0c: strings.write_string(b, "\\f")
		case '\n': strings.write_string(b, "\\n")
		case '\r': strings.write_string(b, "\\r")
		case '\t': strings.write_string(b, "\\t")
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

// An absolute path without parent traversal that names a file below a
// non-root directory.
database_path_ok :: proc(path: string) -> bool {
	if len(path) == 0 || path[0] != '/' || strings.index_byte(path, 0) >= 0 || path[len(path) - 1] == '/' {return false}
	named := 0
	rest := path
	for part in strings.split_iterator(&rest, "/") {
		if part == ".." {return false}
		if part != "" && part != "." {named += 1}
	}
	return named >= 2
}

// The paths.database value of a config that already passed the strict TOML
// subset admission, where every table and setting occupies one line. The result
// borrows from text. An escaped spelling is refused rather than decoded.
config_database :: proc(text: string) -> (value: string, found, ok: bool) {
	table := ""
	rest := text
	for line_source in strings.split_iterator(&rest, "\n") {
		line := strings.trim(strings.trim_suffix(line_source, "\r"), " \t")
		if line == "" || line[0] == '#' {continue}
		if line[0] == '[' {
			close_at := strings.index_byte(line, ']')
			if close_at < 0 {return "", false, false}
			table = line[1:close_at]
			continue
		}
		equals := strings.index_byte(line, '=')
		if equals < 0 {return "", false, false}
		if table != "paths" || strings.trim_right(line[:equals], " \t") != "database" {continue}
		quoted := strings.trim_left(line[equals + 1:], " \t")
		if len(quoted) < 2 || quoted[0] != '"' && quoted[0] != '\'' {return "", false, false}
		end := strings.index_byte(quoted[1:], quoted[0])
		if end < 0 {return "", false, false}
		value = quoted[1:1 + end]
		if strings.index_byte(value, '\\') >= 0 {return "", false, false}
		return value, true, true
	}
	return "", false, true
}
