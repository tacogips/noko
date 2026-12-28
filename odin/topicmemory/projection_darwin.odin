#+build darwin
package topicmemory

import "core:mem"
import "core:mem/virtual"
import tp "../topics"

Selected :: struct {
	grant: Grant_Request,
	revision, version: u64,
	document_digest: [32]u8,
	entries: []Entry,
}

// The selected documents and callback are valid only within the borrower
// call. The callback must complete publication or disclosure before return.
Projection :: struct {
	source, memory: Directory_ID,
	bot: tp.MainBot_ID,
	selected: []Selected,
	pin: rawptr,
	current: proc(pin: rawptr) -> bool,
}

@(private)
Projection_Call :: struct {
	data: rawptr,
	consume: proc(data: rawptr, projection: Projection) -> Failure,
}

with_projection :: proc(path: string, bot: tp.MainBot_ID, grants: []Grant_Request, restriction: Restriction,
                        redactor: Redactor, data: rawptr, consume: proc(rawptr, Projection) -> Failure,
                        allocator: mem.Allocator) -> Failure {
	if consume == nil {return .Denied}
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {return .Allocation}
	defer virtual.arena_destroy(&arena)
	call := Projection_Call{data, consume}
	s := Session{
		path = path, bot = bot, grants = grants, restriction = restriction, redactor = redactor,
		action = .Show, allocator = virtual.arena_allocator(&arena), policy_allocator = allocator,
		user = &call, use = read_projection,
	}
	return with_session(&s)
}

@(private)
read_projection :: proc(s: ^Session) -> Failure {
	rows: [tp.MAX_TOPICS]Selected
	for g, i in s.grants {
		h := &s.images[i].history
		doc := snapshot(h, h.head.current)
		entries, _, f := decode(doc, s.redactor, true, s.allocator)
		if f != .None {return f}
		rows[i] = Selected{g, u64(h.head.revision), u64(h.head.current), image_digest(transmute([]u8)doc), entries[:]}
	}
	call := (^Projection_Call)(s.user)
	return call.consume(call.data, Projection{s.root_id, s.dir_id, s.bot, rows[:len(s.grants)], s,
		proc(data: rawptr) -> bool {return recheck((^Session)(data))}})
}
