package localconfig

import "core:unicode/utf8"
import ca "../configadmin"

// Pure admission and revision decisions. Nothing here touches a descriptor.

valid_control_free :: proc(s: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] < 0x20 || s[i] == 0x7f {return false}
	}
	return true
}

// ROOT: absolute UTF-8, no controls, no empty/dot/dot-dot component, no
// trailing slash, not "/", every component within NAME_MAX.
valid_root :: proc(root: string) -> bool {
	if len(root) < 2 || len(root) > MAX_PATH_BYTES || root[0] != '/' {return false}
	if root[len(root) - 1] == '/' {return false}
	if !utf8.valid_string(root) || !valid_control_free(root) {return false}
	start := 1
	for start <= len(root) {
		end := start
		for end < len(root) && root[end] != '/' {end += 1}
		comp := root[start:end]
		if len(comp) == 0 || len(comp) > 255 || comp == "." || comp == ".." {return false}
		start = end + 1
	}
	return true
}

valid_leaf_byte :: proc(c: u8, first: bool) -> bool {
	if c >= 'a' && c <= 'z' {return true}
	if first {return false}
	return (c >= '0' && c <= '9') || c == ' ' || c == '_' || c == '-'
}

// Lowercase ASCII leaf: starts with a letter, letters digits space _ -,
// no trailing space, at most MAX_LEAF bytes, never the settings name.
valid_leaf :: proc(v: string) -> bool {
	if len(v) == 0 || len(v) > MAX_LEAF || v == SETTINGS_NAME {return false}
	for i in 0 ..< len(v) {
		if !valid_leaf_byte(v[i], i == 0) {return false}
	}
	return v[len(v) - 1] != ' '
}

// Profile name: [a-z][a-z0-9_-]{0,31}.
valid_name :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > MAX_NAME {return false}
	for i in 0 ..< len(name) {
		c := name[i]
		ok := (c >= 'a' && c <= 'z') || (i > 0 && ((c >= '0' && c <= '9') || c == '_' || c == '-'))
		if !ok {return false}
	}
	return true
}

key_of :: proc(k: string) -> Key {
	switch k {
	case "run_store": return .Run_Store
	case "artifact_root": return .Artifact_Root
	}
	return .None
}

key_name :: proc(k: Key) -> string {
	switch k {
	case .Run_Store: return "run_store"
	case .Artifact_Root: return "artifact_root"
	case .None: return ""
	}
	return ""
}

// Canonical decimal 1..u64 max: digits only, no sign, no leading zero.
parse_revision :: proc(s: string) -> (v: u64, ok: bool) {
	if len(s) == 0 || len(s) > 20 || s[0] == '0' {return 0, false}
	for i in 0 ..< len(s) {
		c := s[i]
		if c < '0' || c > '9' {return 0, false}
		d := u64(c - '0')
		if v > (max(u64) - d) / 10 {return 0, false}
		v = v * 10 + d
	}
	return v, v >= 1
}

// Decimal digits of v into dst; returns the used prefix.
format_u64 :: proc(dst: ^[20]u8, v: u64) -> string {
	n := 20
	x := v
	for {
		n -= 1
		dst[n] = u8('0' + x % 10)
		x /= 10
		if x == 0 {break}
	}
	return string(dst[n:])
}

set_leaf :: proc(l: ^Leaf, v: string) -> bool {
	if !valid_leaf(v) {return false}
	l.buf = {}
	copy(l.buf[:], v)
	l.n = u8(len(v))
	return true
}

// The two data leaves must be distinct after defaults are applied.
leaves_distinct :: proc(s: ^Settings) -> bool {
	a, _ := effective(s, .Run_Store)
	b, _ := effective(s, .Artifact_Root)
	return a != b
}

// Store an admitted extension record. The empty string removes it.
set_admin :: proc(b: ^Admin_Blob, v: string) -> bool {
	if v != "" && !ca.record_ok(v) {return false}
	b^ = {}
	copy(b.buf[:], v)
	b.n = u16(len(v))
	return true
}

// Strict admission of the complete file image.
parse_settings :: proc(data: []u8) -> (s: Settings, r: Reason) {
	if len(data) == 0 || len(data) > MAX_SETTINGS_BYTES {return {}, .Invalid}
	text := string(data)
	if !utf8.valid_string(text) {return {}, .Invalid}
	for i in 0 ..< len(data) {
		if (data[i] < 0x20 && data[i] != '\n') || data[i] == 0x7f {return {}, .Invalid}
	}
	if data[len(data) - 1] != '\n' {return {}, .Invalid}
	seen_format, seen_rev, seen_run, seen_art, seen_admin := false, false, false, false, false
	pos := 0
	for pos < len(text) {
		end := pos
		for text[end] != '\n' {end += 1}
		line := text[pos:end]
		pos = end + 1
		eq := -1
		for i in 0 ..< len(line) {
			if line[i] == '=' {
				eq = i
				break
			}
		}
		if eq <= 0 || eq == len(line) - 1 {return {}, .Invalid}
		key, value := line[:eq], line[eq + 1:]
		switch key {
		case "format":
			if seen_format || value != "1" {return {}, .Invalid}
			seen_format = true
		case "revision":
			if seen_rev {return {}, .Invalid}
			rev, ok := parse_revision(value)
			if !ok {return {}, .Invalid}
			s.revision = rev
			seen_rev = true
		case "run_store":
			if seen_run || !set_leaf(&s.run_store, value) {return {}, .Invalid}
			seen_run = true
		case "artifact_root":
			if seen_art || !set_leaf(&s.artifact_root, value) {return {}, .Invalid}
			seen_art = true
		case "color_scheme":
			// Disk values are canonical. A second line is invalid because the
			// first one already left color set.
			if s.color != .Unset {return {}, .Invalid}
			switch value {
			case "light": s.color = .Light
			case "dark": s.color = .Dark
			case "system": s.color = .System
			case: return {}, .Invalid
			}
		case "admin":
			if seen_admin || !set_admin(&s.admin, value) {return {}, .Invalid}
			seen_admin = true
		case:
			return {}, .Invalid
		}
	}
	if !seen_format || !seen_rev || !leaves_distinct(&s) {return {}, .Invalid}
	return s, .None
}

// Canonical rendering: format, revision, then stored leaves in key order.
render_settings :: proc(s: ^Settings, dst: ^[MAX_SETTINGS_BYTES]u8) -> int {
	n := 0
	put :: proc(buf: ^[MAX_SETTINGS_BYTES]u8, pos: ^int, text: string) {
		copy(buf[pos^:], text)
		pos^ += len(text)
	}
	put(dst, &n, "format=1\nrevision=")
	digits: [20]u8
	put(dst, &n, format_u64(&digits, s.revision))
	put(dst, &n, "\n")
	if s.run_store.n > 0 {
		put(dst, &n, "run_store=")
		put(dst, &n, leaf_string(&s.run_store))
		put(dst, &n, "\n")
	}
	if s.artifact_root.n > 0 {
		put(dst, &n, "artifact_root=")
		put(dst, &n, leaf_string(&s.artifact_root))
		put(dst, &n, "\n")
	}
	if s.color != .Unset {
		put(dst, &n, "color_scheme=")
		put(dst, &n, color_text(s.color))
		put(dst, &n, "\n")
	}
	if s.admin.n > 0 {
		put(dst, &n, "admin=")
		put(dst, &n, admin_string(&s.admin))
		put(dst, &n, "\n")
	}
	return n
}

initial_settings :: proc() -> Settings {
	return Settings{revision = 1}
}

// The pure revision decision for one write. Stale is decided before
// exhaustion, and the revision moves by exactly one.
decide_set :: proc(cur: Settings, expected: u64, key: Key, value: string) -> (next: Settings, r: Reason) {
	if key == .None {return {}, .Bad_Key}
	if !valid_leaf(value) {return {}, .Bad_Value}
	if expected == 0 {return {}, .Bad_Revision}
	if expected != cur.revision {return {}, .Stale}
	if cur.revision == max(u64) {return {}, .Exhausted}
	next = cur
	next.revision = cur.revision + 1
	target := &next.run_store
	if key == .Artifact_Root {target = &next.artifact_root}
	_ = set_leaf(target, value)
	if !leaves_distinct(&next) {return {}, .Bad_Value}
	return next, .None
}

// The logical color name. An absent line reads as system and no operating
// system preference is ever consulted.
color_text :: proc(c: Color) -> string {
	switch c {
	case .Light: return "light"
	case .Dark: return "dark"
	case .Unset, .System: return "system"
	}
	return "system"
}

// Operator input only. ASCII letter case folds. Everything else must be exact.
parse_color :: proc(v: string) -> (Color, bool) {
	folded: [6]u8
	if len(v) == 0 || len(v) > len(folded) {return .Unset, false}
	for i in 0 ..< len(v) {
		c := v[i]
		if c >= 'A' && c <= 'Z' {c += 'a' - 'A'}
		folded[i] = c
	}
	switch string(folded[:len(v)]) {
	case "light": return .Light, true
	case "dark": return .Dark, true
	case "system": return .System, true
	}
	return .Unset, false
}

// Targeted negative controls for the replay gate. Production builds leave this
// empty. Accepted values are name, revision, color and twice.
@(private)
MUTANT :: #config(LOCALCONFIG_MUTANT, "")

@(private)
appearance_name_ok :: proc(bound, expected: string) -> bool {
	return MUTANT == "name" || bound == expected
}

// One admitted appearance request. It holds values only.
Appearance_Change :: struct {
	color:    Color,
	expected: u64,
}

// Admit the three request strings against the bound profile name before any
// IO. The name is only compared and never used to locate a file. An expected
// revision at the u64 bound has no successor.
admit_appearance :: proc(bound, expected_profile, expected_revision, color_scheme: string) -> (change: Appearance_Change, r: Reason) {
	if !appearance_name_ok(bound, expected_profile) {return {}, .Bad_Profile}
	expected, rok := parse_revision(expected_revision)
	if !rok {return {}, .Bad_Revision}
	color, cok := parse_color(color_scheme)
	if !cok {return {}, .Bad_Value}
	if expected == max(u64) {return {}, .Exhausted}
	return Appearance_Change{color = color, expected = expected}, .None
}

// The pure appearance decision. Stale is decided before exhaustion. Both leaves
// are copied unchanged and the revision moves by exactly one, also when the
// color stays the same.
decide_appearance :: proc(cur: Settings, bound, expected_profile: string, change: Appearance_Change) -> (next: Settings, r: Reason) {
	if !appearance_name_ok(bound, expected_profile) {return {}, .Bad_Profile}
	if change.color == .Unset {return {}, .Bad_Value}
	if change.expected == 0 {return {}, .Bad_Revision}
	if MUTANT != "revision" && change.expected != cur.revision {return {}, .Stale}
	if cur.revision == max(u64) {return {}, .Exhausted}
	next = cur
	next.revision = cur.revision + (2 if MUTANT == "twice" else 1)
	if MUTANT != "color" {next.color = change.color}
	return next, .None
}

// Reload admits identical rereads and strictly newer revisions only.
decide_reload :: proc(has: bool, prev, next: Settings) -> Reason {
	if !has {return .None}
	if next.revision < prev.revision {return .Rollback}
	if next.revision == prev.revision && next != prev {return .Rollback}
	return .None
}

// Total derived-path bound: ROOT, NAME and the longest derived leaf.
resolve :: proc(root, name: string) -> (loc: Locator, r: Reason) {
	if !valid_root(root) {return {}, .Bad_Locator}
	if !valid_name(name) {return {}, .Bad_Profile}
	if len(root) + len(name) + STAGING_SLACK > MAX_PATH_BYTES {return {}, .Bad_Locator}
	copy(loc.root[:], root)
	loc.root_n = u16(len(root))
	copy(loc.name[:], name)
	loc.name_n = u8(len(name))
	loc.valid = true
	return loc, .None
}

// Resolved absolute data path ROOT/NAME/LEAF into dst; false if it overflows.
join_path :: proc(dst: []u8, root, name, leaf: string) -> (string, bool) {
	n := len(root) + 1 + len(name)
	if len(leaf) > 0 {n += 1 + len(leaf)}
	if n > len(dst) || n > MAX_PATH_BYTES {return "", false}
	i := copy(dst, root)
	dst[i] = '/'
	i += 1
	i += copy(dst[i:], name)
	if len(leaf) > 0 {
		dst[i] = '/'
		i += 1
		i += copy(dst[i:], leaf)
	}
	return string(dst[:i]), true
}
