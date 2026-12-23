// Package pkgindex owns the pure ordering, matching and naming rules of local
// registry indexes. It has no filesystem, CLI or JSON imports. Results borrow
// the strings of their inputs.
package pkgindex

import "core:fmt"
import "core:slice"
import "core:strings"

SEARCH_HINT :: "Next: noko workflow package"
ARCHIVE_EXTENSION :: ".nokopkg"

// The searchable projection of one index row. `ref` is the caller's row number.
Match :: struct {
	name, directory, title, description: string,
	tags, backends, workflow_ids:        []string,
	terms:                               []string, // plugin and addon names and execution kinds
	registry, root:                      string,
	ref:                                 int,
}

Filter :: struct {
	query:          string,
	tags, backends: []string,
}

@(private)
contains_folded :: proc(value, lowered: string) -> bool {
	return strings.contains(strings.to_lower(value, context.temp_allocator), lowered)
}

@(private)
any_folded :: proc(values: []string, lowered: string) -> bool {
	for value in values {
		if contains_folded(value, lowered) {return true}
	}
	return false
}

// ANY within one filter group and AND across groups. An empty group matches.
@(private)
any_equal :: proc(wanted, have: []string) -> bool {
	if len(wanted) == 0 {return true}
	for w in wanted {
		lowered := strings.to_lower(w, context.temp_allocator)
		for h in have {
			if strings.to_lower(h, context.temp_allocator) == lowered {return true}
		}
	}
	return false
}

matches :: proc(m: Match, f: Filter) -> bool {
	if !any_equal(f.tags, m.tags) || !any_equal(f.backends, m.backends) {return false}
	if f.query == "" {return true}
	q := strings.to_lower(f.query, context.temp_allocator)
	return(
		contains_folded(m.name, q) ||
		contains_folded(m.title, q) ||
		contains_folded(m.description, q) ||
		any_folded(m.tags, q) ||
		any_folded(m.backends, q) ||
		any_folded(m.workflow_ids, q) ||
		any_folded(m.terms, q))
}

@(private)
by_name_directory :: proc(a, b: Match) -> bool {
	if a.name != b.name {return a.name < b.name}
	return a.directory < b.directory
}

@(private)
by_identity :: proc(a, b: Match) -> bool {
	if a.name != b.name {return a.name < b.name}
	if a.registry != b.registry {return a.registry < b.registry}
	return a.root < b.root
}

// Filter, stable sort by name and directory, then truncate to the limit.
select_matches :: proc(all: []Match, f: Filter, limit: u64, allocator := context.allocator) -> []Match {
	out := make([dynamic]Match, allocator)
	for m in all {
		if matches(m, f) {append(&out, m)}
	}
	slice.stable_sort_by(out[:], by_name_directory)
	if limit < u64(len(out)) {resize(&out, int(limit))}
	return out[:]
}

// The second pass of `--all`: stable sort then keep the first of each name,
// registry and root. Works in place.
dedupe_identity :: proc(all: []Match) -> []Match {
	slice.stable_sort_by(all, by_identity)
	kept := 0
	for m in all {
		if kept > 0 {
			last := all[kept - 1]
			if last.name == m.name && last.registry == m.registry && last.root == m.root {continue}
		}
		all[kept] = m
		kept += 1
	}
	return all[:kept]
}

@(private)
is_control :: proc(r: rune) -> bool {
	return r < 0x20 || (r >= 0x7f && r <= 0x9f)
}

@(private)
write_cell :: proc(b: ^strings.Builder, cell: string) {
	blank := true
	for r in cell {
		if !is_control(r) && !strings.is_space(r) {blank = false}
	}
	if blank {
		strings.write_byte(b, '-')
		return
	}
	for r in cell {
		strings.write_rune(b, ' ' if is_control(r) else r)
	}
}

// Text rows joined by LF with the hint after nonempty results and a final LF.
render_text :: proc(rows: []Match, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	for m, i in rows {
		if i > 0 {strings.write_byte(&b, '\n')}
		summary := m.description if m.description != "" else m.title
		cells := [5]string {
			m.name,
			strings.join(m.workflow_ids, ", ", context.temp_allocator),
			m.registry,
			strings.join(m.tags, ", ", context.temp_allocator),
			summary,
		}
		for cell, at in cells {
			if at > 0 {strings.write_string(&b, "  ")}
			write_cell(&b, cell)
		}
	}
	if len(rows) > 0 {
		strings.write_byte(&b, '\n')
		strings.write_string(&b, SEARCH_HINT)
	}
	strings.write_byte(&b, '\n')
	return strings.to_string(b)
}

@(private)
unreserved :: proc(r: rune) -> bool {
	return (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '.' || r == '-' || r == '_'
}

// The historical filesystem key, percent encoding each other code point.
filesystem_key :: proc(value: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	for r in value {
		if unreserved(r) {
			strings.write_rune(&b, r)
		} else {
			fmt.sbprintf(&b, "%%%02X", int(r))
		}
	}
	return strings.to_string(b)
}

// A version usable as one release folder and one URL segment.
safe_version :: proc(version: string) -> bool {
	if version == "" || version == "." || version == ".." || len(version) > 255 {return false}
	for r in version {
		if is_control(r) || r == '/' || r == '\\' || r == ':' {return false}
	}
	return true
}

asset_name :: proc(name, version: string, allocator := context.allocator) -> string {
	return strings.concatenate(
		{filesystem_key(name, context.temp_allocator), "-", filesystem_key(version, context.temp_allocator), ARCHIVE_EXTENSION},
		allocator,
	)
}

@(private)
segment :: proc(b: ^strings.Builder, value: string) {
	for i in 0 ..< len(value) {
		c := value[i]
		if c <= 0x20 || c >= 0x7f || strings.index_byte("\"#<>?`{}/%\\^", c) >= 0 {
			fmt.sbprintf(b, "%%%02X", c)
		} else {
			strings.write_byte(b, c)
		}
	}
}

// The GitHub release URL. The asset key is already encoded and is not encoded
// again. The URL is inert metadata and is never fetched.
release_url :: proc(owner, repo, version, asset: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "https://github.com/")
	segment(&b, owner)
	strings.write_byte(&b, '/')
	segment(&b, repo)
	strings.write_string(&b, "/releases/download/")
	segment(&b, version)
	strings.write_byte(&b, '/')
	strings.write_string(&b, asset)
	return strings.to_string(b)
}
