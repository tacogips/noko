#+build darwin
// Configured local package registries. No transport, fetch or cache write.
package nodecataloglocal

import nc ".."
import "core:strings"
import "core:mem/virtual"
import "core:sys/posix"

INDEX_NAME :: "registry-index.json"

@(private)
Registry :: struct {
	id, local_path: string,
}

@(private)
token :: proc(s: string, limit: int) -> bool {
	if len(s) == 0 || len(s) > limit {
		return false
	}
	for i in 0 ..< len(s) {
		switch s[i] {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9':
		case '.', '_', '-':
			if i == 0 {
				return false
			}
		case:
			return false
		}
	}
	return true
}

@(private)
github_url :: proc(url: string) -> bool {
	if !strings.has_prefix(url, "https://github.com/") {
		return false
	}
	path := strings.trim_right(url[len("https://github.com/"):], "/")
	slash := strings.index_byte(path, '/')
	if slash < 0 {
		return false
	}
	repo := strings.trim_suffix(path[slash + 1:], ".git")
	return token(path[:slash], 39) && token(repo, 100)
}

@(private)
branch_name :: proc(branch: string) -> bool {
	if len(branch) > 255 {
		return false
	}
	rest := branch
	for {
		slash := strings.index_byte(rest, '/')
		if slash < 0 {
			return token(rest, 120)
		}
		if !token(rest[:slash], 120) {
			return false
		}
		rest = rest[slash + 1:]
	}
}

// Current config first. The legacy file is read only when it is absent.
@(private)
read_config :: proc(cwd: posix.FD, total: ^int) -> (doc: Value, present: bool, err: nc.Error) {
	for owner in ([]string{".noko", ".riela"}) {
		dir, found := open_chain(cwd, {owner, "workflow-packages"}) or_return
		if !found {
			continue
		}
		defer posix.close(dir)
		value, has := load_document(dir, "registries.json", total, .Invalid_Registry_Config) or_return
		if has {
			return value, true, .None
		}
	}
	return {}, false, .None
}

// The whole array is validated before one ID is selected.
@(private)
select_registry :: proc(doc: Value, wanted: string) -> (selected: Registry, err: nc.Error) {
	list, ok := member(doc, "registries")
	if !ok || list.kind != .Array {
		return {}, .Invalid_Registry_Config
	}
	seen := make(map[string]bool)
	found := false
	for entry in list.items {
		id, has_id := member(entry, "id")
		url, has_url := member(entry, "url")
		if !has_id || id.kind != .String || !token(id.text, 80) || id.text in seen ||
		   !has_url || url.kind != .String || !github_url(url.text) {
			return {}, .Invalid_Registry_Config
		}
		if _, insert_error := map_insert(&seen, id.text, true); insert_error != nil {
			return {}, .Out_Of_Memory
		}
		if branch, present := member(entry, "defaultBranch"); present {
			if branch.kind != .String || !branch_name(branch.text) {
				return {}, .Invalid_Registry_Config
			}
		}
		for key in ([]string{"registeredAt", "updatedAt"}) {
			if stamp, present := member(entry, key); present && stamp.kind != .String && stamp.kind != .Null {
				return {}, .Invalid_Registry_Config
			}
		}
		local := ""
		if path, present := member(entry, "localPath"); present && path.kind != .Null {
			if path.kind != .String || path.text == "" || strings.index_byte(path.text, 0) >= 0 {
				return {}, .Invalid_Registry_Config
			}
			local = path.text
		}
		if id.text == wanted {
			selected, found = {id.text, local}, true
		}
	}
	if !found {
		return {}, .Unknown_Registry
	}
	return selected, .None
}

// The final component of a workflow directory, or "".
@(private)
base_name :: proc(path: string) -> string {
	trimmed := strings.trim_right(path, "/")
	name := trimmed[strings.last_index_byte(trimmed, '/') + 1:]
	if name == "." || name == ".." {
		return ""
	}
	return name
}

@(private)
add_index :: proc(c: ^nc.Collector, registry: string, doc: Value) -> nc.Error {
	packages, ok := member(doc, "packages")
	if !ok || packages.kind != .Array {
		return .Invalid_Registry_Index
	}
	for entry in packages.items {
		name, has_name := member(entry, "name")
		directory, has_directory := member(entry, "directory")
		if !has_name || name.kind != .String || name.text == "" ||
		   !has_directory || directory.kind != .String || directory.text == "" {
			return .Invalid_Registry_Index
		}
		ids, ids_error := make([dynamic]string)
		if ids_error != nil {
			return .Out_Of_Memory
		}
		if list, present := member(entry, "workflowIds"); present {
			if list.kind != .Array {
				return .Invalid_Registry_Index
			}
			for id in list.items {
				if id.kind != .String || !nc.valid_id(id.text) {
					return .Invalid_Registry_Index
				}
				if _, append_error := append(&ids, id.text); append_error != nil {
					return .Out_Of_Memory
				}
			}
		}
		if workflow, present := member(entry, "workflow"); present && workflow.kind != .Null {
			if workflow.kind != .Object {
				return .Invalid_Registry_Index
			}
			if path, has_path := member(workflow, "directory"); has_path && path.kind != .Null {
				if path.kind != .String {
					return .Invalid_Registry_Index
				}
				if inferred := base_name(path.text); len(ids) == 0 && inferred != "" {
					if !nc.valid_id(inferred) {
						return .Invalid_Registry_Index
					}
					if _, append_error := append(&ids, inferred); append_error != nil {
						return .Out_Of_Memory
					}
				}
			}
		}
		if !nc.add_package(c, registry, name.text, directory.text, ids[:]) {
			return c.error
		}
	}
	return .None
}

@(private)
load_registry :: proc(c: ^nc.Collector, wanted: string, roots: Roots, total: ^int, cache := Cache_Binding{}) -> nc.Error {
	if !strings.has_prefix(roots.cwd, "/") {
		return .Io
	}
	cwd, present := open_root(roots.cwd, true) or_return
	if !present {
		return .Io
	}
	defer posix.close(cwd)
	doc, has_config := read_config(cwd, total) or_return
	if !has_config {
		return .Unknown_Registry
	}
	registry := select_registry(doc, wanted) or_return
	if !strings.has_prefix(roots.home, "/") {
		return .Home_Unavailable
	}
	// Local path, sibling checkout, home cache, in that order.
	candidates: [3]string
	count := 0
	if local := registry.local_path; local != "" {
		if !strings.has_prefix(local, "/") {
			joined, join_error := strings.concatenate({roots.cwd, "/", local})
			if join_error != nil {
				return .Out_Of_Memory
			}
			local = joined
		}
		candidates[count] = local
		count += 1
	}
	sibling, sibling_error := strings.concatenate({strings.trim_right(roots.cwd, "/"), "-packages"})
	cached, cached_error := strings.concatenate({roots.home, "/.noko/registries/", registry.id})
	if sibling_error != nil || cached_error != nil {
		return .Out_Of_Memory
	}
	candidates[count], candidates[count + 1] = sibling, cached
	count += 2
	visited: [len(candidates)]posix.stat_t
	seen := 0
	sources := 0
	candidate_loop: for path in candidates[:count] {
		dir, found := open_root(path, false) or_return
		check_cache := cache.matches != nil && path == cached
		if !found {
			if check_cache {return .Io}
			continue
		}
		defer posix.close(dir)
		identity: posix.stat_t
		if posix.fstat(dir, &identity) != .OK {
			return .Io
		}
		if cache.matches != nil && cache.matches_directory != nil && cache.matches_directory(cache.ctx, identity) {
			check_cache = true
		}
		for earlier in visited[:seen] {
			if earlier.st_dev == identity.st_dev && earlier.st_ino == identity.st_ino {
				continue candidate_loop
			}
		}
		visited[seen] = identity
		seen += 1
		regular, has_index := stat_name_mode(dir, INDEX_NAME) or_return
		if has_index {
			if !regular {
				return .Invalid_Registry_Index
			}
			file: posix.stat_t
			bytes, has := read_file(dir, INDEX_NAME, total, identity = &file) or_return
			if !has || (check_cache && !cache.matches(cache.ctx, identity, file, bytes)) {
				return .Io
			}
			index := decode_document(bytes, .Invalid_Registry_Index) or_return
			add_index(c, registry.id, index) or_return
			sources += 1
			continue
		}
		if check_cache {return .Io}
		st, has_packages := stat_name(dir, "packages") or_return
		if has_packages {
			if !posix.S_ISDIR(st.st_mode) {
				return .Invalid_Registry_Index
			}
			load_unpacked(c, registry.id, dir, total) or_return
			sources += 1
		}
	}
	if sources == 0 {
		return .Registry_Unavailable
	}
	return .None
}

// Validate the same project configuration that load_registry will consume.
preflight_registry :: proc(roots: Roots, id: string) -> nc.Error {
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {return .Out_Of_Memory}
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	context.temp_allocator = context.allocator
	cwd, present, err := open_root(roots.cwd, true)
	if err != .None {return err}
	if !present {return .Io}
	defer posix.close(cwd)
	total := 0
	doc, configured, problem := read_config(cwd, &total)
	if problem != .None {return problem}
	if !configured {return .Unknown_Registry}
	_, selection := select_registry(doc, id)
	return selection
}

// Decode the fetched index with the ordinary node collector, prior to any
// cache publication. The caller owns the temporary allocation arena.
preflight_index :: proc(id: string, bytes: []byte) -> nc.Error {
	if len(bytes) > MAX_FILE_BYTES {return .Limit}
	doc, err := parse_json(string(bytes))
	switch err {
	case .Invalid: return .Invalid_Registry_Index
	case .Limit: return .Limit
	case .None:
	}
	collector: nc.Collector
	defer nc.destroy(&collector)
	if !nc.begin(&collector, {action = .List, registry = id, has_registry = true}) {
		return collector.error
	}
	return add_index(&collector, id, doc)
}
