package containerregistry_store

// The bounded subset of TOML that `containers.toml` uses: comments, the
// `[default]`, `[profiles]` and `[profiles.NAME]` tables, a string `default`,
// and single line basic or literal strings. Inline tables, dotted keys, arrays,
// multiline strings and every other form refuse the whole document.

import "core:unicode/utf8"
import reg ".."

@(private)
Field :: enum u8 {
	Runtime,
	Image,
	Runner_Path,
	Cgroup,
}

@(private)
Section :: enum u8 {
	Top,
	Profiles,
	Profile,
	Default,
}

@(private)
Parser :: struct {
	snapshot:      ^reg.Snapshot,
	// Decoded strings. It never grows because decoding never lengthens input.
	text:          []u8,
	used:          int,
	section:       Section,
	profiles_seen: bool,
	default_seen:  bool,
	default_name:  string,
	has_name:      bool,
	name:          string,
	target:        reg.Target,
	seen:          bit_set[Field;u8],
}

// Parse a whole document into an initialized empty snapshot. Any error leaves
// the caller to destroy the snapshot.
@(private)
parse_document :: proc(data: []u8, snapshot: ^reg.Snapshot) -> Error {
	if len(data) > reg.MAX_DOCUMENT_BYTES {return .Invalid}
	if !utf8.valid_string(string(data)) {return .Invalid}
	for c, i in data {
		if c == '\r' {
			if i + 1 >= len(data) || data[i + 1] != '\n' {return .Invalid}
		} else if c == 0x7f || (c < 0x20 && c != '\t' && c != '\n') {
			return .Invalid
		}
	}
	scratch, alloc_err := make([]u8, len(data) + 1, snapshot.allocator)
	if alloc_err != nil {return .Out_Of_Memory}
	defer delete(scratch, snapshot.allocator)
	p := Parser{snapshot = snapshot, text = scratch}
	start := 0
	for i in 0 ..= len(data) {
		if i < len(data) && data[i] != '\n' {continue}
		end := i
		if end > start && data[end - 1] == '\r' {end -= 1}
		parse_line(&p, string(data[start:end])) or_return
		start = i + 1
	}
	close_entry(&p) or_return
	if p.has_name {return document_status(reg.select_profile(snapshot, p.default_name))}
	return .None
}

@(private)
document_status :: proc(status: reg.Status) -> Error {
	#partial switch status {
	case .Ok: return .None
	case .Out_Of_Memory: return .Out_Of_Memory
	}
	return .Invalid
}

@(private)
skip_space :: proc(s: string) -> string {
	i := 0
	for i < len(s) && (s[i] == ' ' || s[i] == '\t') {i += 1}
	return s[i:]
}

@(private)
line_end :: proc(s: string) -> bool {
	rest := skip_space(s)
	return len(rest) == 0 || rest[0] == '#'
}

@(private)
parse_line :: proc(p: ^Parser, line: string) -> Error {
	s := skip_space(line)
	if line_end(s) {return .None}
	if s[0] == '[' {return parse_header(p, s[1:])}
	key, rest := parse_key(p, s) or_return
	rest = skip_space(rest)
	if len(rest) == 0 || rest[0] != '=' {return .Invalid}
	value, tail := parse_string(p, skip_space(rest[1:])) or_return
	if !line_end(tail) {return .Invalid}
	return set_value(p, key, value)
}

@(private)
parse_key :: proc(p: ^Parser, s: string) -> (key, rest: string, err: Error) {
	if len(s) > 0 && (s[0] == '"' || s[0] == '\'') {return parse_string(p, s)}
	i := 0
	for i < len(s) {
		c := s[i]
		if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-') {break}
		i += 1
	}
	if i == 0 {return "", "", .Invalid}
	return s[:i], s[i:], .None
}

@(private)
parse_header :: proc(p: ^Parser, s: string) -> Error {
	close_entry(p) or_return
	table, rest := parse_key(p, skip_space(s)) or_return
	rest = skip_space(rest)
	name := ""
	nested := false
	if len(rest) > 0 && rest[0] == '.' {
		name, rest = parse_key(p, skip_space(rest[1:])) or_return
		rest = skip_space(rest)
		nested = true
	}
	if len(rest) == 0 || rest[0] != ']' || !line_end(rest[1:]) {return .Invalid}
	switch {
	case table == "profiles" && nested:
		p.section = .Profile
		p.name = name
	case table == "profiles":
		if p.profiles_seen {return .Invalid}
		p.profiles_seen = true
		p.section = .Profiles
	case table == "default" && !nested:
		if p.default_seen {return .Invalid}
		p.default_seen = true
		p.section = .Default
	case:
		return .Invalid
	}
	return .None
}

// Admit the entry table that just ended.
@(private)
close_entry :: proc(p: ^Parser) -> Error {
	section := p.section
	p.section = .Top
	if section != .Profile && section != .Default {return .None}
	if .Runtime not_in p.seen || .Image not_in p.seen {return .Invalid}
	target := p.target
	p.target = {}
	p.seen = {}
	if section == .Profile {return document_status(reg.load_profile(p.snapshot, p.name, target))}
	return document_status(reg.select_target(p.snapshot, target, reg.MAX_STORED_IMAGE_BYTES))
}

@(private)
set_value :: proc(p: ^Parser, key, value: string) -> Error {
	if p.section == .Top {
		if key != "default" || p.default_seen {return .Invalid}
		p.default_seen = true
		p.has_name = true
		p.default_name = value
		return .None
	}
	if p.section == .Profiles {return .Invalid}
	field: Field
	switch key {
	case "runtime": field = .Runtime
	case "image": field = .Image
	case "runnerPath": field = .Runner_Path
	case "cgroupManager": field = .Cgroup
	case: return .Invalid
	}
	if field in p.seen {return .Invalid}
	p.seen += {field}
	switch field {
	case .Runtime:
		runtime, ok := reg.runtime_parse(value)
		if !ok {return .Invalid}
		p.target.runtime = runtime
	case .Image:
		p.target.image = value
	case .Runner_Path:
		// An empty stored path is present and therefore invalid.
		if !reg.valid_path(value) {return .Invalid}
		p.target.runner_path = value
	case .Cgroup:
		switch value {
		case "systemd": p.target.cgroup = .Systemd
		case "cgroupfs": p.target.cgroup = .Cgroupfs
		case "auto": p.target.cgroup = .Auto
		case: return .Invalid
		}
	}
	return .None
}

@(private)
parse_string :: proc(p: ^Parser, s: string) -> (value, rest: string, err: Error) {
	if len(s) < 2 || (s[0] != '"' && s[0] != '\'') {return "", "", .Invalid}
	quote := s[0]
	// Three quotes open a multiline string, which this subset refuses.
	if len(s) >= 3 && s[1] == quote && s[2] == quote {return "", "", .Invalid}
	start := p.used
	i := 1
	for i < len(s) {
		c := s[i]
		if c == quote {
			return string(p.text[start:p.used]), s[i + 1:], .None
		}
		if c != '\\' || quote == '\'' {
			p.text[p.used] = c
			p.used += 1
			i += 1
			continue
		}
		if i + 1 >= len(s) {break}
		escape := s[i + 1]
		i += 2
		out: u8
		switch escape {
		case 'b': out = '\b'
		case 't': out = '\t'
		case 'n': out = '\n'
		case 'f': out = '\f'
		case 'r': out = '\r'
		case '"': out = '"'
		case '\\': out = '\\'
		case 'u', 'U':
			digits := 4 if escape == 'u' else 8
			if len(s) - i < digits {return "", "", .Invalid}
			code: u32
			for d in 0 ..< digits {
				h := s[i + d]
				v: u32
				switch h {
				case '0' ..= '9': v = u32(h - '0')
				case 'a' ..= 'f': v = u32(h - 'a') + 10
				case 'A' ..= 'F': v = u32(h - 'A') + 10
				case: return "", "", .Invalid
				}
				code = code * 16 + v
			}
			i += digits
			if code > 0x10ffff || (code >= 0xd800 && code <= 0xdfff) {return "", "", .Invalid}
			bytes, n := utf8.encode_rune(rune(code))
			p.used += copy(p.text[p.used:], bytes[:n])
			continue
		case:
			return "", "", .Invalid
		}
		p.text[p.used] = out
		p.used += 1
	}
	return "", "", .Invalid
}

@(private)
Writer :: struct {
	buf:  []u8,
	n:    int,
	full: bool,
}

@(private)
put_text :: proc(w: ^Writer, s: string) {
	if w.full || len(s) > len(w.buf) - w.n {
		w.full = true
		return
	}
	copy(w.buf[w.n:], s)
	w.n += len(s)
}

@(private)
put_quoted :: proc(w: ^Writer, s: string) {
	put_text(w, "\"")
	start := 0
	for i in 0 ..< len(s) {
		if s[i] == '"' || s[i] == '\\' {
			put_text(w, s[start:i])
			put_text(w, "\\")
			start = i
		}
	}
	put_text(w, s[start:])
	put_text(w, "\"")
}

@(private)
put_target :: proc(w: ^Writer, target: reg.Target) {
	put_text(w, "runtime = ")
	put_quoted(w, reg.runtime_name(target.runtime))
	put_text(w, "\nimage = ")
	put_quoted(w, target.image)
	if target.runner_path != "" {
		put_text(w, "\nrunnerPath = ")
		put_quoted(w, target.runner_path)
	}
	switch target.cgroup {
	case .Absent:
	case .Systemd: put_text(w, "\ncgroupManager = \"systemd\"")
	case .Cgroupfs: put_text(w, "\ncgroupManager = \"cgroupfs\"")
	case .Auto: put_text(w, "\ncgroupManager = \"auto\"")
	}
	put_text(w, "\n")
}

// Render into buf. ok is false when the document does not fit.
@(private)
render_document :: proc(snapshot: ^reg.Snapshot, buf: []u8) -> (n: int, ok: bool) {
	w := Writer{buf = buf}
	#partial switch snapshot.selected.kind {
	case .Named:
		put_text(&w, "default = ")
		put_quoted(&w, snapshot.selected.name)
		put_text(&w, "\n")
	case .Concrete:
		put_text(&w, "[default]\n")
		put_target(&w, snapshot.selected.target)
	}
	for profile in snapshot.profiles {
		put_text(&w, "\n[profiles.")
		put_text(&w, profile.name)
		put_text(&w, "]\n")
		put_target(&w, profile.target)
	}
	return w.n, !w.full
}
