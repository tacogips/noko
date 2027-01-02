// Pure selection, admission, readiness and commit decisions. The same
// comparisons are proved in proofs/Pkgview.lean and modeled in model.qnt.
package pkgview

import "core:slice"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"

same_workflows :: proc(a, b: []Workflow_Ref) -> bool {
	if len(a) != len(b) {return false}
	for i in 0 ..< len(a) {
		if a[i] != b[i] {return false}
	}
	return true
}

// The installed join. The first disagreeing fact names the refusal.
compare_facts :: proc(claimed, observed: Facts) -> Reason {
	if claimed.store_root != observed.store_root || claimed.lock_root != observed.lock_root || claimed.installation != observed.installation {
		return .Roots_Changed
	}
	if claimed.lock_name != observed.lock_name || claimed.generation != observed.generation {return .Evidence_Changed}
	if claimed.name != observed.name || claimed.kind != observed.kind {return .Identity}
	if claimed.version != observed.version {return .Version}
	if claimed.pin != observed.pin {return .Pin}
	if claimed.fingerprint != observed.fingerprint {return .Fingerprint}
	if !same_workflows(claimed.workflows, observed.workflows) {return .Workflows}
	return .None
}

Init_Refusal :: enum u8 {
	None,
	Working_Directory,
	Not_Directory,
	Manifest_Exists,
	Replace,
	Occupied,
}

// Init creates only in an absent leaf or an empty directory. Overwrite is
// recognized and never replaces content.
init_decision :: proc(is_ancestor, exists, is_directory, has_manifest, overwrite: bool, entries: int) -> Init_Refusal {
	if is_ancestor {return .Working_Directory}
	if !exists {return .None}
	if !is_directory {return .Not_Directory}
	if has_manifest {return .Replace if overwrite else .Manifest_Exists}
	if entries != 0 {return .Occupied}
	return .None
}

// No offline evidence can satisfy a refresh request.
refresh_refused :: proc(refresh: bool) -> bool {
	return refresh
}

// Commit keeps the previous accepted value unless everything agrees.
commit :: proc(previous: $T, candidate: T, reason: Reason, cancelled: bool) -> (T, Reason) {
	if cancelled {return previous, .Cancelled}
	if reason != .None {return previous, reason}
	return candidate, .None
}

@(private)
find_row :: proc(rows: []Installed_Row, name: string) -> int {
	for r, i in rows {
		if r.name == name {return i}
	}
	return -1
}

@(private)
visit_closure :: proc(rows: []Installed_Row, index: int, marks: []u8) -> bool {
	switch marks[index] {
	case 1: return false // cycle
	case 2: return true
	}
	marks[index] = 1
	row := rows[index]
	for dep in row.dependencies {
		if dep.name == row.name {return false}
		at := find_row(rows, dep.name)
		if at < 0 {return false}
		target := rows[at]
		want_kind := dep.kind if dep.kind != "" else "workflow"
		if !target.verified || target.kind != want_kind {return false}
		if dep.registry != "" && dep.registry != target.registry {return false}
		if !visit_closure(rows, at, marks) {return false}
	}
	marks[index] = 2
	return true
}

// Every requirement resolves in the same scope, without cycles. A branch
// mismatch is advisory for an installed dependency.
dependency_closure :: proc(rows: []Installed_Row, name: string) -> bool {
	at := find_row(rows, name)
	if at < 0 || !rows[at].verified {return false}
	marks := make([]u8, len(rows), context.temp_allocator)
	if len(marks) != len(rows) {return false}
	return visit_closure(rows, at, marks)
}

classify :: proc(valid_local: bool, join: Reason, definitions: int, closure: bool, loop_issues: int) -> (State, Reason) {
	if !valid_local {return .Invalid, .Identity}
	if join != .None {return .ValidLocal, join}
	if definitions == 0 {return .Installed, .Workflows}
	if !closure {return .Blocked, .Dependency}
	if loop_issues > 0 {return .Blocked, .Loop}
	return .Ready, .None
}

// Full lowercase mapping of these two code points is context dependent.
unsupported_case :: proc(value: string) -> bool {
	for r in value {
		if r == 0x130 || r == 0x3A3 {return true}
	}
	return false
}

equal_lower :: proc(a, b: string) -> bool {
	x, y := a, b
	for len(x) > 0 && len(y) > 0 {
		r, n := utf8.decode_rune_in_string(x)
		s, m := utf8.decode_rune_in_string(y)
		if unicode.to_lower(r) != unicode.to_lower(s) {return false}
		x, y = x[n:], y[m:]
	}
	return len(x) == 0 && len(y) == 0
}

@(private)
any_match :: proc(wanted, have: []string) -> bool {
	if len(wanted) == 0 {return true}
	for w in wanted {
		for h in have {
			if equal_lower(w, h) {return true}
		}
	}
	return false
}

// ANY within a repeated option and AND across tags, backends and name.
record_matches :: proc(record: Record, filter: Filter) -> bool {
	if filter.name != "" && record.name != filter.name {return false}
	return any_match(filter.tags, record.tags) && any_match(filter.backends, record.backends)
}

// First record wins for each registry, name and directory tuple. Matching
// happens after deduplication. Results borrow from records.
kept_names :: proc(records: []Record, filter: Filter, allocator := context.allocator) -> []string {
	seen := make(map[string]bool, 16, context.temp_allocator)
	names := make([dynamic]string, allocator)
	for r in records {
		key := strings.concatenate({r.registry, "\x00", r.name, "\x00", r.directory}, context.temp_allocator)
		if key in seen {continue}
		seen[key] = true
		if record_matches(r, filter) {append(&names, r.name)}
	}
	return names[:]
}

// Rows of one scope in ascending byte order of names.
sort_rows :: proc(rows: []Row) {
	slice.sort_by(rows, proc(a, b: Row) -> bool {return a.name < b.name})
}

// Append the rows of one scope. Exact name first, then discovery membership.
select_rows :: proc(out: ^[dynamic]Row, scope_rows: []Row, name: string, filtered: bool, members: []string) {
	for row in scope_rows {
		if name != "" && row.name != name {continue}
		if filtered && !slice.contains(members, row.name) {continue}
		append(out, row)
	}
}

// One global truncation after every scope was selected.
truncate_rows :: proc(rows: []Row, limit: u64) -> []Row {
	if limit >= u64(len(rows)) {return rows}
	n := int(limit)
	return rows[:n]
}
