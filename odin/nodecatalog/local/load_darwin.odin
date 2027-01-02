#+build darwin
// Offline sources of `noko node list|search` under explicit roots. Reads only.
package nodecataloglocal

import nc ".."
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:sys/posix"

MAX_NODES :: 1024

// Absolute working directory and HOME. HOME may be empty when no selected
// source needs it.
Roots :: struct {
	cwd, home: string,
}

// Tests put an allocator of their own in front of the request arena. The zero
// value, as in production, uses the arena itself.
@(private)
Front :: struct {
	ctx:  rawptr, // lifetime: the test's, for the whole call
	wrap: proc(ctx: rawptr, arena: mem.Allocator) -> mem.Allocator,
}

// A granted caller may bind the cache sample without providing a transport.
Cache_Binding :: struct {
	ctx: rawptr,
	matches_directory: proc(ctx: rawptr, directory: posix.stat_t) -> bool,
	matches: proc(ctx: rawptr, directory, file: posix.stat_t, data: string) -> bool,
}

// Resolve every selected source. The collector ends Complete or Failed and a
// failed collector holds no rows. The caller releases it with nc.destroy.
load :: proc(c: ^nc.Collector, request: nc.Request, roots: Roots, allocator := context.allocator, cache := Cache_Binding{}) -> bool {
	return load_through(c, request, roots, allocator, {}, cache)
}

@(private)
load_through :: proc(c: ^nc.Collector, request: nc.Request, roots: Roots, allocator: mem.Allocator, front: Front, cache := Cache_Binding{}) -> bool {
	if !nc.begin(c, request, allocator) {
		return false
	}
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {
		return nc.fail(c, .Out_Of_Memory)
	}
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	// Set at this level: a context set in an inner block ends with that block.
	context.allocator = front.wrap(front.ctx, context.allocator) if front.wrap != nil else context.allocator
	context.temp_allocator = context.allocator
	if !nc.add_builtins(c) {
		return false
	}
	total := 0
	for side in nc.Side {
		if !nc.selects(request.scope, side) {
			continue
		}
		base := side == .User ? roots.home : roots.cwd
		if !strings.has_prefix(base, "/") {
			return nc.fail(c, side == .User ? nc.Error.Home_Unavailable : nc.Error.Io)
		}
		if err := load_side(c, side, base, &total); err != .None {
			return nc.fail(c, err)
		}
	}
	if request.has_registry {
		if err := load_registry(c, request.registry, roots, &total, cache); err != .None {
			return nc.fail(c, err)
		}
	}
	return nc.finish(c)
}

@(private)
load_side :: proc(c: ^nc.Collector, side: nc.Side, base: string, total: ^int) -> nc.Error {
	root, present, err := open_root(base, true)
	if err != .None || !present {
		return err
	}
	defer posix.close(root)
	if c.request.action == .List {
		load_installed(c, root, base, total) or_return
	}
	source: nc.Source = side == .User ? .User_Workflow : .Project_Workflow
	for owner in ([]string{".noko", ".riela"}) {
		dir, found := open_chain(root, {owner, "workflows"}) or_return
		if !found {
			continue
		}
		defer posix.close(dir)
		names := list_dir(dir) or_return
		for name in names {
			load_bundle(c, dir, name, source, total) or_return
		}
	}
	return .None
}

// Either store file signals an installed store. A directory with neither is
// not one.
@(private)
load_installed :: proc(c: ^nc.Collector, root: posix.FD, base: string, total: ^int) -> nc.Error {
	dir, found := open_chain(root, {".noko", "plugins"}) or_return
	if !found {
		return .None
	}
	defer posix.close(dir)
	for name in ([]string{".registry.lock", "registry.json"}) {
		_, present := stat_name_mode(dir, name) or_return
		if present {
			return load_store(c, dir, base, total)
		}
	}
	return .None
}

@(private)
stat_name_mode :: proc(dir: posix.FD, name: string) -> (regular: bool, present: bool, err: nc.Error) {
	st, found := stat_name(dir, name) or_return
	return found && posix.S_ISREG(st.st_mode), found, .None
}

@(private)
load_document :: proc(dir: posix.FD, name: string, total: ^int, invalid: nc.Error) -> (doc: Value, present: bool, err: nc.Error) {
	data, found := read_file(dir, name, total) or_return
	if !found {
		return {}, false, .None
	}
	doc = decode_document(data, invalid) or_return
	return doc, true, .None
}

@(private)
decode_document :: proc(data: string, invalid: nc.Error) -> (Value, nc.Error) {
	value, parse_error := parse_json(data)
	switch parse_error {
	case .None:
	case .Invalid: return {}, invalid
	case .Limit:   return {}, .Limit
	}
	if value.kind != .Object {
		return {}, invalid
	}
	return value, .None
}

// An optional boolean declaration member.
@(private)
flag :: proc(v: Value, key: string, fallback: bool) -> (bool, nc.Error) {
	m, present := member(v, key)
	if !present {
		return fallback, .None
	}
	if m.kind != .Bool {
		return fallback, .Invalid_Workflow
	}
	return m.boolean, .None
}

@(private)
load_bundle :: proc(c: ^nc.Collector, parent: posix.FD, name: string, source: nc.Source, total: ^int) -> nc.Error {
	st, present := stat_name(parent, name) or_return
	if !present {
		return .Io
	}
	if posix.S_ISLNK(st.st_mode) {
		return .Unsafe_Path
	}
	if !posix.S_ISDIR(st.st_mode) {
		return .None
	}
	bundle, found := open_dir(parent, name) or_return
	if !found {
		return .Io
	}
	defer posix.close(bundle)
	doc, has_workflow := load_document(bundle, "workflow.json", total, .Invalid_Workflow) or_return
	if !has_workflow {
		return .None
	}
	nodes, has_nodes := member(doc, "nodes")
	if !has_nodes || nodes.kind != .Array {
		return .Invalid_Workflow
	}
	if len(nodes.items) > MAX_NODES {
		return .Limit
	}
	// The payload directory is enumerated on its own. References only select
	// one of the listed names.
	payloads, has_payloads := open_dir(bundle, "nodes") or_return
	defer if has_payloads {
		posix.close(payloads)
	}
	listed: []string
	if has_payloads {
		listed = list_dir(payloads) or_return
	}
	declared: map[string]bool
	for node in nodes.items {
		id, has_id := member(node, "id")
		if !has_id || id.kind != .String || !nc.valid_id(id.text) || id.text in declared {
			return .Invalid_Workflow
		}
		if _, insert_error := map_insert(&declared, id.text, true); insert_error != nil {
			return .Out_Of_Memory
		}
		enabled := flag(node, "enabled", true) or_return
		disabled := flag(node, "disabled", false) or_return
		if reference, referenced := member(node, "nodeFile"); referenced {
			expected, concat_error := strings.concatenate({"nodes/node-", id.text, ".json"})
			if concat_error != nil {
				return .Out_Of_Memory
			}
			if reference.kind != .String || reference.text != expected {
				return .Invalid_Workflow
			}
			file := expected[len("nodes/"):]
			known := false
			for entry in listed {
				known ||= entry == file
			}
			if !known {
				return .Invalid_Workflow
			}
			payload, has_payload := load_document(payloads, file, total, .Invalid_Workflow) or_return
			if !has_payload {
				return .Invalid_Workflow
			}
			payload_id, ok := member(payload, "id")
			if !ok || payload_id.kind != .String || payload_id.text != id.text {
				return .Invalid_Workflow
			}
		}
		if enabled && !disabled && !nc.add(c, id.text, source) {
			return c.error
		}
	}
	return .None
}
