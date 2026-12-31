package link

import "core:encoding/json"
import "core:mem"
import "core:strings"

@(private) ENTRY_LIMIT :: 65536

// Returns caller-owned reviewed bytes for handoff preflight. A lane using the
// frozen schema supplies these bytes to its existing source/status validator.
read_entry :: proc(plan: ^Plan, end: u64, allocator := context.allocator) -> ([]u8, Error) {
	if plan.projection.id.lane != .Handoff do return nil, .Identity
	trace := path_text(&plan.trace.path)
	slash := strings.last_index_byte(trace, '/')
	if slash <= 0 do return nil, .Path
	path := output_path(trace[:slash], "entry.json")
	fd, st, err := walk(path_text(&path), false, end)
	if err != .None do return nil, err
	if !private_mode(st) || native_pin(st).mode != 0o100400 ||
	   st.st_nlink != 1 || st.st_size <= 0 || st.st_size > ENTRY_LIMIT {
		return nil, first_error(.Record, close_fd(&fd))
	}
	bytes, alloc_err := make([]u8, int(st.st_size), allocator)
	if alloc_err != nil do return nil, first_error(.Allocate, close_fd(&fd))
	published := false
	defer if !published do delete(bytes, allocator)
	err = read_fd_exact(fd, bytes, 0, end)
	if err == .None do err = file_end(fd, len(bytes), st, end)
	err = first_error(err, close_fd(&fd))
	if err != .None do return nil, err
	named, after, named_err := walk(path_text(&path), false, end)
	if named_err != .None do return nil, named_err
	err = close_fd(&named)
	if err != .None || !same_file(st, after) do return nil, first_error(err, .Path)
	if digest(bytes) != plan.projection.id.entry do return nil, .Digest
	for b in bytes {
		if b == 0 do return nil, .Record
	}
	value, parse_err := json.parse(bytes, .JSON, false, allocator)
	if parse_err != .None do return nil, .Record
	defer json.destroy_value(value, allocator)
	if _, ok := value.(json.Object); !ok do return nil, .Record
	published = true
	return bytes, .None
}

@(private)
Wait_Entry :: struct {
	waits: [dynamic][2]u64,
	lane, route: string,
	schema, start: u8,
	rows: u32,
}

@(private)
load_wait_ledger :: proc(client: ^Client, end: u64, allocator: mem.Allocator) -> Error {
	p := &client.plan.projection
	if p.id.lane != .Handoff do return .None
	bytes, err := read_entry(&client.plan, end, allocator)
	if err != .None do return err
	defer delete(bytes, allocator)
	entry: Wait_Entry
	defer {
		delete(entry.waits)
		delete(entry.lane, allocator)
		delete(entry.route, allocator)
	}
	if json.unmarshal(bytes, &entry, .JSON, allocator, {.Disallow_Short_Arrays}) != nil ||
	   entry.lane != "handoff" || entry.route != "private" ||
	   entry.schema != u8(p.id.schema) || entry.start != u8(p.id.start) || entry.rows != p.id.rows ||
	   u64(len(entry.waits)) > u64(p.id.rows) {
		return .Record
	}
	total: u64
	for &wait, i in entry.waits {
		if wait[0] == 0 || wait[1] == 0 || wait[1] > MAX_LIFETIME_MS-2000 do return .Record
		for &prior in entry.waits[:i] {
			if prior[0] == wait[0] do return .Record
		}
		total += wait[1]+2000+EXPIRY_TAIL_MS
	}
	if total != p.wait_budget do return .Record
	client.waits = entry.waits
	entry.waits = {}
	return .None
}

// Checkout supplies the generation from its independently observed live slot.
// The peer has no future wait list and applies its own live-anchor checks.
@(private)
use_wait :: proc(client: ^Client, window: ^Wait_Window) -> bool {
	if window.generation == 0 || window.lifetime <= 2000 do return false
	for &wait in client.waits {
		if wait[0] == window.generation && wait[1] == window.lifetime-2000 {
			wait[0] = 0
			return true
		}
	}
	return false
}
