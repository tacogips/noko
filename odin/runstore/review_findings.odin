package runstore

// Opt-in copy of the finding sets that replay already validated. It adds no
// format and no writer. review_check_payload hands it the canonical bytes only
// after every reference, size, hash, canonical and domain digest check.

import fc "../flowcore"
import rp "../reviewpersist"
import "base:runtime"
import "core:mem"

REVIEW_FINDING_GROUPS :: 128

// The rows borrow set. Both are owned by the collector.
Review_Finding_Group :: struct {
	revision: u64,
	ticket:   fc.Ticket,
	set:      []u8,
	rows:     []rp.Finding,
}

// Set allocator before use and release on every exit. exhausted separates a
// bound or allocation failure from bad evidence.
Review_Finding_Collector :: struct {
	allocator: runtime.Allocator,
	groups:    [REVIEW_FINDING_GROUPS]Review_Finding_Group,
	n:         int,
	exhausted: bool,
}

// Wipe and free every group. The allocator is kept.
review_findings_release :: proc(c: ^Review_Finding_Collector) {
	if c == nil {return}
	for &group in c.groups[:c.n] {
		review_finding_group_release(c.allocator, &group)
	}
	c.n, c.exhausted = 0, false
}

// Two reads saw the same groups with the same bytes.
review_findings_equal :: proc(a, b: ^Review_Finding_Collector) -> bool {
	if a == nil || b == nil || a.n != b.n {return false}
	for group, i in a.groups[:a.n] {
		other := b.groups[i]
		if group.revision != other.revision || group.ticket != other.ticket || string(group.set) != string(other.set) {return false}
	}
	return true
}

@(private)
review_finding_group_release :: proc(allocator: runtime.Allocator, group: ^Review_Finding_Group) {
	if len(group.set) > 0 {mem.zero_explicit(raw_data(group.set), len(group.set))}
	if len(group.rows) > 0 {mem.zero_explicit(raw_data(group.rows), len(group.rows) * size_of(rp.Finding))}
	delete(group.set, allocator)
	delete(group.rows, allocator)
	group^ = {}
}

// Little endian length with a check that the four bytes exist.
@(private)
review_finding_length :: proc "contextless" (src: []u8, pos: ^int) -> (int, bool) {
	if len(src) - pos^ < 4 {return 0, false}
	value := u32(0)
	for i in 0 ..< 4 {value |= u32(src[pos^ + i]) << uint(8 * i)}
	pos^ += 4
	if u64(value) > u64(rp.MAX_SET_BYTES) {return 0, false}
	return int(value), true
}

@(private)
review_finding_text :: proc "contextless" (src: []u8, pos: ^int, limit: int) -> (string, bool) {
	n, ok := review_finding_length(src, pos)
	if !ok || n < 1 || n > limit || n > len(src) - pos^ {return "", false}
	text := string(src[pos^:pos^ + n])
	pos^ += n
	return text, true
}

// Decode one already validated canonical set. The strings borrow set. The
// lengths and the severity are still checked and the set must be consumed.
@(private)
review_finding_decode :: proc "contextless" (set: []u8, rows: []rp.Finding) -> bool {
	pos := 0
	count, counted := review_finding_length(set, &pos)
	if !counted || count != len(rows) {return false}
	for &row in rows {
		size, sized := review_finding_length(set, &pos)
		if !sized || size > len(set) - pos {return false}
		end := pos + size
		tuple := set[:end]
		rule, rule_ok := review_finding_text(tuple, &pos, rp.MAX_RULE_BYTES)
		location, location_ok := review_finding_text(tuple, &pos, rp.MAX_LOCATION_BYTES)
		if !rule_ok || !location_ok || pos >= end {return false}
		severity := rp.Severity(tuple[pos])
		pos += 1
		if severity == .Invalid || severity > .Critical {return false}
		defect, defect_ok := review_finding_text(tuple, &pos, rp.MAX_DEFECT_BYTES)
		if !defect_ok || pos != end {return false}
		row = {rule = rule, location = location, severity = severity, defect = defect}
	}
	return pos == len(set)
}

// Copy before replay reuses its scratch.
@(private)
review_findings_add :: proc(c: ^Review_Finding_Collector, revision: u64, ticket: fc.Ticket, set: []u8) -> Reason {
	if c.n >= REVIEW_FINDING_GROUPS {
		c.exhausted = true
		return .Limit
	}
	pos := 0
	count, counted := review_finding_length(set, &pos)
	if !counted || count < 1 || count > rp.MAX_FINDINGS {return .Bad_Result}
	group := Review_Finding_Group{revision = revision, ticket = ticket}
	set_error, rows_error: runtime.Allocator_Error
	group.set, set_error = make([]u8, len(set), c.allocator)
	group.rows, rows_error = make([]rp.Finding, count, c.allocator)
	if set_error != nil || rows_error != nil {
		review_finding_group_release(c.allocator, &group)
		c.exhausted = true
		return .Limit
	}
	copy(group.set, set)
	if !review_finding_decode(group.set, group.rows) {
		review_finding_group_release(c.allocator, &group)
		return .Bad_Result
	}
	c.groups[c.n] = group
	c.n += 1
	return .None
}
