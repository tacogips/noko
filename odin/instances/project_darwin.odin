#+build darwin
package instances

// The names-only locked read of one live instance
// (docs/migration/noko-environment-live-control.md, "Authority and ownership").
// The writer lock is held while visit runs. Values never leave this file.
// Scratch owned here is wiped on release. SQLite's internal pages are not.

import "core:mem"
import d "decision"

Env_Name :: struct {
	n: u8,
	b: [d.ENV_NAME_BYTES]u8,
}

Projection :: struct {
	identity: Text,
	binding:  Binding,
	revision: u64,
	count:    int,
	names:    [d.ENV_MAX]Env_Name, // ascending byte order
}

// row is valid only during the call.
Project_Proc :: #type proc(user: rawptr, row: ^Projection)

@(private)
wiping :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> ([]u8, mem.Allocator_Error) {
	backing := (^mem.Allocator)(data)^
	#partial switch mode {
	case .Free:
		if old_memory != nil && old_size > 0 {mem.zero_explicit(old_memory, old_size)}
	case .Resize, .Resize_Non_Zeroed:
		// Move by hand so the old block is wiped before it is released.
		fresh: []u8
		if size > 0 {
			err: mem.Allocator_Error
			fresh, err = mem.alloc_bytes(size, alignment, backing)
			if err != nil {return nil, err}
		}
		if old_memory != nil {
			if size > 0 && old_size > 0 {mem.copy(raw_data(fresh), old_memory, min(old_size, size))}
			if old_size > 0 {mem.zero_explicit(old_memory, old_size)}
			mem.free_with_size(old_memory, old_size, backing)
		}
		return fresh, nil
	}
	return backing.procedure(backing.data, mode, size, alignment, old_memory, old_size, location)
}

// Read one live row under the writer lock and pass its names to visit. Every
// error leaves visit uncalled. A removed or unknown identity is Not_Found.
project :: proc(target: Target, identity: string, visit: Project_Proc, user: rawptr, allocator := context.allocator) -> Error {
	if visit == nil || !path_ok(target.root) || !public_id(target.profile) || !public_id(identity) {
		return .Invalid_Input
	}
	backing := allocator
	scrub := mem.Allocator{procedure = wiping, data = &backing}
	dir, device, why := open_root(target.root)
	if why != .None {return why}
	defer _ = close_fd(dir)
	// Closing the descriptor releases the lock.
	if held := lock_writer(dir); held != .None {return held}
	image, read_why := read_image(dir, device, scrub)
	if read_why != .None {return read_why}
	if image == nil {return .Not_Found}
	defer delete(image, scrub)
	db, version, open_why := db_from_image(image)
	if open_why != .None {return open_why}
	defer _ = sqlite3_close(db)
	rows, rows_err := make([dynamic]Row, 0, 0, scrub)
	if rows_err != nil {return .Resource}
	defer delete(rows)
	if rows_why := db_rows(db, version, &rows); rows_why != .None {return rows_why}

	want := d.Key{target.profile, target.scope, identity}
	for &row in rows {
		if !d.same_key(row_key(&row), want) {continue}
		if row.deleted {return .Not_Found}
		result := Projection{identity = row.identity, binding = row.binding, revision = row.revision}
		at := 0
		for result.count < d.ENV_MAX {
			entry, more := d.env_next(&row.meta.env, &at)
			if !more {break}
			result.names[result.count].n = u8(copy(result.names[result.count].b[:], entry.name))
			result.count += 1
		}
		visit(user, &result)
		return .None
	}
	return .Not_Found
}
