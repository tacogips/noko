#+build darwin
// JSON of pkgcli and pkgstore to rows, the merge of installed and offered, and
// the text of an install. No IO.
package flows_screen

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"

@(private)
MAX_JSON :: 16 * 1024 * 1024
@(private)
MAX_ROWS_PER_LISTING :: MAX_PACKAGES + 1

// One row of one listing. All strings live in the arena of its bundle.
@(private)
Listed :: struct {
	name, directory, kind, version:           string,
	title, description, workflows, tags, needs: string,
}

// Cuts at a character boundary.
@(private)
cut :: proc(text: string, limit: int) -> string {
	if len(text) <= limit {return text}
	end := limit
	for end > 0 && !utf8.rune_start(text[end]) {end -= 1}
	return text[:end]
}

@(private)
keep :: proc(text: string, a: mem.Allocator) -> (string, bool) {
	out, err := strings.clone(text, a)
	return out, err == nil
}

// The string member, "" when it is absent or null. False for another type.
@(private)
text_of :: proc(row: json.Object, key: string, limit: int, a: mem.Allocator) -> (string, bool) {
	value, has := row[key]
	if !has {return "", true}
	#partial switch v in value {
	case json.Null: return "", true
	case json.String: return keep(cut(string(v), limit), a)
	}
	return "", false
}

// The string list joined with ", " and cut. False for another type.
@(private)
joined_of :: proc(row: json.Object, key: string, a, scratch: mem.Allocator) -> (string, bool) {
	value, has := row[key]
	if !has {return "", true}
	if _, none := value.(json.Null); none {return "", true}
	list, is_list := value.(json.Array)
	if !is_list {return "", false}
	b, err := strings.builder_make(0, 64, scratch)
	if err != nil {return "", false}
	for item, i in list {
		s, is_text := item.(json.String)
		if !is_text {return "", false}
		if strings.builder_len(b) > MAX_JOINED {continue}
		if i > 0 {strings.write_string(&b, ", ")}
		strings.write_string(&b, string(s))
	}
	return keep(cut(strings.to_string(b), MAX_JOINED), a)
}

@(private)
by_name :: proc(a, b: Listed) -> bool {
	return a.name < b.name
}

// Rows sorted by name, at most MAX_ROWS_PER_LISTING. Parsed values live in
// scratch; every kept string is cloned into a. False: the listing cannot be
// read.
@(private)
parse_listing :: proc(text: string, listing: Listing, a, scratch: mem.Allocator) -> (rows: []Listed, ok: bool) {
	if len(text) > MAX_JSON {return nil, false}
	parsed, err := json.parse(transmute([]u8)text, .JSON, true, scratch)
	if err != nil {return nil, false}
	root, is_object := parsed.(json.Object)
	if !is_object {return nil, false}
	list, is_list := root["packages"].(json.Array)
	if !is_list {return nil, false}
	out, aerr := make([dynamic]Listed, 0, min(len(list), MAX_ROWS_PER_LISTING), a)
	if aerr != nil {return nil, false}
	for item in list {
		row, good := item.(json.Object)
		if !good {return nil, false}
		name, is_text := row["name"].(json.String)
		if !is_text || name == "" {return nil, false}
		r: Listed
		kept: bool
		r.name, kept = keep(string(name), a)
		if !kept {return nil, false}
		r.version = text_of(row, "version", MAX_JOINED, a) or_return
		if listing == .Installed {
			r.needs = joined_of(row, "dependencies", a, scratch) or_return
		} else {
			r.directory = text_of(row, "directory", max(int), a) or_return
			r.kind = text_of(row, "kind", MAX_JOINED, a) or_return
			r.title = text_of(row, "title", MAX_JOINED, a) or_return
			r.description = text_of(row, "description", MAX_JOINED, a) or_return
			r.workflows = joined_of(row, "workflowIds", a, scratch) or_return
			r.tags = joined_of(row, "tags", a, scratch) or_return
		}
		if _, e := append(&out, r); e != nil {return nil, false}
	}
	slice.stable_sort_by(out[:], by_name)
	n := min(len(out), MAX_ROWS_PER_LISTING)
	// safety: the rows live in the arena of the bundle and are never deleted.
	return out[:n], true
}

// Merges the two listings, each sorted by name. Strings are cloned into a. key
// is left 0 for the caller to set. False: no memory.
@(private)
merge_listings :: proc(installed, offered: []Listed, a: mem.Allocator) -> (out: []Package, more: bool, ok: bool) {
	rows, err := make([dynamic]Package, 0, min(len(installed) + len(offered), MAX_PACKAGES), a)
	if err != nil {return nil, false, false}
	i, j := 0, 0
	for i < len(installed) || j < len(offered) {
		name: string
		if j >= len(offered) || (i < len(installed) && installed[i].name <= offered[j].name) {
			name = installed[i].name
		} else {
			name = offered[j].name
		}
		has_installed := i < len(installed) && installed[i].name == name
		offers := 0
		for j + offers < len(offered) && offered[j + offers].name == name {offers += 1}
		if len(rows) >= MAX_PACKAGES {
			more = true
			break
		}
		p: Package
		kept: bool
		p.name, kept = keep(name, a)
		if !kept {return nil, false, false}
		p.offers = offers
		if offers > 0 {
			first := offered[j]
			p.offered = keep(first.version, a) or_return
			p.title = keep(first.title, a) or_return
			p.description = keep(first.description, a) or_return
			p.directory = keep(first.directory, a) or_return
			p.kind = keep(first.kind, a) or_return
			p.workflows = keep(first.workflows, a) or_return
			p.tags = keep(first.tags, a) or_return
		}
		if has_installed {
			p.installed = keep(installed[i].version, a) or_return
			p.needs = keep(installed[i].needs, a) or_return
			p.state = .Other_Version if offers == 1 && p.offered != "" && p.offered != p.installed else .Installed
		} else if offers > 1 {
			p.state = .Ambiguous
		} else {
			p.state = .Offered if p.kind == "workflow" else .Unsupported
		}
		if _, e := append(&rows, p); e != nil {return nil, false, false}
		if has_installed {
			// A name listed twice as installed would be one row.
			for i < len(installed) && installed[i].name == name {i += 1}
		}
		j += offers
	}
	if len(offered) >= MAX_ROWS_PER_LISTING {more = true}
	// safety: allocated in the arena of the bundle, which is destroyed as a whole.
	return rows[:], more, true
}

// "Installed NAME VERSION.", with the number of packages it needed and the
// warning after it. fallback is the offered version, for a report without one.
@(private)
install_text :: proc(out: []u8, name, fallback, report, warning: string, scratch: mem.Allocator) -> string {
	version := fallback
	others := 0
	parsed, err := json.parse(transmute([]u8)report, .JSON, true, scratch)
	if err == nil {
		if root, is_object := parsed.(json.Object); is_object {
			if list, is_list := root["packages"].(json.Array); is_list {
				for item in list {
					row, good := item.(json.Object)
					if !good {continue}
					n, is_text := row["name"].(json.String)
					if !is_text || string(n) != name {
						others += 1
						continue
					}
					if v, has := row["version"].(json.String); has {version = string(v)}
				}
			}
		}
	}
	text: string
	if others == 0 {
		text = fmt.bprintf(out, "Installed %s %s.", name, version)
	} else {
		text = fmt.bprintf(out, "Installed %s %s and %d %s it needs.", name, version, others, "package" if others == 1 else "packages")
	}
	if warning == "" {return text}
	n := len(text)
	n += copy(out[n:], " ")
	n += copy(out[n:], cut(warning, len(out) - n))
	return string(out[:n])
}
