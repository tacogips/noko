// Package pkgregistry owns the pure rules of registry configuration rows:
// admission, selection and filtering. A URL is inert metadata.
package pkgregistry

import "core:strings"
import view "../pkgview"

DEFAULT_BRANCH :: "main"
@(private = "file")
OUT_OF_MEMORY :: "out of memory"
@(private = "file")
NOT_FOUND :: "package registry not found"

// Optional members are absent when their `has_` flag is false.
Row :: struct {
	id, url, branch:                      string,
	local, registered, updated:           string,
	has_local, has_registered, has_updated: bool,
}

github_parts :: proc(url: string) -> (owner, repo: string, ok: bool) {
	rest := strings.trim_prefix(url, "https://github.com/")
	if len(rest) == len(url) {return}
	rest = strings.trim_suffix(rest, "/")
	rest = strings.trim_suffix(rest, ".git")
	slash := strings.index_byte(rest, '/')
	if slash <= 0 || slash == len(rest) - 1 || strings.count(rest, "/") != 1 {return}
	for i in 0 ..< len(rest) {
		c := rest[i]
		if c <= 0x20 || c >= 0x7f || c == '?' || c == '#' || c == '\\' {return}
	}
	owner, repo = rest[:slash], rest[slash + 1:]
	if owner == "." || owner == ".." || repo == "." || repo == ".." {return "", "", false}
	return owner, repo, true
}

valid_branch :: proc(branch: string) -> bool {
	if branch == "" || len(branch) > 255 {return false}
	rest := branch
	for {
		slash := strings.index_byte(rest, '/')
		part := rest if slash < 0 else rest[:slash]
		if part == "" || part[0] == '.' || part[0] == '-' || strings.has_suffix(part, ".lock") || strings.has_suffix(part, ".") {return false}
		if strings.contains(part, "..") || strings.contains(part, "@{") {return false}
		for i in 0 ..< len(part) {
			c := part[i]
			if c <= 0x20 || c == 0x7f || strings.index_byte("~^:?*[\\", c) >= 0 {return false}
		}
		if slash < 0 {return true}
		rest = rest[slash + 1:]
	}
}

// Every row is checked, whatever a later filter selects. "" means admitted.
problem :: proc(rows: []Row) -> string {
	for row, i in rows {
		if !view.valid_registry_id(row.id) {return "invalid registry ID"}
		for prior in rows[:i] {
			if prior.id == row.id {return "duplicate registry ID"}
		}
		if _, _, good := github_parts(row.url); !good {return "invalid registry URL"}
		if !valid_branch(row.branch) {return "invalid registry branch"}
	}
	return ""
}

// The intersection of the exact ID and exact URL filters, in config order.
filter :: proc(rows: []Row, id: string, has_id: bool, url: string, has_url: bool, allocator := context.allocator) -> []Row {
	out := make([dynamic]Row, allocator)
	for row in rows {
		if has_id && row.id != id {continue}
		if has_url && row.url != url {continue}
		append(&out, row)
	}
	return out[:]
}

// Choose by exact ID, then by GitHub repository. An unknown repository URL
// selects one unregistered row. Generated strings use the given allocator. A
// refused allocation selects nothing and leaves a literal message, because ""
// means success.
select_rows :: proc(all: []Row, wanted: string, allocator := context.allocator) -> (selected: []Row, err: string) {
	if wanted == "" {return all, ""}
	for r, i in all {
		if r.id == wanted {return all[i:i + 1], ""}
	}
	owner, repo, url := github_parts(wanted)
	if url {
		for r, i in all {
			o, p, _ := github_parts(r.url)
			if view.equal_lower(o, owner) && view.equal_lower(p, repo) {return all[i:i + 1], ""}
		}
		one, one_error := make([]Row, 1, allocator)
		if one_error != nil || len(one) != 1 {return nil, OUT_OF_MEMORY}
		id, id_error := strings.concatenate({"github-", owner, "-", repo}, allocator)
		if id_error != nil {
			delete(one, allocator)
			return nil, OUT_OF_MEMORY
		}
		one[0] = Row{id = id, url = wanted, branch = DEFAULT_BRANCH}
		return one, ""
	}
	message, message_error := strings.concatenate({"package registry not found: ", wanted}, allocator)
	if message_error != nil {return nil, NOT_FOUND}
	return nil, message
}
