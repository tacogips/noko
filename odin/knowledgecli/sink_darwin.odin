#+build darwin
package knowledgecli

import kn "../knowledge"
import sink "../knowledgesink"
import "core:mem"
import "core:sys/posix"

#assert(kn.MAX_NAME == len(Handover_Capture{}.library))

@(private)
HANDOVER_GRANT :: cstring("knowledge.handover-write")

@(private)
handover_error :: proc(e: Source_Error) -> Handover_Error {
	#partial switch e {
	case .None: return .None
	case .Busy: return .Busy
	case .IO, .Memory, .Indeterminate: return .IO
	case: return .Refused
	}
}

// The caller owns the descriptor and must release the lock on this exact
// description. The knowledge writer on the same description ends the fence on its unlock.
handover_lock :: proc(fd: i32, exclusive: bool) -> Handover_Error {
	s := Source_Store{dir = fd}
	return handover_error(source_lock(&s, exclusive))
}

handover_unlock :: proc(fd: i32) -> bool {
	s := Source_Store{dir = fd}
	return source_unlock(&s)
}

@(private)
grant_stamp :: proc(s: ^Source_Store) -> (Identity, sink.Consent, bool) {
	st: posix.stat_t
	if posix.fstatat(posix.FD(s.dir), HANDOVER_GRANT, &st, {.SYMLINK_NOFOLLOW}) != .OK || st.st_size < 0 {
		return {}, {}, false
	}
	id := identity_of(st)
	if !source_file_ok(s, id) {return {}, {}, false}
	return id, {
		file = {id.device, id.inode},
		born_sec = u64(st.st_birthtimespec.tv_sec), born_nsec = u64(st.st_birthtimespec.tv_nsec),
		changed_sec = u64(st.st_ctim.tv_sec), changed_nsec = u64(st.st_ctim.tv_nsec),
	}, true
}

// Resolve only the selected row and its exact write grant. The caller holds
// a shared lock for initial capture or an exclusive lock for revalidation.
handover_read_locked :: proc(fd: i32, path: string, subject: sink.Subject,
                             allocator: mem.Allocator) -> (Handover_Capture, Handover_Error) {
	bound, why := source_binding(fd)
	if why != .None || u64(bound.uid) != subject.uid ||
	   bound.device != subject.knowledge.device || bound.inode != subject.knowledge.inode ||
	   !source_name_valid(subject.selection.name) {return {}, .Refused}
	s := Source_Store{dir = fd, path = path, binding = bound, a = allocator}
	if e := source_root_matches(&s); e != .None {return {}, handover_error(e)}
	image: Source_Image
	defer source_release(&image, allocator)
	if e := source_load(&s, &image); e != .None {return {}, handover_error(e)}
	row, selected := source_select(&image.cat, subject.selection.name, subject.selection.generation)
	if selected != .None || row.generation != subject.selection.generation {return {}, .Refused}
	topic, present := row.scope.topic.?
	if !present || topic != subject.topic {return {}, .Refused}
	destination := sink.Destination{row.scope.library, row.scope.notebook}
	expected: sink.Frame
	if !sink.grant_frame(subject, destination, &expected) {return {}, .Refused}
	id, stamp, present_grant := grant_stamp(&s)
	if !present_grant || id.size != u64(expected.n) {return {}, .Refused}
	image_grant: Source_Image
	defer source_release(&image_grant, allocator)
	if e := source_read_image(&s, HANDOVER_GRANT, &image_grant); e != .None {return {}, handover_error(e)}
	after, checked, stable := grant_stamp(&s)
	if !stable || id != image_grant.id || after != id || checked != stamp ||
	   string(image_grant.bytes) != sink.view(&expected) {return {}, .Refused}
	if e := source_root_matches(&s); e != .None {return {}, handover_error(e)}
	stamp.digest = sink.fingerprint(string(image_grant.bytes))
	out := Handover_Capture{consent = stamp}
	out.library_len = copy(out.library[:], destination.library)
	out.notebook_len = copy(out.notebook[:], destination.notebook)
	return out, .None
}

handover_capture :: proc(fd: i32, path: string, subject: sink.Subject,
                         allocator := context.allocator) -> (Handover_Capture, Handover_Error) {
	if e := handover_lock(fd, false); e != .None {return {}, e}
	captured, reason := handover_read_locked(fd, path, subject, allocator)
	if !handover_unlock(fd) {return {}, .IO}
	return captured, reason
}

// An interrupted writer may have renamed the image before its final sync.
// Confirm durability before a recovered publication can settle its receipt.
// The exclusive directory lock is held by the caller through the readback.
handover_sync_image :: proc(fd: i32) -> bool {
	bound, why := source_binding(fd)
	if why != .None {return false}
	s := Source_Store{dir = fd, binding = bound}
	leaf :: cstring("knowledge.img")
	id, reason := source_leaf_id(&s, leaf)
	if reason != .None || !source_file_ok(&s, id) {return false}
	image := source_open_leaf(&s, leaf, {.RDWR})
	if image < 0 {return false}
	synced := source_owned_leaf(&s, leaf, image, id) && source_sync(image, false) &&
		source_sync(fd, false) && source_sync(image, true) && source_owned_leaf(&s, leaf, image, id)
	closed := posix.close(posix.FD(image)) == .OK
	return synced && closed
}
