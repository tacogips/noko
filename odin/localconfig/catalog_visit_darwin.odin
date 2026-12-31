#+build darwin
package localconfig

import "core:sys/posix"
import "core:mem"


Catalog_Visit :: enum { Invalid, Observed, Replaced, Busy, IO, Out_Of_Memory, Close_Failed }

// Observe exact membership under the catalog's root lock in either storage
// form. pin is the caller's already-held ROOT descriptor and stays borrowed.
// There is no retry wait for a contended lock. visit runs once on a valid
// snapshot and may perform only a bounded in-memory decision. It must not
// reenter localconfig, wait for external work or retain the snapshot.
catalog_observe_locked :: proc(root: string, pin: posix.FD, visit: proc(ctx: rawptr, current: ^Catalog), ctx: rawptr, allocator := context.allocator) -> Catalog_Visit {
	if visit == nil {return .Invalid}
	held, ok := dir_private(i32(pin))
	if !ok {return .Replaced}
	store: Root_Store
	if reason := root_open(root, &store, 1); reason != .None {
		return .Busy if reason == .Busy else .IO
	}
	context.allocator = allocator
	result := catalog_visit_held(&store, held, visit, ctx, allocator)
	if posix.close(posix.FD(store.fd)) != .OK {return .Close_Failed}
	return result
}

@(private = "file")
catalog_visit_held :: proc(store: ^Root_Store, held: Meta, visit: proc(ctx: rawptr, current: ^Catalog), ctx: rawptr, allocator: mem.Allocator) -> Catalog_Visit {
	opened, ok := fd_meta(store.fd)
	if !ok {return .IO}
	if opened.device != held.device || opened.inode != held.inode {return .Replaced}
	current: Catalog
	allocation_failed: bool
	adopted := root_adopted_at(store.fd, store.device, &allocation_failed)
	if allocation_failed {return .Out_Of_Memory}
	if adopted {
		state, err := new(Shared, allocator)
		if err != nil {return .Out_Of_Memory}
		defer free(state, allocator)
		txn := Owner_Txn{state = state, fd = store.fd, device = store.device, root = store.root}
		if owner_load(&txn, false, &allocation_failed) != .Admit {
			return .Out_Of_Memory if allocation_failed else .IO
		}
		shared_catalog(state, &current)
	} else {
		if reason := catalog_load(store, &current, 1); reason != .None {
			return .Busy if reason == .Busy else .IO
		}
	}
	if !root_still_pinned(store) {return .Replaced}
	visit(ctx, &current)
	return .Observed
}
