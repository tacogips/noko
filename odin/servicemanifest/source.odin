package servicemanifest

// Immutable local inputs. A strict versioned JSON index, a trusted host pin map and the
// action and command subset of each `noko-plugin.toml` are decoded into one owned
// source set that feeds `compile`. Nothing here runs plugin code. Entrypoint bytes are
// read only to be hashed. All file access goes through the `Fs` seam, which the trusted
// `local` subpackage implements with handle based reads.

import "core:mem"

INDEX_NAME :: "index.json"
PINS_NAME :: "host-pins.json"
MANIFEST_NAME :: "noko-plugin.toml"

MAX_DOC_BYTES :: 64 * 1024
MAX_JSON_DEPTH :: 8
MAX_JSON_NODES :: 4096
MAX_NAME :: 64
MAX_TYPE_ID :: 128
MAX_REL_PATH :: 512
MAX_COMPONENT :: 255
MAX_ARGV_BYTES :: 512
MAX_TIMEOUT_SECONDS :: 86400
INDEX_VERSION :: 1
PINS_VERSION :: 1

Source_Error :: enum u8 {
	None,
	Malformed, // syntax of JSON or TOML
	Duplicate, // duplicate key, name, directory or table
	Unknown_Item, // unrecognized key or value
	Unsupported_Section, // TOML section outside the subset
	Bad_Value, // wrong type, range or format
	Unsafe_Path, // escape, absolute path or alias of a directory
	Budget, // size, count or depth bound
	Missing_File,
	Unreadable,
	Changed, // identity, size or metadata changed across reads
	Foreign_Origin, // source or pin the host did not allow
	Mismatch, // manifest identity differs from the index
	Contract, // missing or surplus operation contract
	Compile, // `compile` refused, see the detail error
	Out_Of_Memory,
}

Read_Status :: enum u8 {
	Ok,
	Missing,
	Unsafe,
	Too_Large,
	Changed,
	Unreadable,
	Out_Of_Memory,
}

// Read one regular file by a validated relative path below the selected private root.
// The size limit is enforced before any allocation. The result belongs to the caller.
Read_Proc :: #type proc(data: rawptr, rel: string, limit: int, a: mem.Allocator) -> ([]byte, Read_Status)

Fs :: struct {
	data: rawptr,
	read: Read_Proc,
}

// Operation metadata kept beside `External_Op`. Strings are owned by the `Loaded` set.
Flag :: struct {
	name:        string,
	takes_value: bool,
	repeatable:  bool,
}

Manifest_Op :: struct {
	kind:          Op_Kind,
	name:          string,
	aliases:       []string,
	entrypoint:    string,
	args:          []string, // fixed argv, inert
	workflows:     []string, // ordered workflow IDs
	scopes:        Scopes,
	has_timeout:   bool,
	timeout:       u32,
	flags_present: bool, // absent differs from an explicit empty table
	flags:         []Flag,
}

// -- storage ---------------------------------------------------------------

Store :: struct {
	blocks: [dynamic][]byte,
	alloc:  mem.Allocator,
}

@(private)
store_bytes :: proc(st: ^Store, size, align: int) -> (b: []byte, ok: bool) {
	if size <= 0 {return nil, true}
	raw, err := mem.alloc_bytes(size, align, st.alloc)
	if err != nil {return nil, false}
	if _, e := append(&st.blocks, raw); e != nil {
		mem.free_bytes(raw, st.alloc)
		return nil, false
	}
	return raw, true
}

@(private)
store_slice :: proc(st: ^Store, $T: typeid, n: int) -> (out: []T, ok: bool) {
	b, got := store_bytes(st, n * size_of(T), align_of(T))
	if !got {return nil, false}
	if n == 0 {return nil, true}
	return ([^]T)(raw_data(b))[:n], true
}

@(private)
store_str :: proc(st: ^Store, s: string) -> (out: string, ok: bool) {
	if len(s) == 0 {return "", true}
	b, got := store_bytes(st, len(s), 1)
	if !got {return "", false}
	copy(b, s)
	return string(b), true
}

@(private)
store_close :: proc(st: ^Store) {
	for i := len(st.blocks) - 1; i >= 0; i -= 1 {mem.free_bytes(st.blocks[i], st.alloc)}
	delete(st.blocks)
	st^ = {}
}

// -- shared validators -----------------------------------------------------

@(private)
is_lower_alnum :: proc "contextless" (c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')
}

// Names, keys and workflow IDs. Lowercase, digits, dash and underscore.
@(private)
valid_name :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 || len(s) > MAX_NAME || !is_lower_alnum(s[0]) {return false}
	for c in transmute([]u8)s {
		if !is_lower_alnum(c) && c != '-' && c != '_' {return false}
	}
	return true
}

// Package IDs may also carry dots. Never a slash, so qualified IDs stay unambiguous.
@(private)
valid_id :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 || len(s) > MAX_NAME || !is_lower_alnum(s[0]) {return false}
	for c in transmute([]u8)s {
		if !is_lower_alnum(c) && c != '-' && c != '_' && c != '.' {return false}
	}
	return true
}

@(private)
valid_type_id :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 || len(s) > MAX_TYPE_ID {return false}
	for c in transmute([]u8)s {
		ok := is_lower_alnum(c) || (c >= 'A' && c <= 'Z') || c == '-' || c == '_' || c == '.' || c == ':'
		if !ok {return false}
	}
	return true
}

@(private)
all_digits :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 {return false}
	for c in transmute([]u8)s {
		if c < '0' || c > '9' {return false}
	}
	return true
}

// SemVer 2.0.0 core with optional pre-release and build parts.
@(private)
valid_semver :: proc "contextless" (v: string) -> bool {
	if len(v) == 0 || len(v) > MAX_NAME {return false}
	rest := v
	build := ""
	has_build := false
	for i in 0 ..< len(rest) {
		if rest[i] == '+' {
			build = rest[i + 1:]
			rest = rest[:i]
			has_build = true
			break
		}
	}
	pre := ""
	has_pre := false
	for i in 0 ..< len(rest) {
		if rest[i] == '-' {
			pre = rest[i + 1:]
			rest = rest[:i]
			has_pre = true
			break
		}
	}
	parts: [3]string
	n, start := 0, 0
	for i in 0 ..= len(rest) {
		if i == len(rest) || rest[i] == '.' {
			if n >= 3 {return false}
			parts[n] = rest[start:i]
			n += 1
			start = i + 1
		}
	}
	if n != 3 {return false}
	for p in parts {
		if !all_digits(p) || len(p) > 9 || (len(p) > 1 && p[0] == '0') {return false}
	}
	if has_pre && !valid_semver_idents(pre, true) {return false}
	if has_build && !valid_semver_idents(build, false) {return false}
	return true
}

@(private)
valid_semver_idents :: proc "contextless" (s: string, numeric_rule: bool) -> bool {
	if len(s) == 0 {return false}
	start := 0
	for i in 0 ..= len(s) {
		if i == len(s) || s[i] == '.' {
			id := s[start:i]
			if len(id) == 0 {return false}
			for c in transmute([]u8)id {
				ok := is_lower_alnum(c) || (c >= 'A' && c <= 'Z') || c == '-'
				if !ok {return false}
			}
			if numeric_rule && all_digits(id) && len(id) > 1 && id[0] == '0' {return false}
			start = i + 1
		}
	}
	return true
}

// Relative paths. No absolute, empty, dot or dot-dot component, no backslash, only
// visible ASCII. Textual equality is then equality of the path.
@(private)
safe_rel :: proc "contextless" (p: string) -> bool {
	if len(p) == 0 || len(p) > MAX_REL_PATH {return false}
	start := 0
	for i in 0 ..= len(p) {
		if i == len(p) || p[i] == '/' {
			comp := p[start:i]
			if len(comp) == 0 || len(comp) > MAX_COMPONENT || comp == "." || comp == ".." {return false}
			start = i + 1
			continue
		}
		c := p[i]
		if c <= 0x20 || c >= 0x7f || c == '\\' {return false}
	}
	return true
}

@(private)
fold_eq :: proc "contextless" (a, b: string) -> bool {
	if len(a) != len(b) {return false}
	for i in 0 ..< len(a) {
		x, y := a[i], b[i]
		if x >= 'A' && x <= 'Z' {x += 32}
		if y >= 'A' && y <= 'Z' {y += 32}
		if x != y {return false}
	}
	return true
}

// -- host grants -----------------------------------------------------------

// Decode scope names from a query or option list into a Request. This is parsing only:
// unknown and repeated names are refused and nothing else is judged. It takes no
// ceiling and so cannot enlarge one. Whether a known name is granted is decided once,
// by discover against the host ceiling, which refuses a name above it as Not_Granted.
request_from_names :: proc(names: []string, id: string, executable_only: bool) -> (req: Request, err: Source_Error) {
	if len(names) > MAX_LIST {return {}, .Budget}
	req.id = id
	req.executable_only = executable_only
	if len(names) == 0 {return req, .None}
	for n in names {
		s, ok := parse_scope(n)
		if !ok {return {}, .Unknown_Item}
		if s in req.requested {return {}, .Duplicate}
		req.requested += {s}
	}
	req.has_requested = true
	return req, .None
}

// -- strict JSON -----------------------------------------------------------

@(private)
Jkind :: enum u8 {
	Object,
	Array,
	String,
	Number,
}

// One node. Members of an object carry their key. Children link through `next`.
@(private)
Jnode :: struct {
	kind:  Jkind,
	key:   string,
	s:     string,
	num:   u64,
	first: int,
	next:  int,
	count: int,
}

@(private)
Jtree :: struct {
	src:   string,
	pos:   int,
	nodes: [dynamic]Jnode,
}

@(private)
jtree_destroy :: proc(t: ^Jtree) {
	delete(t.nodes)
	t^ = {}
}

// Parse one document. Strings stay views into `src`. Duplicate keys, escapes, non ASCII
// bytes, floats, negative numbers, booleans and null are refused. Counts and depth are
// bounded before each allocation.
@(private)
json_parse :: proc(src: []byte, a: mem.Allocator) -> (t: Jtree, root: int, err: Source_Error) {
	if len(src) > MAX_DOC_BYTES {return {}, -1, .Budget}
	t.src = string(src)
	t.nodes = make([dynamic]Jnode, 0, 0, a)
	root, err = jparse_value(&t, 1)
	if err == .None {
		jskip(&t)
		if t.pos != len(t.src) {err = .Malformed}
	}
	if err != .None {
		jtree_destroy(&t)
		return {}, -1, err
	}
	return t, root, .None
}

@(private)
jskip :: proc(t: ^Jtree) {
	for t.pos < len(t.src) {
		switch t.src[t.pos] {
		case ' ', '\t', '\n', '\r': t.pos += 1
		case: return
		}
	}
}

@(private)
jnew :: proc(t: ^Jtree, n: Jnode) -> (int, Source_Error) {
	if len(t.nodes) >= MAX_JSON_NODES {return -1, .Budget}
	if _, e := append(&t.nodes, n); e != nil {return -1, .Out_Of_Memory}
	return len(t.nodes) - 1, .None
}

@(private)
jstring :: proc(t: ^Jtree) -> (s: string, err: Source_Error) {
	if t.pos >= len(t.src) || t.src[t.pos] != '"' {return "", .Malformed}
	t.pos += 1
	start := t.pos
	for t.pos < len(t.src) {
		c := t.src[t.pos]
		if c == '"' {
			s = t.src[start:t.pos]
			t.pos += 1
			return s, .None
		}
		if c < 0x20 || c >= 0x7f || c == '\\' {return "", .Malformed}
		t.pos += 1
	}
	return "", .Malformed
}

@(private)
jparse_value :: proc(t: ^Jtree, depth: int) -> (idx: int, err: Source_Error) {
	if depth > MAX_JSON_DEPTH {return -1, .Budget}
	jskip(t)
	if t.pos >= len(t.src) {return -1, .Malformed}
	switch t.src[t.pos] {
	case '"':
		s := jstring(t) or_return
		return jnew(t, Jnode{kind = .String, s = s, first = -1, next = -1})
	case '{': return jparse_object(t, depth)
	case '[': return jparse_array(t, depth)
	case '0' ..= '9':
		start := t.pos
		for t.pos < len(t.src) && t.src[t.pos] >= '0' && t.src[t.pos] <= '9' {t.pos += 1}
		digits := t.src[start:t.pos]
		if len(digits) > 10 || (len(digits) > 1 && digits[0] == '0') {return -1, .Malformed}
		if t.pos < len(t.src) {
			switch t.src[t.pos] {
			case '.', 'e', 'E', '-', '+': return -1, .Malformed
			}
		}
		n: u64
		for c in transmute([]u8)digits {n = n * 10 + u64(c - '0')}
		return jnew(t, Jnode{kind = .Number, num = n, first = -1, next = -1})
	}
	return -1, .Malformed
}

@(private)
jparse_array :: proc(t: ^Jtree, depth: int) -> (idx: int, err: Source_Error) {
	t.pos += 1
	idx = jnew(t, Jnode{kind = .Array, first = -1, next = -1}) or_return
	jskip(t)
	if t.pos < len(t.src) && t.src[t.pos] == ']' {
		t.pos += 1
		return idx, .None
	}
	last := -1
	for {
		child := jparse_value(t, depth + 1) or_return
		if last < 0 {t.nodes[idx].first = child} else {t.nodes[last].next = child}
		last = child
		t.nodes[idx].count += 1
		jskip(t)
		if t.pos >= len(t.src) {return -1, .Malformed}
		switch t.src[t.pos] {
		case ',': t.pos += 1
		case ']':
			t.pos += 1
			return idx, .None
		case: return -1, .Malformed
		}
	}
}

@(private)
jparse_object :: proc(t: ^Jtree, depth: int) -> (idx: int, err: Source_Error) {
	t.pos += 1
	idx = jnew(t, Jnode{kind = .Object, first = -1, next = -1}) or_return
	jskip(t)
	if t.pos < len(t.src) && t.src[t.pos] == '}' {
		t.pos += 1
		return idx, .None
	}
	last := -1
	for {
		jskip(t)
		key := jstring(t) or_return
		for m := t.nodes[idx].first; m >= 0; m = t.nodes[m].next {
			if t.nodes[m].key == key {return -1, .Duplicate}
		}
		jskip(t)
		if t.pos >= len(t.src) || t.src[t.pos] != ':' {return -1, .Malformed}
		t.pos += 1
		child := jparse_value(t, depth + 1) or_return
		t.nodes[child].key = key
		if last < 0 {t.nodes[idx].first = child} else {t.nodes[last].next = child}
		last = child
		t.nodes[idx].count += 1
		jskip(t)
		if t.pos >= len(t.src) {return -1, .Malformed}
		switch t.src[t.pos] {
		case ',': t.pos += 1
		case '}':
			t.pos += 1
			return idx, .None
		case: return -1, .Malformed
		}
	}
}

// Member of an object by key, or -1.
@(private)
jget :: proc(t: ^Jtree, obj: int, key: string) -> int {
	for m := t.nodes[obj].first; m >= 0; m = t.nodes[m].next {
		if t.nodes[m].key == key {return m}
	}
	return -1
}

// Every member key must be one of the allowed names.
@(private)
jonly :: proc(t: ^Jtree, obj: int, allowed: []string) -> bool {
	for m := t.nodes[obj].first; m >= 0; m = t.nodes[m].next {
		found := false
		for a in allowed {
			if t.nodes[m].key == a {found = true}
		}
		if !found {return false}
	}
	return true
}

// A required string member.
@(private)
jstr_req :: proc(t: ^Jtree, obj: int, key: string) -> (string, Source_Error) {
	m := jget(t, obj, key)
	if m < 0 || t.nodes[m].kind != .String {return "", .Bad_Value}
	return t.nodes[m].s, .None
}

// An optional array of strings, bounded by MAX_LIST.
@(private)
jstr_list :: proc(t: ^Jtree, obj: int, key: string, out: ^[MAX_LIST]string) -> (n: int, err: Source_Error) {
	m := jget(t, obj, key)
	if m < 0 {return 0, .None}
	if t.nodes[m].kind != .Array {return 0, .Bad_Value}
	if t.nodes[m].count > MAX_LIST {return 0, .Budget}
	for c := t.nodes[m].first; c >= 0; c = t.nodes[c].next {
		if t.nodes[c].kind != .String {return 0, .Bad_Value}
		out[n] = t.nodes[c].s
		n += 1
	}
	return n, .None
}
