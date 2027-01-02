package eventschedulefile

// Additive read only boundary over the private decoder. It opens no path and
// writes nothing.

import es "../eventschedules"

Visit_Status :: enum u8 {
	Ok,
	Invalid,
	Out_Of_Memory,
}

Visitor :: #type proc(config: ^es.Config, user: rawptr)

// data must come from allocator. The call owns it and releases it on every
// status. The visitor runs exactly once on .Ok and never otherwise. It does
// not validate. The config and everything reachable from it are borrowed until
// the visitor returns. The visitor must not modify or keep them.
visit_bytes :: proc(data: []u8, visitor: Visitor, user: rawptr, allocator := context.allocator) -> Visit_Status {
	if len(data) > MAX_DOCUMENT {
		delete(data, allocator)
		return .Invalid
	}
	l: Loaded
	defer loaded_destroy(&l)
	switch load_bytes(&l, data, allocator) {
	case .Invalid:
		return .Invalid
	case .Out_Of_Memory:
		return .Out_Of_Memory
	case .Ok:
	}
	visitor(&l.config, user)
	return .Ok
}
