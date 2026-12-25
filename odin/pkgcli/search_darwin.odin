#+build darwin
// `package search`: offline queries over local indexes and package trees. A hit
// grants no installation, execution or trust authority.
package pkgcli

import "core:fmt"
import "core:strings"
import idx "../pkgindex"
import reg "../pkgregistry"
import view "../pkgview"

@(private)
Shape :: enum u8 {
	Text,
	Text_List,
	Object,
	Any,
	List,
	Plugin_List,
	Checksum,
}

@(private)
Index_Field :: struct {
	name:     string,
	shape:    Shape,
	optional: bool, // null counts as absent
}

// The typed members of one index row. Unknown members are ignored.
@(private)
INDEX_FIELDS := []Index_Field {
	{"archiveURL", .Text, true},
	{"archiveSHA256", .Text, true},
	{"version", .Text, true},
	{"title", .Text, true},
	{"description", .Text, true},
	{"tags", .Text_List, false},
	{"backends", .Text_List, false},
	{"workflow", .Object, true},
	{"workflowIds", .Text_List, false},
	{"requiredEnvironment", .List, false},
	{"dependencies", .List, false},
	{"checksum", .Checksum, true},
	{"checksumAlgorithm", .Text, true},
	{"integrity", .Any, true},
	{"plugins", .Plugin_List, false},
	{"addons", .Plugin_List, false},
}

@(private)
all_text :: proc(v: Value) -> bool {
	if v.kind != .Array {return false}
	for x in v.items {
		if x.kind != .String {return false}
	}
	return true
}

@(private)
optional_strings :: proc(v: Value, keys: []string) -> bool {
	for key in keys {
		x, ok := get(v, key)
		if ok && x.kind != .String && x.kind != .Null {return false}
	}
	return true
}

@(private)
plugin_row :: proc(v: Value) -> (Value, bool) {
	name, has := get(v, "name")
	if v.kind != .Object || !has || name.kind != .String {return {}, false}
	if !optional_strings(v, {"version", "sourcePath", "contentDigest"}) {return {}, false}
	f: Fields
	field(&f, "name", name)
	for key in ([]string{"version", "sourcePath", "contentDigest", "execution"}) {
		if x, ok := get(v, key); ok && x.kind != .Null {field(&f, key, x)}
	}
	if x, ok := get(v, "capabilities"); ok {
		if x.kind != .Array {return {}, false}
		if len(x.items) > 0 {field(&f, "capabilities", x)}
	}
	return ordered(f), true
}

@(private)
shaped :: proc(x: Value, shape: Shape) -> (out: Value, ok: bool) {
	switch shape {
	case .Text: return x, x.kind == .String
	case .Text_List: return x, all_text(x)
	case .Object: return x, x.kind == .Object && optional_strings(x, {"directory"})
	case .Any: return x, true
	case .List: return x, x.kind == .Array
	case .Checksum:
		if x.kind == .String {return x, true}
		algorithm, a := get(x, "algorithm")
		value, b := get(x, "value")
		return x, a && b && algorithm.kind == .String && value.kind == .String
	case .Plugin_List:
		if x.kind != .Array {return {}, false}
		items, failed := make([]Value, len(x.items))
		if failed != nil || len(items) != len(x.items) {return {}, false}
		for item, i in x.items {
			items[i] = plugin_row(item) or_return
		}
		return array(items), true
	}
	return {}, false
}

// Decode one external or generated row into the typed shape with defaults.
@(private)
typed_row :: proc(x: Value) -> (row: Value, ok: bool) {
	if x.kind != .Object {return}
	name, directory := text_of(x, "name"), text_of(x, "directory")
	if !view.valid_package_name(name) || !view.safe_relative(directory, true) {return}
	f: Fields
	field(&f, "name", str(name))
	field(&f, "directory", str(directory))
	kind := str("workflow")
	if k, has := get(x, "kind"); has {
		if k.kind != .String {return}
		switch k.s {
		case "workflow", "plugin", "combined": kind = k
		case "node-addon": kind = str("plugin")
		case: return
		}
	}
	for spec in INDEX_FIELDS {
		if spec.name == "title" {field(&f, "kind", kind)}
		value, has := get(x, spec.name)
		if has && !(spec.optional && value.kind == .Null) {
			field(&f, spec.name, shaped(value, spec.shape) or_return)
		} else if spec.shape == .Text_List || spec.shape == .List || spec.shape == .Plugin_List {
			field(&f, spec.name, array(nil))
		}
	}
	return ordered(f), true
}

// Optional top level members of an index.
@(private)
index_header :: proc(v: Value) -> bool {
	if schema, ok := get(v, "schemaVersion"); ok && schema.kind != .Null {
		if schema.kind != .Int || schema.s[0] == '-' {return false}
	}
	registry, ok := get(v, "registry")
	if !ok || registry.kind == .Null {return true}
	id, has := get(registry, "id")
	return has && id.kind == .String && optional_strings(registry, {"url"})
}

// The last directory name, used when a row lists no workflow ID.
@(private)
inferred_id :: proc(directory: string) -> string {
	rest := directory
	for rest != "" {
		slash := strings.last_index_byte(rest, '/')
		part := rest[slash + 1:]
		rest = rest[:max(slash, 0)]
		if part == "" || part == "." {continue}
		return "" if part == ".." else part
	}
	return ""
}

@(private)
text_list :: proc(v: Value, key: string) -> []string {
	items := list_of(v, key)
	out, failed := make([]string, len(items))
	if failed != nil || len(out) != len(items) {return nil}
	for x, i in items {out[i] = x.s}
	return out
}

@(private)
Hits :: struct {
	rows:    [dynamic]Value,
	matches: [dynamic]idx.Match,
	read:    u64, // aggregate index bytes
	// lifetime: owned by the caller and outlives these hits. nil unless an offer is looked up.
	watch:   ^Offer_Watch,
}

// rows and matches grow together, so every match.ref names its row. false means
// nothing was added for want of memory.
@(private)
add_hit :: proc(h: ^Hits, row: Value, registry, root: string) -> bool {
	typed := row
	ids := text_list(typed, "workflowIds")
	if len(ids) == 0 {
		workflow, _ := get(typed, "workflow")
		if id := inferred_id(text_of(workflow, "directory")); id != "" {
			one, failed := make([]Value, 1)
			if failed != nil || len(one) != 1 {return false}
			one[0] = str(id)
			typed = replace_member(typed, "workflowIds", array(one))
			ids = text_list(typed, "workflowIds")
		}
	}
	terms := make([dynamic]string)
	for key in ([]string{"plugins", "addons"}) {
		for plugin in list_of(typed, key) {
			append(&terms, text_of(plugin, "name"))
			execution, _ := get(plugin, "execution")
			if kind := text_of(execution, "kind"); kind != "" {append(&terms, kind)}
		}
	}
	if _, failed := append(&h.rows, typed); failed != nil {return false}
	_, unmatched := append(
		&h.matches,
		idx.Match {
			name = text_of(typed, "name"),
			directory = text_of(typed, "directory"),
			title = text_of(typed, "title"),
			description = text_of(typed, "description"),
			tags = text_list(typed, "tags"),
			backends = text_list(typed, "backends"),
			workflow_ids = ids,
			terms = terms[:],
			registry = registry,
			root = root,
			ref = len(h.rows) - 1,
		},
	)
	if unmatched != nil {
		pop(&h.rows)
		return false
	}
	return true
}

@(private)
replace_member :: proc(v: Value, key: string, value: Value) -> Value {
	f: Fields
	for k, i in v.keys {field(&f, k, value if k == key else v.items[i])}
	return ordered(f)
}

// Read every usable root of the registries selected under one config root.
@(private)
search_roots :: proc(config_root, home, wanted: string, h: ^Hits, stamp: ^strings.Builder) -> (usable: bool, err: string) {
	all, problem := read_config(config_root, stamp)
	if problem != "" {return false, problem}
	selected, missing := reg.select_rows(all, wanted)
	if missing != "" {return false, missing}
	for r in selected {
		if r.has_local && r.local == "" {return false, "empty registry localPath"}
	}
	visited := make(map[string]bool)
	seen := make(map[string]bool)
	for r in selected {
		candidates := candidate_paths(config_root, home, r)
		for path in candidates {
			if path == "" || path in visited {continue}
			visited[path] = true
			root, found := open_dir(path)
			if found == .Absent {
				fmt.sbprintf(stamp, "absent %q\n", path)
				continue
			}
			if found != .Found {return false, "unsupported registry root"}
			data, meta, result := read_at(root, INDEX_FILE, MANIFEST_LIMIT)
			_, packages := stat_at(root, "packages")
			close_fd(root)
			if result == .Failed {return false, "unsupported registry root"}
			rows: []Value
			if result == .Found {
				h.read += meta.size
				if h.read > AGGREGATE_LIMIT {return false, "registry indexes are too large"}
				fmt.sbprintf(stamp, "index %q %d %d %s\n", path, meta.dev, meta.ino, string(data))
				v, ok := parse_json(data)
				list, has := get(v, "packages")
				if !ok || !has || list.kind != .Array || len(list.items) > INDEX_ROWS || !index_header(v) {
					return false, "invalid registry index"
				}
				typed, failed := make([]Value, len(list.items))
				if failed != nil || len(typed) != len(list.items) {return false, "out of memory"}
				for x, i in list.items {
					row, good := typed_row(x)
					if !good {return false, "invalid registry index record"}
					typed[i] = row
				}
				rows = typed
			} else if packages != .Absent {
				failed: string
				rows, failed = gather_packages(path, {}, stamp)
				if failed != "" {return false, failed}
			} else {
				fmt.sbprintf(stamp, "empty %q\n", path)
				continue
			}
			usable = true
			for row in rows {
				if h.watch != nil {watch_row(h.watch, row, r.id, path)}
				key := strings.concatenate({r.id, "\x00", text_of(row, "name"), "\x00", text_of(row, "directory")})
				if key in seen {continue}
				seen[key] = true
				if len(h.rows) >= INDEX_ROWS {return false, "too many registry rows"}
				if !add_hit(h, row, r.id, path) {return false, "out of memory"}
			}
		}
	}
	return usable, ""
}

@(private)
search_once :: proc(c: Command, cwd, home: string, limit: u64) -> (output, stamp, err: string) {
	evidence := strings.builder_make()
	primary, other := cwd, home
	if c.scope == "user" {primary, other = home, cwd}
	wanted := c.registry if c.has_registry else ""
	filter := idx.Filter{c.operands[0] if len(c.operands) == 1 else "", c.tags, c.backends}
	first: Hits
	usable, problem := search_roots(primary, home, wanted, &first, &evidence)
	if problem != "" {return "", "", problem}
	if !usable {return "", "", "no local registry roots found"}
	selected := idx.select_matches(first.matches[:], filter, limit)
	rows := first.rows
	if c.all {
		second: Hits
		second.read = first.read
		_, failed := search_roots(other, home, wanted, &second, &evidence)
		if failed != "" {return "", "", failed}
		base := len(rows)
		append(&rows, ..second.rows[:])
		// Every shifted ref below needs its row.
		if len(rows) != base + len(second.rows) {return "", "", "out of memory"}
		combined := make([dynamic]idx.Match)
		append(&combined, ..selected)
		for m in idx.select_matches(second.matches[:], {}, max(u64)) {
			shifted := m
			shifted.ref += base
			append(&combined, shifted)
		}
		selected = idx.dedupe_identity(idx.select_matches(combined[:], filter, limit))
	}
	if c.json {
		items, failed := make([]Value, len(selected))
		if failed != nil || len(items) != len(selected) {return "", "", "out of memory"}
		for m, i in selected {items[i] = rows[m.ref]}
		v := object({"packages"}, {array(items)})
		output = strings.concatenate({encode_json(v), "\n"})
	} else {
		output = idx.render_text(selected)
	}
	return output, strings.to_string(evidence), ""
}

@(private)
run_search :: proc(c: Command, cwd, home: string) -> (int, string, string) {
	if len(c.operands) > 1 {return failure("expected at most one query")}
	if view.refresh_refused(c.refresh) {return failure("unsupported package option: --refresh")}
	if c.scope != "project" && c.scope != "user" {return failure("scope must be project or user")}
	limit := max(u64)
	if c.has_limit {
		ok: bool
		limit, ok = parse_limit(c.limit)
		if !ok {return failure("invalid limit")}
	}
	for list in ([][]string{c.operands, c.tags, c.backends}) {
		for value in list {
			if view.unsupported_case(value) {return failure("unsupported filter value")}
		}
	}
	if home == "" {return failure("home directory is unavailable")}

	// Lists and builders lose data silently when an allocation fails, so neither
	// sample is compared or printed once one did.
	backing := context.allocator
	// lifetime: latch and backing outlive both samples; only strings leave.
	latch := Latch{backing = backing}
	context.allocator = latch_allocator(&latch)
	context.temp_allocator = context.allocator
	again, problem: string
	output, first, err := search_once(c, cwd, home, limit)
	if err == "" && !latch.failed {
		interrupt_point("read")
		_, again, problem = search_once(c, cwd, home, limit)
	}
	context.allocator = backing
	context.temp_allocator = backing
	if latch.failed {return failure("out of memory")}
	if err != "" {return failure(err)}
	if problem != "" {return failure(problem)}
	if first != again {return failure("package evidence changed while reading")}
	return 0, output, ""
}
