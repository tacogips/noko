// Pure decisions of `noko doctor storage`: scope selection, walk admission,
// checked accumulation, ranking and argument admission. This package performs
// no filesystem, process, database or transport effect. The Darwin reader in
// odin/doctorstorage/local calls these same procedures, and so does the replay
// runner of the Quint model.
package doctorstorage

import "core:slice"

MAX_DEPTH :: 64
MAX_VISITS :: 100_000
MAX_ROWS :: 100_000
MAX_EXAMINED :: 1_000_000
MAX_OWNED_BYTES :: 64 << 20
MAX_LOCK_BYTES :: 16 << 20
MAX_REGISTRY_BYTES :: 256 << 10
MAX_JSON_NESTING :: 32
DEFAULT_TOP :: u64(20)
BUBBLEWRAP_REQUIRED :: "0.13.1"
BUBBLEWRAP_ADVICE :: "install upstream Bubblewrap 0.13.1 or later, or use the container sandbox backend"
UNSYNCED_HINT :: "package store not synced to database; run 'noko package sync'"

Scope :: enum u8 {
	User,
	Project,
	All,
}

Root :: enum u8 {
	User,
	Project,
}

Kind :: enum u8 {
	Directory,
	Link,
	Other,
}

// Bounded diagnostic reasons. None means admitted.
Reason :: enum u8 {
	None,
	Absent,
	Wrong_Type,
	Refused_Link,
	Dangling,
	Inaccessible,
	Read_Failed,
	Stat_Failed,
	Interrupted,
	Changed,
	Depth_Cutoff,
	Visit_Cutoff,
	Legacy_Excluded,
	Unsafe,
	Too_Large,
	Corrupt,
	Unrecognized,
	Unavailable,
}

Status :: enum u8 {
	Complete,
	Partial,
	Refused,
	Unavailable,
}

// A whole report is refused for these. No partial list is published.
Refusal :: enum u8 {
	None,
	Base_Path,
	Capacity,
	Name,
	Overflow,
	Allocation,
}

Row :: struct {
	path:    string,
	bytes:   u64,
	ordinal: int,
}

scope_of :: proc(s: string) -> (Scope, bool) {
	switch s {
	case "user": return .User, true
	case "project": return .Project, true
	case "all": return .All, true
	}
	return .User, false
}

scope_name :: proc(s: Scope) -> string {
	switch s {
	case .User: return "user"
	case .Project: return "project"
	case .All: return "all"
	}
	return ""
}

selected :: proc(scope: Scope, root: Root) -> bool {
	switch scope {
	case .User: return root == .User
	case .Project: return root == .Project
	case .All: return true
	}
	return false
}

// Charge one visit at depth. The visit is admitted iff depth is at most
// MAX_DEPTH and visits remain. A refused visit charges nothing.
charge :: proc(depth, remaining: int) -> (left: int, cut: Reason) {
	if depth > MAX_DEPTH {return remaining, .Depth_Cutoff}
	if remaining <= 0 {return remaining, .Visit_Cutoff}
	return remaining - 1, .None
}

// A link contributes nothing and a directory only its descendants.
contribution :: proc(kind: Kind, length: u64) -> u64 {
	return length if kind == .Other else 0
}

add_bytes :: proc(total, more: u64) -> (sum: u64, ok: bool) {
	if more > max(u64) - total {return total, false}
	return total + more, true
}

// Capacity is checked before an append.
admits :: proc(used, more, limit: int) -> bool {
	return used >= 0 && more >= 0 && used <= limit && more <= limit - used
}

@(private)
Component :: struct {
	kind: int, // 0 root, 1 leading ".", 2 "..", 3 name
	name: string,
}

// Components as Rust Path sees them: repeated separators and inner "." vanish.
@(private)
next_component :: proc(path: string, at: ^int) -> (Component, bool) {
	start := at^
	if start == 0 && len(path) > 0 && path[0] == '/' {
		at^ = 1
		return {0, ""}, true
	}
	i := start
	for i < len(path) {
		for i < len(path) && path[i] == '/' {i += 1}
		if i >= len(path) {break}
		j := i
		for j < len(path) && path[j] != '/' {j += 1}
		part := path[i:j]
		if part == "." {
			if i == 0 {
				at^ = j
				return {1, ""}, true
			}
			i = j
			continue
		}
		at^ = j
		if part == ".." {return {2, ""}, true}
		return {3, part}, true
	}
	at^ = len(path)
	return {}, false
}

// Case-sensitive component order. A prefix sorts first.
path_compare :: proc(a, b: string) -> int {
	i, j := 0, 0
	for {
		x, more_x := next_component(a, &i)
		y, more_y := next_component(b, &j)
		if !more_x && !more_y {return 0}
		if !more_x {return -1}
		if !more_y {return 1}
		if x.kind != y.kind {return -1 if x.kind < y.kind else 1}
		if x.name != y.name {return -1 if x.name < y.name else 1}
	}
}

// Larger first, then path order, then encounter order.
row_before :: proc(a, b: Row) -> bool {
	if a.bytes != b.bytes {return a.bytes > b.bytes}
	c := path_compare(a.path, b.path)
	if c != 0 {return c < 0}
	return a.ordinal < b.ordinal
}

// Sum every row before any prefix is taken, then rank in place.
rank :: proc(rows: []Row) -> (total: u64, ok: bool) {
	for row in rows {
		total = add_bytes(total, row.bytes) or_return
	}
	slice.sort_by(rows, row_before)
	return total, true
}

visible_count :: proc(top: u64, count: int) -> int {
	if count <= 0 {return 0}
	return int(top) if top < u64(count) else count
}

// Unsigned decimal with an optional leading plus, within u64.
parse_top :: proc(s: string) -> (u64, bool) {
	digits := s
	if len(digits) > 0 && digits[0] == '+' {digits = digits[1:]}
	if len(digits) == 0 {return 0, false}
	value: u64
	for i in 0 ..< len(digits) {
		c := digits[i]
		if c < '0' || c > '9' {return 0, false}
		d := u64(c - '0')
		if value > (max(u64) - d) / 10 {return 0, false}
		value = value * 10 + d
	}
	return value, true
}

// "bubblewrap X.Y.Z" compared numerically with 0.13.1.
bubblewrap_supported :: proc(banner: string) -> bool {
	text := banner
	for len(text) > 0 && (text[len(text) - 1] == '\n' || text[len(text) - 1] == ' ') {
		text = text[:len(text) - 1]
	}
	PREFIX :: "bubblewrap "
	if len(text) <= len(PREFIX) || text[:len(PREFIX)] != PREFIX {return false}
	text = text[len(PREFIX):]
	parts: [3]u64
	n, start := 0, 0
	for i in 0 ..= len(text) {
		if i < len(text) && text[i] != '.' {continue}
		if n >= 3 || start == i || text[start] == '+' {return false}
		v, ok := parse_top(text[start:i])
		if !ok {return false}
		parts[n] = v
		n += 1
		start = i + 1
	}
	if n != 3 {return false}
	required := [3]u64{0, 13, 1}
	for i in 0 ..< 3 {
		if parts[i] != required[i] {return parts[i] > required[i]}
	}
	return true
}

// Bracket nesting outside strings stays within MAX_JSON_NESTING.
nesting_admitted :: proc(data: []u8) -> bool {
	depth := 0
	quoted, escaped := false, false
	for c in data {
		if quoted {
			if escaped {
				escaped = false
			} else if c == '\\' {
				escaped = true
			} else if c == '"' {
				quoted = false
			}
			continue
		}
		switch c {
		case '"': quoted = true
		case '{', '[':
			depth += 1
			if depth > MAX_JSON_NESTING {return false}
		case '}', ']': depth -= 1
		}
	}
	return true
}

reason_name :: proc(r: Reason) -> string {
	switch r {
	case .None: return "none"
	case .Absent: return "absent"
	case .Wrong_Type: return "wrong_type"
	case .Refused_Link: return "refused_link"
	case .Dangling: return "dangling"
	case .Inaccessible: return "inaccessible"
	case .Read_Failed: return "read_failed"
	case .Stat_Failed: return "stat_failed"
	case .Interrupted: return "interrupted"
	case .Changed: return "changed"
	case .Depth_Cutoff: return "depth_cutoff"
	case .Visit_Cutoff: return "visit_cutoff"
	case .Legacy_Excluded: return "legacy_excluded"
	case .Unsafe: return "unsafe"
	case .Too_Large: return "too_large"
	case .Corrupt: return "corrupt"
	case .Unrecognized: return "unrecognized"
	case .Unavailable: return "unavailable"
	}
	return ""
}

reason_status :: proc(r: Reason) -> Status {
	switch r {
	case .None, .Absent: return .Complete
	case .Refused_Link, .Wrong_Type, .Dangling, .Unsafe, .Legacy_Excluded: return .Refused
	case .Unavailable: return .Unavailable
	case .Inaccessible, .Read_Failed, .Stat_Failed, .Interrupted, .Changed, .Depth_Cutoff, .Visit_Cutoff,
	     .Too_Large, .Corrupt, .Unrecognized:
		return .Partial
	}
	return .Complete
}

// The most severe status among the observed reasons.
status_of :: proc(counts: [Reason]u32) -> Status {
	result := Status.Complete
	for count, reason in counts {
		if count == 0 {continue}
		s := reason_status(reason)
		if s > result {result = s}
	}
	return result
}

status_name :: proc(s: Status) -> string {
	switch s {
	case .Complete: return "complete"
	case .Partial: return "partial"
	case .Refused: return "refused"
	case .Unavailable: return "unavailable"
	}
	return ""
}

refusal_name :: proc(r: Refusal) -> string {
	switch r {
	case .None: return "none"
	case .Base_Path: return "unsafe base path"
	case .Capacity: return "report capacity exceeded"
	case .Name: return "unrepresentable name"
	case .Overflow: return "size overflow"
	case .Allocation: return "allocation failed"
	}
	return ""
}
