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

import pkgcli "../../pkgcli"

@(private)
MAX_JSON :: 16 * 1024 * 1024
@(private)
MAX_ROWS_PER_LISTING :: MAX_PACKAGES + 1

// One row of one listing. All strings live in the arena of its bundle.
@(private)
Listed :: struct {
	name, directory, kind, version:           string,
	title, description, workflows, tags, needs: string,
	// The source of an offered row, when exactly one offer is that row.
	registry, root:                             string,
	typed:                                      bool,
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

// The string member, borrowed from row, "" when it is absent or null. False for
// another type.
@(private = "file")
borrowed :: proc(row: json.Object, key: string) -> (string, bool) {
	value, has := row[key]
	if !has {return "", true}
	#partial switch v in value {
	case json.Null: return "", true
	case json.String: return string(v), true
	}
	return "", false
}

// The string list member, borrowed from row, empty when it is absent or null.
// False when it is something else or holds something else.
@(private = "file")
text_list :: proc(row: json.Object, key: string) -> (json.Array, bool) {
	value, has := row[key]
	if !has {return nil, true}
	if _, none := value.(json.Null); none {return nil, true}
	list, is_list := value.(json.Array)
	if !is_list {return nil, false}
	for item in list {
		if _, is_text := item.(json.String); !is_text {return nil, false}
	}
	return list, true
}

// The string member, kept in a.
@(private)
text_of :: proc(row: json.Object, key: string, limit: int, a: mem.Allocator) -> (string, bool) {
	text, ok := borrowed(row, key)
	if !ok {return "", false}
	return keep(cut(text, limit), a)
}

// Room for a joined list and the character that the cut falls into.
@(private = "file")
Joined :: [MAX_JOINED + utf8.UTF_MAX]u8

// A list of strings joined with ", " and cut to MAX_JOINED bytes, in out.
@(private = "file")
joined_in :: proc(out: ^Joined, list: json.Array) -> string {
	n := 0
	for item, i in list {
		if i > 0 {n += copy(out[n:], ", ")}
		n += copy(out[n:], string(item.(json.String)))
	}
	return cut(string(out[:n]), MAX_JOINED)
}

// The joined list, kept in a: the only allocation. Every item is checked, also
// those past the cut. False for another type or no memory.
@(private)
joined_of :: proc(row: json.Object, key: string, a: mem.Allocator) -> (string, bool) {
	list, ok := text_list(row, key)
	if !ok {return "", false}
	joined: Joined
	return keep(joined_in(&joined, list), a)
}

// The texts of an offered row that the pane shows, as parse_listing keeps them.
@(private)
Displayed :: struct {
	title, description, workflows, tags: string,
}

// The rows of a listing, parsed into scratch. False when it cannot be read.
@(private = "file")
listing_rows :: proc(text: string, scratch: mem.Allocator) -> (json.Array, bool) {
	if len(text) > MAX_JSON {return nil, false}
	parsed, err := json.parse(transmute([]u8)text, .JSON, true, scratch)
	if err != nil {return nil, false}
	root, is_object := parsed.(json.Object)
	if !is_object {return nil, false}
	return root["packages"].(json.Array)
}

// One row and its name, which is not empty.
@(private = "file")
named_row :: proc(item: json.Value) -> (row: json.Object, name: string, ok: bool) {
	object, is_object := item.(json.Object)
	if !is_object {return}
	text, is_text := object["name"].(json.String)
	if !is_text || text == "" {return}
	return object, string(text), true
}

// Whether a fresh offered listing still offers what a row showed: exactly one
// hit of the name, a workflow of that version and directory with the same
// displayed texts. Every row is
// checked as parse_listing checks it, in one pass over the parsed values, and
// nothing is kept, joined or sorted. A listing as long as the search limit
// omits its last name (parse_listing): a name then counts only when it and the
// names before it fill less than the limit. ok false: it cannot be read.
@(private)
still_offered :: proc(text, name, version, directory: string, shown: Displayed, scratch: mem.Allocator) -> (same: bool, ok: bool) {
	list := listing_rows(text, scratch) or_return
	hits, up_to_name := 0, 0
	match := false
	for item in list {
		row, found := named_row(item) or_return
		its_version := borrowed(row, "version") or_return
		its_directory := borrowed(row, "directory") or_return
		kind := borrowed(row, "kind") or_return
		title := borrowed(row, "title") or_return
		description := borrowed(row, "description") or_return
		workflows := text_list(row, "workflowIds") or_return
		tags := text_list(row, "tags") or_return
		if found <= name {up_to_name += 1}
		if found != name {continue}
		hits += 1
		joined_workflows, joined_tags: Joined
		match =
			kind == "workflow" && its_version == version && its_directory == directory &&
			cut(title, MAX_JOINED) == shown.title && cut(description, MAX_JOINED) == shown.description &&
			joined_in(&joined_workflows, workflows) == shown.workflows && joined_in(&joined_tags, tags) == shown.tags
	}
	complete := len(list) < MAX_ROWS_PER_LISTING || up_to_name < MAX_ROWS_PER_LISTING
	return hits == 1 && match && complete, true
}

@(private)
by_name :: proc(a, b: Listed) -> bool {
	return a.name < b.name
}

// Rows sorted by name, at most MAX_ROWS_PER_LISTING. Parsed values live in
// scratch; every kept string is cloned into a. Version, kind and directory
// identify an offer and are never cut. A search that returned as many hits as
// it was asked for may have dropped hits of its last name, so an offered listing
// then omits that name and sets cut_off. ok false: the listing cannot be read.
@(private)
parse_listing :: proc(text: string, listing: Listing, a, scratch: mem.Allocator) -> (rows: []Listed, cut_off, ok: bool) {
	list := listing_rows(text, scratch) or_return
	out, aerr := make([dynamic]Listed, 0, min(len(list), MAX_ROWS_PER_LISTING), a)
	if aerr != nil {return}
	for item in list {
		row, name := named_row(item) or_return
		r: Listed
		kept: bool
		r.name, kept = keep(name, a)
		if !kept {return}
		r.version = text_of(row, "version", max(int), a) or_return
		if listing == .Installed {
			r.needs = joined_of(row, "dependencies", a) or_return
		} else {
			r.directory = text_of(row, "directory", max(int), a) or_return
			r.kind = text_of(row, "kind", max(int), a) or_return
			r.title = text_of(row, "title", MAX_JOINED, a) or_return
			r.description = text_of(row, "description", MAX_JOINED, a) or_return
			r.workflows = joined_of(row, "workflowIds", a) or_return
			r.tags = joined_of(row, "tags", a) or_return
		}
		if _, e := append(&out, r); e != nil {return}
	}
	slice.stable_sort_by(out[:], by_name)
	n := min(len(out), MAX_ROWS_PER_LISTING)
	if listing == .Offered && len(list) >= MAX_ROWS_PER_LISTING {
		cut_off = true
		last := out[n - 1].name
		for n > 0 && out[n - 1].name == last {n -= 1}
	}
	// safety: the rows live in the arena of the bundle and are never deleted.
	return out[:n], cut_off, true
}

@(private = "file")
offer_by_name :: proc(a, b: pkgcli.Offer) -> bool {
	return a.name < b.name
}

// A listed row takes the source of the one offer with its name, version,
// directory and kind, compared in full. rows is sorted by name; offers is sorted
// here and both are walked once. The kept texts are cloned into a. False: no
// memory.
@(private)
join_offers :: proc(rows: []Listed, offers: []pkgcli.Offer, a: mem.Allocator) -> bool {
	slice.sort_by(offers, offer_by_name)
	j := 0
	for &row in rows {
		for j < len(offers) && offers[j].name < row.name {j += 1}
		at, matches := 0, 0
		for k := j; k < len(offers) && offers[k].name == row.name; k += 1 {
			o := &offers[k]
			if o.version != row.version || o.directory != row.directory || o.kind != row.kind {continue}
			at, matches = k, matches + 1
		}
		if matches != 1 {continue}
		row.registry = keep(offers[at].registry, a) or_return
		row.root = keep(offers[at].root, a) or_return
		row.typed = true
	}
	return true
}

// False when the tree found for the package that was asked for has another
// version than the offer. Other packages, its dependencies, have their own
// versions, and an offer without a version accepts any.
@(private)
offer_matches :: proc(name, version, found_name, found_version: string) -> bool {
	return found_name != name || version == "" || found_version == version
}

// Merges the two listings, each sorted by name. Strings are cloned into a. key
// and offer are left 0 for the caller to set. cut_off: offered misses hits.
// False: no memory.
@(private)
merge_listings :: proc(installed, offered: []Listed, cut_off: bool, a: mem.Allocator) -> (out: []Package, more: bool, ok: bool) {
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
			p.registry = keep(first.registry, a) or_return
			p.root = keep(first.root, a) or_return
			p.typed = first.typed
		}
		if has_installed {
			p.installed = keep(installed[i].version, a) or_return
			p.needs = keep(installed[i].needs, a) or_return
			p.state = .Other_Version if offers == 1 && p.offered != "" && p.offered != p.installed else .Installed
		} else if offers > 1 {
			p.state = .Ambiguous
		} else if p.kind != "workflow" {
			p.state = .Unsupported
		} else {
			// A row whose source is not one identity cannot be installed.
			p.state = .Offered if p.typed else .Ambiguous
		}
		if _, e := append(&rows, p); e != nil {return nil, false, false}
		if has_installed {
			// A name listed twice as installed would be one row.
			for i < len(installed) && installed[i].name == name {i += 1}
		}
		j += offers
	}
	if cut_off {more = true}
	// safety: allocated in the arena of the bundle, which is destroyed as a whole.
	return rows[:], more, true
}

// "Installed NAME VERSION.", with the number of packages it needed and the
// warning after it; "Installed." and the warning when that does not fit in
// out. fallback is the offered version, for a report without one.
@(private)
install_text :: proc(out: []u8, name, fallback, report, warning: string, scratch: mem.Allocator) -> (text: string, warning_at: int) {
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
	count: [64]u8
	needs := "."
	if others != 0 {needs = fmt.bprintf(count[:], " and %d %s it needs.", others, "package" if others == 1 else "packages")}
	space := " " if warning != "" else ""
	parts := [?]string{"Installed ", name, " ", version, needs, space, warning}
	total := 0
	for part in parts {total += len(part)}
	// A sentence that does not fit is not cut: that would lose the warning,
	// which is the news, or end inside a version. The pane names the package.
	warned := 6 // the part that is the warning
	if total > len(out) {parts, warned = {"Installed.", space, warning, "", "", "", ""}, 2}
	n := 0
	for part, i in parts {
		if i == warned && warning != "" {warning_at = n}
		n += copy(out[n:], cut(part, len(out) - n))
	}
	return string(out[:n]), warning_at
}
