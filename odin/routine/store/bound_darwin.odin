#+build darwin
package routinestore

import "core:mem"
import "core:sys/posix"
import routine ".."

Bound_Disposition :: routine.Completion_Disposition

// All borrowed data and the synchronous fence are call-owned by the host.
// The fence runs before deciding and again immediately before COMMIT.
Bound_Write :: struct {
	scope: routine.Completion_Scope,
	prior: routine.Record,
	project: routine.Project_Binding,
	catalog_db: routine.File_Identity,
	fence: proc(data: rawptr) -> bool,
	data: rawptr,
}

@(private)
identity :: proc "contextless" (id: Identity) -> routine.File_Identity {
	return {id.dev, id.ino}
}

@(private)
store_binding :: proc "contextless" (h: ^Handle) -> routine.Store_Binding {
	return {identity(h.root_id), identity(h.db_id)}
}

private_directory_identity :: proc(root: string) -> (value: routine.File_Identity, failure: routine.Error) {
	fd, id := walk(root) or_return
	if posix.close(posix.FD(fd)) != .OK { return {}, .Storage }
	return identity(id), .None
}

// Read the preimage and the identities under the same custody. Deleted records
// are available only to the local completion protocol, for the postcommit check.
bound_record :: proc(root, target: string, allocator := context.allocator) -> (snap: Snapshot, ids: routine.Store_Binding, failure: routine.Error) {
	h: Handle
	open_handle(&h, root, .Read) or_return
	result, err := load(h.db, routine.LOCAL_OWNER, target, allocator)
	binding := store_binding(&h)
	checked := still_bound(&h)
	if !close_handle(&h) || checked != .None {
		destroy(&result)
		return {}, {}, .Storage
	}
	return result, binding, err
}

replay_bound :: proc(root, request: string, c: routine.Command, allocator := context.allocator) -> (Snapshot, bool, routine.Error) {
	if c.mode != .Bound { return {}, false, .Invalid }
	return replay_inner(root, routine.LOCAL_OWNER, request, c, allocator, false)
}

@(private)
bound_receipt_matches :: proc "contextless" (r: routine.Record, owner: string, c: routine.Command) -> bool {
	return c.expected < max(i64) && r.owner == owner && r.id == c.target && r.deactivate &&
		r.status == .Completed && !r.deleted && r.revision == c.expected + 1 &&
		r.workflow == c.workflow && r.link.authority == c.authority && r.link.sequence == c.sequence &&
		r.has_note == c.has_note && r.note == c.note
}

apply_bound :: proc(root, request: string, c: routine.Command, now_ms: i64, write: ^Bound_Write,
	allocator := context.allocator) -> (Snapshot, Bound_Disposition, routine.Error) {
	if c.mode != .Bound || write == nil || write.fence == nil { return {}, .Refused, .Invalid }
	disposition := Bound_Disposition.Refused
	snap, err := apply_inner(root, routine.LOCAL_OWNER, request, c, "", now_ms, nil, allocator, false, write, &disposition, nil)
	return snap, disposition, err
}

@(private)
bound_write_allowed :: proc(write: ^Bound_Write, h: ^Handle, prior: routine.Record, c: routine.Command, owner, request: string) -> bool {
	return write != nil && prior == write.prior &&
		routine.authorize_completion(write.scope, prior, c, owner, request, write.project, write.catalog_db, store_binding(h)) &&
		write.fence(write.data)
}

@(private)
Intent_Write :: struct {
	directory: routine.File_Identity,
	fence: proc(data: rawptr) -> bool,
	data: rawptr,
}

apply_intent :: proc(root, request: string, c: routine.Command, now_ms: i64, link: ^routine.Link,
	directory: routine.File_Identity, fence: proc(data: rawptr) -> bool, data: rawptr,
	allocator := context.allocator) -> (Snapshot, routine.Error) {
	if c.mode != .Intent || fence == nil || !fence(data) { return {}, .Unapproved }
	id: [routine.ID_BYTES]u8
	random_id(&id)
	intent := Intent_Write{directory, fence, data}
	return apply_inner(root, routine.LOCAL_OWNER, request, c, string(id[:]), now_ms, link, allocator, false, nil, nil, &intent)
}
