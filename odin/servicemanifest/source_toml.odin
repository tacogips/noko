package servicemanifest

// The action and command subset of `noko-plugin.toml`. Accepted shape:
//
//   id = "acme"                     top level, required
//   version = "1.2.0"               top level, required SemVer
//   [[actions]] / [[commands]]      name, entrypoint, scopes required
//   [[commands.flags]]              name, takes_value required, repeatable optional
//
// Values are basic strings without escapes, base ten integers, booleans and one line
// string arrays. Every other section, dotted key, inline table, multi line value and
// unknown key is refused. Executable references are relative file names below the
// source directory and are never resolved through PATH.

import "core:strings"

@(private)
Field :: enum u8 {
	Id,
	Version,
	Name,
	Aliases,
	Entrypoint,
	Args,
	Workflows,
	Scopes,
	Timeout,
	Takes_Value,
	Repeatable,
}

@(private)
Table :: enum u8 {
	Top,
	Op,
	Flag,
}

@(private)
Flag_Draft :: struct {
	seen:        bit_set[Field;u16],
	name:        string,
	takes_value: bool,
	repeatable:  bool,
}

// One operation under construction. Strings are views into the manifest bytes.
@(private)
Draft :: struct {
	kind:        Op_Kind,
	seen:        bit_set[Field;u16],
	name:        string,
	entrypoint:  string,
	aliases:     [MAX_LIST]string,
	n_aliases:   int,
	args:        [MAX_LIST]string,
	n_args:      int,
	workflows:   [MAX_LIST]string,
	n_workflows: int,
	scopes:      Scopes,
	timeout:     u32,
	tables:      int, // flag tables seen
	empty:       int, // flag tables without keys
	flags:       [MAX_LIST]Flag,
	n_flags:     int,
}

@(private)
Value_Kind :: enum u8 {
	Str,
	Int,
	Bool,
	List,
}

@(private)
Value :: struct {
	kind: Value_Kind,
	s:    string,
	n:    u64,
	b:    bool,
	list: [MAX_LIST]string,
	len:  int,
}

@(private)
Toml :: struct {
	st:        ^Store,
	ctx:       Table,
	top:       bit_set[Field;u16],
	id:        string,
	version:   string,
	draft:     Draft,
	open:      bool, // an operation draft is in progress
	flag:      Flag_Draft,
	flag_open: bool,
	ops:       [dynamic]Manifest_Op,
	max_ops:   int,
}

@(private)
is_ws :: proc "contextless" (c: u8) -> bool {
	return c == ' ' || c == '\t'
}

@(private)
trim_ws :: proc "contextless" (s: string) -> string {
	a, b := 0, len(s)
	for a < b && is_ws(s[a]) {a += 1}
	for b > a && is_ws(s[b - 1]) {b -= 1}
	return s[a:b]
}

// What may follow a value or header on its line.
@(private)
only_comment :: proc "contextless" (s: string) -> bool {
	t := trim_ws(s)
	return len(t) == 0 || t[0] == '#'
}

// Parse a manifest. Returns the identity as views into `src` and the committed
// operations. Strings and slices inside each operation belong to `st`. The dynamic
// array belongs to the caller.
@(private)
parse_manifest :: proc(st: ^Store, src: []byte, max_ops: int, a := context.allocator) -> (id, version: string, ops: [dynamic]Manifest_Op, err: Source_Error) {
	if len(src) > MAX_DOC_BYTES {return "", "", nil, .Budget}
	for c in src {
		if c == 0x7f || (c < 0x20 && c != '\t' && c != '\n' && c != '\r') {return "", "", nil, .Malformed}
	}
	p := Toml {
		st      = st,
		ops     = make([dynamic]Manifest_Op, 0, 0, a),
		max_ops = max_ops,
	}
	text := string(src)
	for len(text) > 0 {
		line := text
		if i := strings.index_byte(text, '\n'); i >= 0 {
			line = text[:i]
			text = text[i + 1:]
		} else {
			text = ""
		}
		if len(line) > 0 && line[len(line) - 1] == '\r' {line = line[:len(line) - 1]}
		if e := toml_line(&p, line); e != .None {
			delete(p.ops)
			return "", "", nil, e
		}
	}
	if e := toml_finish(&p); e != .None {
		delete(p.ops)
		return "", "", nil, e
	}
	return p.id, p.version, p.ops, .None
}

@(private)
toml_finish :: proc(p: ^Toml) -> Source_Error {
	close_op(p) or_return
	if .Id not_in p.top || .Version not_in p.top {return .Bad_Value}
	if !valid_id(p.id) || !valid_semver(p.version) {return .Bad_Value}
	return .None
}

@(private)
toml_line :: proc(p: ^Toml, raw: string) -> Source_Error {
	s := trim_ws(raw)
	if len(s) == 0 || s[0] == '#' {return .None}
	if s[0] == '[' {return toml_header(p, s)}
	return toml_pair(p, s)
}

@(private)
toml_header :: proc(p: ^Toml, s: string) -> Source_Error {
	if !strings.has_prefix(s, "[[") {
		if strings.index_byte(s, ']') < 0 {return .Malformed}
		return .Unsupported_Section
	}
	end := strings.index(s, "]]")
	if end < 0 || !only_comment(s[end + 2:]) {return .Malformed}
	switch trim_ws(s[2:end]) {
	case "actions":
		close_op(p) or_return
		return open_op(p, .Action)
	case "commands":
		close_op(p) or_return
		return open_op(p, .Command)
	case "commands.flags":
		if !p.open || p.draft.kind != .Command {return .Unsupported_Section}
		close_flag(p) or_return
		if p.draft.tables >= MAX_LIST {return .Budget}
		p.flag = {}
		p.flag_open = true
		p.draft.tables += 1
		p.ctx = .Flag
		return .None
	}
	return .Unsupported_Section
}

@(private)
open_op :: proc(p: ^Toml, kind: Op_Kind) -> Source_Error {
	if len(p.ops) >= p.max_ops {return .Budget}
	p.draft = {}
	p.draft.kind = kind
	p.open = true
	p.ctx = .Op
	return .None
}

// A flag table without keys is the explicit empty marker. Any other table needs a
// valid name and a boolean takes_value.
@(private)
close_flag :: proc(p: ^Toml) -> Source_Error {
	if !p.flag_open {return .None}
	p.flag_open = false
	p.ctx = .Op
	f := p.flag
	d := &p.draft
	if f.seen == {} {
		d.empty += 1
		return .None
	}
	if .Name not_in f.seen || .Takes_Value not_in f.seen || !valid_name(f.name) {return .Bad_Value}
	for i in 0 ..< d.n_flags {
		if d.flags[i].name == f.name {return .Duplicate}
	}
	if d.n_flags >= MAX_LIST {return .Budget}
	d.flags[d.n_flags] = Flag{f.name, f.takes_value, f.repeatable}
	d.n_flags += 1
	return .None
}

@(private)
close_op :: proc(p: ^Toml) -> Source_Error {
	close_flag(p) or_return
	if !p.open {return .None}
	p.open = false
	p.ctx = .Top
	d := &p.draft
	if .Name not_in d.seen || .Entrypoint not_in d.seen || .Scopes not_in d.seen {return .Bad_Value}
	if !safe_rel(d.entrypoint) {return .Unsafe_Path}
	if !valid_name(d.name) || d.scopes == {} {return .Bad_Value}
	if d.tables > 1 && d.empty > 0 {return .Bad_Value}
	for i in 0 ..< d.n_aliases {
		if !valid_name(d.aliases[i]) || d.aliases[i] == d.name {return .Bad_Value}
		for j in 0 ..< i {
			if d.aliases[j] == d.aliases[i] {return .Duplicate}
		}
	}
	for i in 0 ..< d.n_workflows {
		if !valid_name(d.workflows[i]) {return .Bad_Value}
		for j in 0 ..< i {
			if d.workflows[j] == d.workflows[i] {return .Duplicate}
		}
	}
	for i in 0 ..< d.n_args {
		if len(d.args[i]) > MAX_ARGV_BYTES {return .Bad_Value}
	}
	// Distinct spellings per kind inside one manifest.
	for o in p.ops {
		if o.kind != d.kind {continue}
		if spelling_clash(o, d) {return .Duplicate}
	}
	m: Manifest_Op
	m.kind = d.kind
	m.scopes = d.scopes
	m.has_timeout = .Timeout in d.seen
	m.timeout = d.timeout
	m.flags_present = d.tables > 0
	ok: bool
	if m.name, ok = store_str(p.st, d.name); !ok {return .Out_Of_Memory}
	if m.entrypoint, ok = store_str(p.st, d.entrypoint); !ok {return .Out_Of_Memory}
	if m.aliases, ok = store_strs(p.st, d.aliases[:d.n_aliases]); !ok {return .Out_Of_Memory}
	if m.args, ok = store_strs(p.st, d.args[:d.n_args]); !ok {return .Out_Of_Memory}
	if m.workflows, ok = store_strs(p.st, d.workflows[:d.n_workflows]); !ok {return .Out_Of_Memory}
	if d.n_flags > 0 {
		if m.flags, ok = store_slice(p.st, Flag, d.n_flags); !ok {return .Out_Of_Memory}
		for i in 0 ..< d.n_flags {
			m.flags[i] = d.flags[i]
			if m.flags[i].name, ok = store_str(p.st, d.flags[i].name); !ok {return .Out_Of_Memory}
		}
	}
	if _, e := append(&p.ops, m); e != nil {return .Out_Of_Memory}
	return .None
}

@(private)
spelling_clash :: proc(o: Manifest_Op, d: ^Draft) -> bool {
	if o.name == d.name {return true}
	for a in o.aliases {
		if a == d.name {return true}
	}
	for i in 0 ..< d.n_aliases {
		if o.name == d.aliases[i] {return true}
		for a in o.aliases {
			if a == d.aliases[i] {return true}
		}
	}
	return false
}

@(private)
store_strs :: proc(st: ^Store, src: []string) -> (out: []string, ok: bool) {
	if len(src) == 0 {return nil, true}
	out = store_slice(st, string, len(src)) or_return
	for s, i in src {out[i] = store_str(st, s) or_return}
	return out, true
}

@(private)
key_char :: proc "contextless" (c: u8) -> bool {
	return is_lower_alnum(c) || (c >= 'A' && c <= 'Z') || c == '_' || c == '-'
}

@(private)
toml_pair :: proc(p: ^Toml, s: string) -> Source_Error {
	i := 0
	for i < len(s) && key_char(s[i]) {i += 1}
	if i == 0 {return .Malformed}
	key := s[:i]
	rest := trim_ws(s[i:])
	if len(rest) == 0 {return .Malformed}
	if rest[0] == '.' {return .Unknown_Item}
	if rest[0] != '=' {return .Malformed}
	v: Value
	tail: string
	parse_value(trim_ws(rest[1:]), &v, &tail) or_return
	if !only_comment(tail) {return .Malformed}
	switch p.ctx {
	case .Top: return set_top(p, key, &v)
	case .Op: return set_op(p, key, &v)
	case .Flag: return set_flag(p, key, &v)
	}
	return .Malformed
}

@(private)
parse_value :: proc(s: string, v: ^Value, tail: ^string) -> Source_Error {
	if len(s) == 0 {return .Malformed}
	switch {
	case s[0] == '"':
		str, rest := scan_string(s) or_return
		v.kind = .Str
		v.s = str
		tail^ = rest
		return .None
	case s[0] >= '0' && s[0] <= '9':
		n := 0
		for n < len(s) && s[n] >= '0' && s[n] <= '9' {n += 1}
		if n > 10 || (n > 1 && s[0] == '0') {return .Malformed}
		if n < len(s) && key_char(s[n]) {return .Malformed}
		num: u64
		for c in transmute([]u8)s[:n] {num = num * 10 + u64(c - '0')}
		v.kind = .Int
		v.n = num
		tail^ = s[n:]
		return .None
	case s[0] == '[':
		v.kind = .List
		rest := trim_ws(s[1:])
		if len(rest) > 0 && rest[0] == ']' {
			tail^ = rest[1:]
			return .None
		}
		for {
			if v.len >= MAX_LIST {return .Budget}
			str, after := scan_string(rest) or_return
			v.list[v.len] = str
			v.len += 1
			rest = trim_ws(after)
			if len(rest) == 0 {return .Malformed}
			if rest[0] == ']' {
				tail^ = rest[1:]
				return .None
			}
			if rest[0] != ',' {return .Malformed}
			rest = trim_ws(rest[1:])
		}
	case strings.has_prefix(s, "true"):
		return scan_bool(s, "true", true, v, tail)
	case strings.has_prefix(s, "false"):
		return scan_bool(s, "false", false, v, tail)
	}
	return .Malformed
}

@(private)
scan_bool :: proc(s, word: string, val: bool, v: ^Value, tail: ^string) -> Source_Error {
	if len(s) > len(word) && key_char(s[len(word)]) {return .Malformed}
	v.kind = .Bool
	v.b = val
	tail^ = s[len(word):]
	return .None
}

// A basic string. No escapes, only visible ASCII and space.
@(private)
scan_string :: proc(s: string) -> (str, rest: string, err: Source_Error) {
	if len(s) == 0 || s[0] != '"' {return "", "", .Malformed}
	for i in 1 ..< len(s) {
		c := s[i]
		if c == '"' {return s[1:i], s[i + 1:], .None}
		if c < 0x20 || c >= 0x7f || c == '\\' {return "", "", .Malformed}
	}
	return "", "", .Malformed
}

@(private)
set_top :: proc(p: ^Toml, key: string, v: ^Value) -> Source_Error {
	f: Field
	switch key {
	case "id": f = .Id
	case "version": f = .Version
	case: return .Unknown_Item
	}
	if f in p.top {return .Duplicate}
	if v.kind != .Str {return .Bad_Value}
	p.top += {f}
	if f == .Id {p.id = v.s} else {p.version = v.s}
	return .None
}

@(private)
set_op :: proc(p: ^Toml, key: string, v: ^Value) -> Source_Error {
	d := &p.draft
	f: Field
	switch key {
	case "name": f = .Name
	case "aliases": f = .Aliases
	case "entrypoint": f = .Entrypoint
	case "args": f = .Args
	case "workflows": f = .Workflows
	case "scopes": f = .Scopes
	case "timeout_seconds": f = .Timeout
	case: return .Unknown_Item
	}
	if f in d.seen {return .Duplicate}
	d.seen += {f}
	switch f {
	case .Name, .Entrypoint:
		if v.kind != .Str {return .Bad_Value}
		if f == .Name {d.name = v.s} else {d.entrypoint = v.s}
	case .Aliases, .Args, .Workflows, .Scopes:
		if v.kind != .List {return .Bad_Value}
		#partial switch f {
		case .Aliases:
			copy(d.aliases[:], v.list[:v.len])
			d.n_aliases = v.len
		case .Args:
			copy(d.args[:], v.list[:v.len])
			d.n_args = v.len
		case .Workflows:
			copy(d.workflows[:], v.list[:v.len])
			d.n_workflows = v.len
		case .Scopes:
			for name in v.list[:v.len] {
				sc, ok := parse_scope(name)
				if !ok {return .Unknown_Item}
				if sc in d.scopes {return .Duplicate}
				d.scopes += {sc}
			}
		}
	case .Timeout:
		if v.kind != .Int || v.n < 1 || v.n > MAX_TIMEOUT_SECONDS {return .Bad_Value}
		d.timeout = u32(v.n)
	case .Id, .Version, .Takes_Value, .Repeatable: return .Unknown_Item
	}
	return .None
}

@(private)
set_flag :: proc(p: ^Toml, key: string, v: ^Value) -> Source_Error {
	f: Field
	switch key {
	case "name": f = .Name
	case "takes_value": f = .Takes_Value
	case "repeatable": f = .Repeatable
	case: return .Unknown_Item
	}
	fl := &p.flag
	if f in fl.seen {return .Duplicate}
	fl.seen += {f}
	if f == .Name {
		if v.kind != .Str {return .Bad_Value}
		fl.name = v.s
		return .None
	}
	if v.kind != .Bool {return .Bad_Value}
	if f == .Takes_Value {fl.takes_value = v.b} else {fl.repeatable = v.b}
	return .None
}
