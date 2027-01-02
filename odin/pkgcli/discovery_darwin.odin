#+build darwin
// Offline registry discovery for list and status filters. Local files only.
package pkgcli

import "core:fmt"
import "core:strings"
import reg "../pkgregistry"
import view "../pkgview"

@(private)
CONFIG_LIMIT :: 1024 * 1024

@(private)
optional_text :: proc(v: Value, key: string) -> (string, bool) {
	x, ok := get(v, key)
	if !ok || x.kind != .String {return "", false}
	return x.s, true
}

// One type checked row. An absent or null branch is the default branch.
@(private)
registry_row :: proc(x: Value) -> (r: reg.Row) {
	r.id, r.url = text_of(x, "id"), text_of(x, "url")
	r.branch = reg.DEFAULT_BRANCH
	if y, ok := get(x, "defaultBranch"); ok && y.kind == .String {r.branch = y.s}
	r.local, r.has_local = optional_text(x, "localPath")
	r.registered, r.has_registered = optional_text(x, "registeredAt")
	r.updated, r.has_updated = optional_text(x, "updatedAt")
	return
}

@(private)
read_config :: proc(config_root: string, stamp: ^strings.Builder) -> ([]reg.Row, string) {
	root, found := open_dir(config_root)
	if found == .Absent {return nil, ""}
	if found != .Found {return nil, "unsafe registry config root"}
	defer close_fd(root)
	for dir in ([]string{".noko/workflow-packages", ".riela/workflow-packages"}) {
		parent, at := open_dir(join(config_root, dir))
		if at == .Absent {
			fmt.sbprintf(stamp, "no %s\n", dir)
			continue
		}
		if at != .Found {return nil, "unsafe registry config"}
		data, meta, result := read_at(parent, "registries.json", CONFIG_LIMIT)
		close_fd(parent)
		if result == .Absent {
			fmt.sbprintf(stamp, "no %s\n", dir)
			continue
		}
		if result != .Found {return nil, "unreadable registry config"}
		fmt.sbprintf(stamp, "%s %d %d %d %d %s\n", dir, meta.dev, meta.ino, meta.mtime, meta.mtime_ns, string(data))
		v, ok := parse_json(data)
		list, has := get(v, "registries")
		if !ok || !has || list.kind != .Array {return nil, "invalid registry config"}
		out := make([dynamic]reg.Row)
		for x in list.items {
			if x.kind != .Object {return nil, "invalid registry config"}
			for key in ([]string{"id", "url", "defaultBranch", "localPath", "registeredAt", "updatedAt"}) {
				if y, present := get(x, key); present && y.kind != .String && y.kind != .Null {return nil, "invalid registry config"}
			}
			append(&out, registry_row(x))
		}
		if problem := reg.problem(out[:]); problem != "" {return nil, problem}
		return out[:], ""
	}
	return nil, ""
}

// The ordered local roots of one selected registry. Empty entries are unused.
@(private)
candidate_paths :: proc(config_root, home: string, r: reg.Row) -> (candidates: [3]string) {
	if r.local != "" {candidates[0] = lexical(config_root, r.local)}
	candidates[1] = strings.concatenate({config_root, "-packages"})
	candidates[2] = lexical(home, strings.concatenate({".noko/registries/", r.id}))
	return
}

@(private)
string_items :: proc(v: Value, key: string) -> ([]string, bool) {
	x, has := get(v, key)
	if !has || x.kind == .Null {return nil, true}
	if x.kind != .Array {return nil, false}
	out := make([]string, len(x.items))
	for item, i in x.items {
		if item.kind != .String {return nil, false}
		out[i] = item.s
	}
	return out, true
}

// Type checks for every known field of the pinned IndexPackage.
@(private)
index_record :: proc(registry: string, x: Value) -> (r: view.Record, ok: bool) {
	if x.kind != .Object {return}
	for key, i in x.keys {
		t := x.items[i].kind
		switch key {
		case "name", "directory", "version", "description", "title", "license", "homepage", "repository", "kind", "checksum", "checksumAlgorithm", "updatedAt":
			if t != .String && t != .Null {return}
		case "tags", "backends", "authors", "examples":
			if _, good := string_items(x, key); !good {return}
		}
	}
	name, directory := text_of(x, "name"), text_of(x, "directory")
	if !view.valid_package_name(name) || !view.safe_relative(directory, true) {return}
	tags := string_items(x, "tags") or_return
	backends := string_items(x, "backends") or_return
	return view.Record{registry, name, directory, tags, backends}, true
}

@(private)
discover :: proc(config_root, home, wanted: string, records: ^[dynamic]view.Record, stamp: ^strings.Builder, refreshed: ^Refresh = nil) -> string {
	all, err := read_config(config_root, stamp)
	if err != "" {return err}
	selected, problem := reg.select_rows(all, wanted)
	if problem != "" {return problem}
	visited := make(map[string]bool)
	for r in selected {
		candidates := candidate_paths(config_root, home, r)
		for path in candidates {
			if path == "" || path in visited {continue}
			visited[path] = true
			root, found := open_dir(path)
			check_cache := refreshed != nil && path == candidates[2]
			if found == .Absent {
				if check_cache {return "registry evidence changed while reading"}
				fmt.sbprintf(stamp, "absent %q\n", path)
				continue
			}
			if found != .Found {return "unsupported registry root"}
			data, meta, result := read_at(root, "registry-index.json", MANIFEST_LIMIT)
			_, packages := stat_at(root, "packages")
			cache_matches := !check_cache || sample_refresh_cache(refreshed, root, meta, data, result)
			close_fd(root)
			if !cache_matches {return "registry evidence changed while reading"}
			if result == .Failed {return "unsupported registry root"}
			if result == .Absent {
				if packages != .Absent {return "unsupported registry root: packages without registry-index.json"}
				fmt.sbprintf(stamp, "empty %q\n", path)
				continue
			}
			fmt.sbprintf(stamp, "index %q %d %d %s\n", path, meta.dev, meta.ino, string(data))
			v, ok := parse_json(data)
			list, has := get(v, "packages")
			if !ok || !has || list.kind != .Array || len(list.items) > 100_000 {return "invalid registry index"}
			for x in list.items {
				record, good := index_record(r.id, x)
				if !good {return "invalid registry index record"}
				if len(records) >= 100_000 {return "invalid registry index"}
				append(records, record)
			}
		}
	}
	return ""
}
