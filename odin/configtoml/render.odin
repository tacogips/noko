// Canonical TOML and JSON output. Keys are sorted, matching the historical
// renderers, so equal documents print equal bytes.
package configtoml

import "core:mem"
import "core:slice"
import "core:strconv"
import "core:strings"

@(private)
HEX := "0123456789abcdef"

// Records any refused allocation, so that a writer of many parts can check once
// at the end. It is a call-local of the procedure that reads it, and nothing
// that keeps the allocator may outlive that call.
Alloc_Latch :: struct {
	backing: mem.Allocator,
	failed:  bool,
}

latch_allocator :: proc(latch: ^Alloc_Latch) -> mem.Allocator {
	return {latch_proc, latch}
}

@(private)
latch_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, location := #caller_location) -> ([]byte, mem.Allocator_Error) {
	latch := cast(^Alloc_Latch)data
	out, err := latch.backing.procedure(latch.backing.data, mode, size, alignment, old_memory, old_size, location)
	switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		// An unsupported resize counts too. The runtime then allocates and
		// copies, but the refused release of the old block still reaches the
		// append as an error, and the appended value is dropped.
		if size > 0 && (err != nil || raw_data(out) == nil) {latch.failed = true}
	case .Free, .Free_All, .Query_Features, .Query_Info:
		// An arena frees nothing on its own, which loses no value.
		if err != nil && err != .Mode_Not_Implemented {latch.failed = true}
	}
	return out, err
}

// A JSON string literal. The same escapes are valid in a TOML basic string.
write_quoted :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for i in 0 ..< len(s) {
		c := s[i]
		switch {
		case c == '"': strings.write_string(b, "\\\"")
		case c == '\\': strings.write_string(b, "\\\\")
		case c == '\n': strings.write_string(b, "\\n")
		case c == '\r': strings.write_string(b, "\\r")
		case c == '\t': strings.write_string(b, "\\t")
		case c < 0x20 || c == 0x7f:
			strings.write_string(b, "\\u00")
			strings.write_byte(b, HEX[c >> 4])
			strings.write_byte(b, HEX[c & 15])
		case:
			strings.write_byte(b, c)
		}
	}
	strings.write_byte(b, '"')
}

// Empty when the literal cannot be allocated: a whole literal is never empty.
quoted :: proc(s: string, allocator: mem.Allocator) -> string {
	latch := Alloc_Latch{backing = allocator}
	b := strings.builder_make(latch_allocator(&latch))
	write_quoted(&b, s)
	return latch.failed ? "" : strings.to_string(b)
}

@(private)
sorted_entries :: proc(t: ^Table, allocator: mem.Allocator) -> []Entry {
	out := make([dynamic]Entry, allocator)
	for e in t.entries {
		if !e.removed {append(&out, e)}
	}
	slice.sort_by(out[:], proc(a, b: Entry) -> bool {return a.key < b.key})
	return out[:]
}

@(private)
write_key :: proc(b: ^strings.Builder, key: string) {
	bare := key != ""
	for i in 0 ..< len(key) {
		if !is_bare_key_byte(key[i]) {bare = false}
	}
	if bare {
		strings.write_string(b, key)
	} else {
		write_quoted(b, key)
	}
}

// Arrays made only of tables are written as [[sections]].
@(private)
is_table_list :: proc(v: Value) -> bool {
	a, is_array := v.(^Array)
	if !is_array || len(a.items) == 0 {return false}
	for item in a.items {
		if _, is_table := item.(^Table); !is_table {return false}
	}
	return true
}

@(private)
write_inline :: proc(b: ^strings.Builder, v: Value, allocator: mem.Allocator) {
	switch x in v {
	case string: write_quoted(b, x)
	case Integer: strings.write_string(b, x.raw)
	case Float: strings.write_string(b, x.raw)
	case bool: strings.write_string(b, x ? "true" : "false")
	case Datetime: strings.write_string(b, x.raw)
	case ^Array:
		strings.write_byte(b, '[')
		for item, i in x.items {
			if i > 0 {strings.write_string(b, ", ")}
			write_inline(b, item, allocator)
		}
		strings.write_byte(b, ']')
	case ^Table:
		strings.write_byte(b, '{')
		for e, i in sorted_entries(x, allocator) {
			strings.write_string(b, i > 0 ? ", " : " ")
			write_key(b, e.key)
			strings.write_string(b, " = ")
			write_inline(b, e.value, allocator)
		}
		strings.write_string(b, table_count(x) > 0 ? " }" : "}")
	}
}

@(private)
write_section :: proc(b: ^strings.Builder, t: ^Table, prefix: string, header: string, allocator: mem.Allocator) {
	entries := sorted_entries(t, allocator)
	values := 0
	for e in entries {
		if _, is_table := e.value.(^Table); !is_table && !is_table_list(e.value) {values += 1}
	}
	// A header is omitted only when subsections already imply the table.
	if header != "" && (values > 0 || len(entries) == 0 || header[1] == '[') {
		if strings.builder_len(b^) > 0 {strings.write_byte(b, '\n')}
		strings.write_string(b, header)
		strings.write_byte(b, '\n')
	}
	for e in entries {
		if _, is_table := e.value.(^Table); is_table || is_table_list(e.value) {continue}
		write_key(b, e.key)
		strings.write_string(b, " = ")
		write_inline(b, e.value, allocator)
		strings.write_byte(b, '\n')
	}
	for e in entries {
		name := strings.builder_make(allocator)
		strings.write_string(&name, prefix)
		if prefix != "" {strings.write_byte(&name, '.')}
		write_key(&name, e.key)
		path := strings.to_string(name)
		if child, is_table := e.value.(^Table); is_table {
			write_section(b, child, path, strings.concatenate({"[", path, "]"}, allocator), allocator)
		} else if is_table_list(e.value) {
			for item in e.value.(^Array).items {
				write_section(b, item.(^Table), path, strings.concatenate({"[[", path, "]]"}, allocator), allocator)
			}
		}
	}
}

// Canonical TOML. False, with no text, when any part could not be allocated.
render_toml :: proc(root: ^Table, allocator: mem.Allocator) -> (string, bool) {
	latch := Alloc_Latch{backing = allocator}
	a := latch_allocator(&latch)
	b := strings.builder_make(a)
	write_section(&b, root, "", "", a)
	if latch.failed {return "", false}
	return strings.to_string(b), true
}

@(private)
write_indent :: proc(b: ^strings.Builder, pretty: bool, depth: int) {
	if !pretty {return}
	strings.write_byte(b, '\n')
	for _ in 0 ..< depth {strings.write_string(b, "  ")}
}

@(private)
write_json_number :: proc(b: ^strings.Builder, raw: string) {
	// JSON has no infinities, NaN, leading plus or digit separators.
	if strings.has_suffix(raw, "inf") || strings.has_suffix(raw, "nan") {
		strings.write_string(b, "null")
		return
	}
	for i in 0 ..< len(raw) {
		if raw[i] != '_' && !(i == 0 && raw[i] == '+') {strings.write_byte(b, raw[i])}
	}
}

write_json :: proc(b: ^strings.Builder, v: Value, pretty: bool, depth: int, allocator: mem.Allocator) {
	switch x in v {
	case string: write_quoted(b, x)
	case Integer:
		buf: [32]u8
		strings.write_string(b, strconv.write_int(buf[:], x.number, 10))
	case Float: write_json_number(b, x.raw)
	case bool: strings.write_string(b, x ? "true" : "false")
	case Datetime: write_quoted(b, x.raw)
	case ^Array:
		strings.write_byte(b, '[')
		for item, i in x.items {
			if i > 0 {strings.write_byte(b, ',')}
			write_indent(b, pretty, depth + 1)
			write_json(b, item, pretty, depth + 1, allocator)
		}
		if len(x.items) > 0 {write_indent(b, pretty, depth)}
		strings.write_byte(b, ']')
	case ^Table:
		strings.write_byte(b, '{')
		entries := sorted_entries(x, allocator)
		for e, i in entries {
			if i > 0 {strings.write_byte(b, ',')}
			write_indent(b, pretty, depth + 1)
			write_quoted(b, e.key)
			strings.write_string(b, pretty ? ": " : ":")
			write_json(b, e.value, pretty, depth + 1, allocator)
		}
		if len(entries) > 0 {write_indent(b, pretty, depth)}
		strings.write_byte(b, '}')
	case:
		strings.write_string(b, "null")
	}
}

render_json :: proc(v: Value, pretty: bool, allocator: mem.Allocator) -> (string, bool) {
	latch := Alloc_Latch{backing = allocator}
	a := latch_allocator(&latch)
	b := strings.builder_make(a)
	write_json(&b, v, pretty, 0, a)
	if latch.failed {return "", false}
	return strings.to_string(b), true
}

@(private)
Json_Field :: struct {
	name:  string,
	value: Maybe(string),
}

@(private)
write_json_fields :: proc(b: ^strings.Builder, fields: []Json_Field, pretty: bool, depth: int) {
	for f, i in fields {
		if i > 0 {strings.write_byte(b, ',')}
		write_indent(b, pretty, depth)
		write_quoted(b, f.name)
		strings.write_string(b, pretty ? ": " : ":")
		if s, ok := f.value.?; ok {
			write_quoted(b, s)
		} else {
			strings.write_string(b, "null")
		}
	}
}

// The admitted runtime configuration in its historical field order.
effective_json :: proc(c: Runtime_Config, pretty: bool, allocator: mem.Allocator) -> (string, bool) {
	latch := Alloc_Latch{backing = allocator}
	b := strings.builder_make(latch_allocator(&latch))
	p := c.paths
	colon := pretty ? ": " : ":"
	strings.write_byte(&b, '{')
	write_indent(&b, pretty, 1)
	strings.write_string(&b, "\"paths\"")
	strings.write_string(&b, colon)
	strings.write_byte(&b, '{')
	write_json_fields(&b, {
		{"database", p.database},
		{"artifact_root", p.artifact_root},
		{"event_root", p.event_root},
		{"web_auth_root", p.web_auth_root},
		{"plugin_catalog_url", p.plugin_catalog_url},
		{"git_executable", p.git_executable},
		{"voice_helper_path", p.voice_helper_path},
	}, pretty, 2)
	strings.write_byte(&b, ',')
	write_indent(&b, pretty, 2)
	strings.write_string(&b, "\"default_container\"")
	strings.write_string(&b, colon)
	strings.write_byte(&b, '{')
	d := p.default_container
	write_json_fields(&b, {{"profile", d.profile}, {"runtime", d.runtime}, {"image", d.image}}, pretty, 3)
	write_indent(&b, pretty, 2)
	strings.write_byte(&b, '}')
	write_indent(&b, pretty, 1)
	strings.write_string(&b, "},")
	write_indent(&b, pretty, 1)
	strings.write_string(&b, "\"plugin_catalog\"")
	strings.write_string(&b, colon)
	strings.write_byte(&b, '{')
	write_json_fields(&b, {{"url", c.plugin_catalog.url}, {"registry_id", c.plugin_catalog.registry_id}}, pretty, 2)
	strings.write_byte(&b, ',')
	write_indent(&b, pretty, 2)
	strings.write_string(&b, "\"keys\"")
	strings.write_string(&b, colon)
	strings.write_byte(&b, '[')
	for key, i in c.plugin_catalog.keys {
		if i > 0 {strings.write_byte(&b, ',')}
		write_indent(&b, pretty, 3)
		write_quoted(&b, key)
	}
	if len(c.plugin_catalog.keys) > 0 {write_indent(&b, pretty, 2)}
	strings.write_byte(&b, ']')
	write_indent(&b, pretty, 1)
	strings.write_byte(&b, '}')
	write_indent(&b, pretty, 0)
	strings.write_byte(&b, '}')
	if latch.failed {return "", false}
	return strings.to_string(b), true
}

@(private)
put_optional :: proc(t: ^Table, key: string, value: Maybe(string)) {
	// A refused put is recorded by the latch of the caller.
	if s, ok := value.?; ok {_ = table_put(t, key, s)}
}

// The same configuration as TOML. Absent options are omitted.
effective_toml :: proc(c: Runtime_Config, allocator: mem.Allocator) -> (string, bool) {
	latch := Alloc_Latch{backing = allocator}
	a := latch_allocator(&latch)
	root := table_new(.Header, a)
	paths := table_new(.Header, a)
	container := table_new(.Header, a)
	catalog := table_new(.Header, a)
	keys := array_new(a)
	if root == nil || paths == nil || container == nil || catalog == nil || keys == nil {return "", false}
	_ = table_put(paths, "database", c.paths.database)
	_ = table_put(paths, "artifact_root", c.paths.artifact_root)
	_ = table_put(paths, "event_root", c.paths.event_root)
	_ = table_put(paths, "web_auth_root", c.paths.web_auth_root)
	put_optional(paths, "plugin_catalog_url", c.paths.plugin_catalog_url)
	put_optional(paths, "git_executable", c.paths.git_executable)
	put_optional(paths, "voice_helper_path", c.paths.voice_helper_path)
	put_optional(container, "profile", c.paths.default_container.profile)
	put_optional(container, "runtime", c.paths.default_container.runtime)
	put_optional(container, "image", c.paths.default_container.image)
	_ = table_put(paths, "default_container", container)
	_ = table_put(root, "paths", paths)
	put_optional(catalog, "url", c.plugin_catalog.url)
	put_optional(catalog, "registry_id", c.plugin_catalog.registry_id)
	for key in c.plugin_catalog.keys {append(&keys.items, Value(key))}
	_ = table_put(catalog, "keys", keys)
	_ = table_put(root, "plugin_catalog", catalog)
	text, rendered := render_toml(root, a)
	if latch.failed || !rendered {return "", false}
	return text, true
}
