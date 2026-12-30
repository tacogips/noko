// Pure decisions of `noko node list|search`. No file, process or network access.
package nodecatalog

import fp "../flowplan"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"

MAX_ID_BYTES :: 256
MAX_ROWS :: 4096

Action :: enum u8 {List, Search}
Scope :: enum u8 {Auto, User, Project}
Side :: enum u8 {User, Project}

// Where a distinct ID was seen. Only Builtin witnesses executable support.
Source :: enum u8 {Builtin, User_Workflow, Project_Workflow, Store, Registry}
Sources :: bit_set[Source; u8]

Support :: enum u8 {Metadata, Executable}

Error :: enum u8 {
	None,
	Out_Of_Memory,
	Limit,
	Invalid_Id,
	Home_Unavailable,
	Unsafe_Path,
	Io,
	Invalid_Workflow,
	Invalid_Store,
	Invalid_Record,
	Refresh_Unsupported,
	Invalid_Registry_Config,
	Unknown_Registry,
	Registry_Unavailable,
	Invalid_Package,
	Invalid_Registry_Index,
}

Phase :: enum u8 {Idle, Collecting, Complete, Failed}

Request :: struct {
	action:       Action,
	scope:        Scope,
	query:        string,
	registry:     string,
	has_registry: bool,
	refresh:      bool,
}

Row :: struct {
	id:      string,
	sources: Sources,
}

Package_Key :: struct {
	registry, name, directory: string,
}

// One request. Rows stay sorted and distinct. All strings are owned copies.
Collector :: struct {
	request:   Request,
	phase:     Phase,
	error:     Error,
	rows:      [dynamic]Row,
	packages:  [dynamic]Package_Key,
	allocator: mem.Allocator,
}

selects :: proc(scope: Scope, side: Side) -> bool {
	switch scope {
	case .Auto:    return true
	case .User:    return side == .User
	case .Project: return side == .Project
	}
	return false
}

// The schema spelling of each executable kind. The switch is exhaustive, so a
// new kind does not compile until it is mapped here.
kind_id :: proc(kind: fp.Node_Kind) -> string {
	switch kind {
	case .Literal: return "literal"
	case .Pass:    return "pass"
	case .Fail:    return "fail"
	case .Agent:   return "agent"
	case .Command: return "command"
	case .Sleep:   return "sleep"
	case .Data:    return "data"
	case .Container: return "container"
	case .Records: return "records"
	case .Git:     return "git"
	case .Plugin:  return "plugin"
	case .Workflow: return "workflow"
	case .Native: return "native"
	case .Media: return "media"
	}
	return ""
}

// Contiguous UTF-8 byte membership. The empty query matches all.
matches :: proc(id, query: string) -> bool {
	return len(query) == 0 || strings.contains(id, query)
}

// Unsigned byte order.
before :: proc(a, b: string) -> bool {
	return a < b
}

// A nonempty registry query must equal the package name and occur in the ID.
package_eligible :: proc(query, package_name, id: string) -> bool {
	return len(query) == 0 || package_name == query && matches(id, query)
}

support :: proc(sources: Sources) -> Support {
	return .Builtin in sources ? .Executable : .Metadata
}

// IDs are nonempty, bounded, valid UTF-8 and safe to print on one line.
valid_id :: proc(id: string) -> bool {
	if len(id) == 0 || len(id) > MAX_ID_BYTES || !utf8.valid_string(id) {
		return false
	}
	for r in id {
		if r < 0x20 || r >= 0x7f && r <= 0x9f || r == 0x2028 || r == 0x2029 {
			return false
		}
	}
	return true
}

// Refusals decided before any source is read.
admit :: proc(request: Request) -> Error {
	if request.refresh {
		return .Refresh_Unsupported
	}
	return .None
}

// Installed plugin stores matter to list only. An unsafe or malformed store
// fails the list.
store_decision :: proc(action: Action, unreadable: bool) -> Error {
	if action == .List && unreadable {
		return .Invalid_Store
	}
	return .None
}

// Typed decision for one installed record.
record_decision :: proc(decoded, stale, enabled, admitted: bool) -> (contribute: bool, err: Error) {
	if !decoded || stale {
		return false, .Invalid_Record
	}
	if !enabled {
		return false, .None
	}
	if !admitted {
		return false, .Invalid_Record
	}
	return true, .None
}

// Start a request. A refused request is already Failed.
begin :: proc(c: ^Collector, request: Request, allocator := context.allocator) -> bool {
	c^ = {request = request, phase = .Collecting, allocator = allocator}
	c.rows = make([dynamic]Row, allocator)
	c.packages = make([dynamic]Package_Key, allocator)
	if err := admit(request); err != .None {
		return fail(c, err)
	}
	return true
}

// Record the first failure and drop every accumulated row.
fail :: proc(c: ^Collector, err: Error) -> bool {
	if c.phase == .Collecting {
		release_state(c)
		c.phase = .Failed
		c.error = err
	}
	return false
}

// Validate an ID, filter it by the query and merge it into the sorted rows.
add :: proc(c: ^Collector, id: string, source: Source) -> bool {
	if c.phase != .Collecting {
		return false
	}
	if !valid_id(id) {
		return fail(c, .Invalid_Id)
	}
	if !matches(id, c.request.query) {
		return true
	}
	lo, hi := 0, len(c.rows)
	for lo < hi {
		mid := (lo + hi) / 2
		if before(c.rows[mid].id, id) {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	if lo < len(c.rows) && c.rows[lo].id == id {
		c.rows[lo].sources += {source}
		return true
	}
	if len(c.rows) >= MAX_ROWS {
		return fail(c, .Limit)
	}
	owned, clone_error := strings.clone(id, c.allocator)
	if clone_error != nil {
		return fail(c, .Out_Of_Memory)
	}
	if _, append_error := append(&c.rows, Row{}); append_error != nil {
		delete(owned, c.allocator)
		return fail(c, .Out_Of_Memory)
	}
	copy(c.rows[lo + 1:], c.rows[lo:])
	c.rows[lo] = Row{owned, {source}}
	return true
}

// The first package with a registry, name and directory wins before filtering.
add_package :: proc(c: ^Collector, registry, name, directory: string, ids: []string) -> bool {
	if c.phase != .Collecting {
		return false
	}
	for key in c.packages {
		if key.registry == registry && key.name == name && key.directory == directory {
			return true
		}
	}
	if len(c.packages) >= MAX_ROWS {
		return fail(c, .Limit)
	}
	key: Package_Key
	e1, e2, e3: mem.Allocator_Error
	key.registry, e1 = strings.clone(registry, c.allocator)
	key.name, e2 = strings.clone(name, c.allocator)
	key.directory, e3 = strings.clone(directory, c.allocator)
	if e1 != nil || e2 != nil || e3 != nil {
		delete_key(c, key)
		return fail(c, .Out_Of_Memory)
	}
	if _, append_error := append(&c.packages, key); append_error != nil {
		delete_key(c, key)
		return fail(c, .Out_Of_Memory)
	}
	for id in ids {
		if !valid_id(id) {
			return fail(c, .Invalid_Id)
		}
		if package_eligible(c.request.query, name, id) && !add(c, id, .Registry) {
			return false
		}
	}
	return true
}

// Executable built-in kinds of this version.
add_builtins :: proc(c: ^Collector) -> bool {
	for kind in fp.Node_Kind {
		// Only these are listed. Command, sleep and data steps belong to a
		// durable run, and `node run` takes operation ids, not their kinds.
		#partial switch kind {
		case .Literal, .Pass, .Fail, .Agent:
			if !add(c, kind_id(kind), .Builtin) {return false}
		}
	}
	return c.phase == .Collecting
}

finish :: proc(c: ^Collector) -> bool {
	if c.phase != .Collecting {
		return false
	}
	c.phase = .Complete
	return true
}

// Release everything the collector owns. Safe to repeat.
destroy :: proc(c: ^Collector) {
	release_state(c)
	c^ = {}
}

@(private)
delete_key :: proc(c: ^Collector, key: Package_Key) {
	delete(key.registry, c.allocator)
	delete(key.name, c.allocator)
	delete(key.directory, c.allocator)
}

@(private)
release_state :: proc(c: ^Collector) {
	for row in c.rows {
		delete(row.id, c.allocator)
	}
	for key in c.packages {
		delete_key(c, key)
	}
	delete(c.rows)
	delete(c.packages)
	c.rows = nil
	c.packages = nil
}
