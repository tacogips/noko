// Pure decisions of the loopback work detail and lanes queries. No OS, store,
// CLI, vendor or provider import. The host asks these questions and nothing
// else here. Only the grant of odin/workgraph is reused.
package workdetail

import wg "../workgraph"

// The largest page one response may carry.
PAGE_LIMIT :: 6
MAX_U64_DIGITS :: 20

Profile :: enum u8 {
	Show,
	Lanes,
}

SHOW_ROOT :: "workShow"
LANES_ROOT :: "workLanes"

// The one root field a profile mounts.
root_of :: proc "contextless" (p: Profile) -> string {
	switch p {
	case .Show: return SHOW_ROOT
	case .Lanes: return LANES_ROOT
	}
	return ""
}

// Whether a field is exactly the root of the selected profile.
root_matches :: proc "contextless" (p: Profile, field: string) -> bool {
	return field == root_of(p)
}

// The value of --profile at launch. Anything else is not a profile.
profile_parse :: proc "contextless" (text: string) -> (p: Profile, ok: bool) {
	switch text {
	case "show": return .Show, true
	case "lanes": return .Lanes, true
	}
	return .Show, false
}

// Canonical decimal u64 without sign, leading zeros or overflow.
parse_u64 :: proc "contextless" (text: string) -> (value: u64, ok: bool) {
	n := len(text)
	if n == 0 || n > MAX_U64_DIGITS {return 0, false}
	if n > 1 && text[0] == '0' {return 0, false}
	for i in 0 ..< n {
		c := text[i]
		if c < '0' || c > '9' {return 0, false}
		d := u64(c - '0')
		if value > (max(u64) - d) / 10 {return 0, false}
		value = value * 10 + d
	}
	return value, true
}

// A page request: offset at least 0 and limit 1 through PAGE_LIMIT. The offset
// and limit are wide so no engine Int can wrap before this check.
page_ok :: proc "contextless" (offset, limit: i64) -> bool {
	return offset >= 0 && limit >= 1 && limit <= PAGE_LIMIT
}

// A guard is required for a continuation, so any positive offset.
guard_present_ok :: proc "contextless" (offset: i64, has_guard: bool) -> bool {
	return offset <= 0 || has_guard
}

// The guard can only test equality with the confirmed board version.
guard_ok :: proc "contextless" (has_guard: bool, guard, current: u64) -> bool {
	return !has_guard || guard == current
}

Page :: struct {
	start:     int, // first returned index
	shown:     int, // returned count, at most PAGE_LIMIT
	total:     int,
	truncated: bool, // rows remain after this page
}

// take m (drop s R) for s = min(o,n) and m = min(k,n-s). A denied page or a
// negative total yields nothing.
slice_of :: proc "contextless" (offset, limit: i64, total: int) -> Page {
	if !page_ok(offset, limit) || total < 0 {return {}}
	n := i64(total)
	s := offset < n ? offset : n
	room := n - s
	m := limit < room ? limit : room
	return Page{start = int(s), shown = int(m), total = total, truncated = m < room}
}

// Whether a read may start. Every condition of the list grant holds, the
// profile owns the root, the page is valid and a continuation names a guard.
grant :: proc "contextless" (p: Profile, scope_valid, identity: bool, kind_query: bool, field: string, offset, limit: i64, has_guard: bool, admitted, borrow: bool, dispatches: int) -> bool {
	scoped := scope_valid && page_ok(offset, limit) && guard_present_ok(offset, has_guard)
	return wg.grant(scoped, identity, kind_query && root_matches(p, field), admitted, borrow, dispatches)
}

// Admission of one operation: exact principal, query kind and the profile root.
admit :: proc "contextless" (p: Profile, identity, is_query: bool, field: string) -> bool {
	return wg.admit(identity, is_query, root_matches(p, field))
}
