#+build darwin
package webcollect

import "core:sys/posix"

@(private)
APPROVAL_PARTS := [?]cstring{".noko-web-approvals", "v1"}
@(private)
MODEL_ACTIVE :: cstring("model-active")

@(private)
approval_identity :: proc(dir: i32, name: cstring, file: posix.stat_t) -> bool {
	current: posix.stat_t
	return posix.fstatat(posix.FD(dir), name, &current, {.SYMLINK_NOFOLLOW}) == .OK &&
	       same(file, current) && private_file(current) && current.st_size == file.st_size && record_stamp(current) == record_stamp(file)
}

@(private)
approval_locked :: proc(dir, lock_fd: i32, home: string, h, d: posix.stat_t, want: Approval, phase: Approval_Phase,
                        ticket: ^Approval_Ticket, permit: Permit, data: rawptr) -> bool {
	name := cstring("mutation") if phase == .Mutation else cstring("model")
	if phase == .Model_Finish {name = MODEL_ACTIVE}
	buffer: [APPROVAL_LIMIT + 1]u8
	file: posix.stat_t
	n, st := private_read(dir, name, buffer[:], &file)
	if st != .Ok || !approval_matches(buffer[:n], want, phase) {return false}
	identity := Approval_Ticket{u64(h.st_dev), u64(h.st_ino), u64(d.st_dev), u64(d.st_ino),
	                           u64(file.st_dev), u64(file.st_ino), true}
	if phase == .Model_Finish && (ticket == nil || ticket^ != identity) {return false}
	h2, d2, lock_info: posix.stat_t
	again, reopened := open_private_area(home, APPROVAL_PARTS[:], false, &h2, &d2)
	if reopened != .Ok || !close_fd(again) || !same(h, h2) || !same(d, d2) ||
	   !named(dir, TRANSACTION, lock_fd, &lock_info) || !private_file(lock_info) || lock_info.st_size != 0 ||
	   !approval_identity(dir, name, file) || (permit != nil && !permit(data)) {return false}
	if phase == .Model_Reserve {
		prior: posix.stat_t
		if ticket == nil || ticket.reserved ||
		   posix.fstatat(posix.FD(dir), MODEL_ACTIVE, &prior, {.SYMLINK_NOFOLLOW}) == .OK || posix.errno() != .ENOENT ||
		   posix.renameat(posix.FD(dir), name, posix.FD(dir), MODEL_ACTIVE) != .OK {return false}
		ticket^ = identity
	} else {
		if posix.unlinkat(posix.FD(dir), name, {}) != .OK {return false}
		if phase == .Model_Finish {ticket^ = {}}
	}
	return posix.fsync(posix.FD(dir)) == .OK
}

approval_check :: proc(home: string, want: Approval, phase: Approval_Phase, ticket: ^Approval_Ticket = nil,
                       permit: Permit = nil, data: rawptr = nil) -> bool {
	if phase == .Invalid || (permit != nil && !permit(data)) {return false}
	h, d: posix.stat_t
	dir, st := open_private_area(home, APPROVAL_PARTS[:], false, &h, &d)
	if st != .Ok {return false}
	// Refuse before creating the lock when the record is absent or invalid.
	name := cstring("mutation") if phase == .Mutation else cstring("model")
	if phase == .Model_Finish {name = MODEL_ACTIVE}
	buffer: [APPROVAL_LIMIT + 1]u8
	file: posix.stat_t
	n, loaded := private_read(dir, name, buffer[:], &file)
	ok := loaded == .Ok && approval_matches(buffer[:n], want, phase)
	if !ok || phase == .Model_Scope {
		closed := close_fd(dir)
		return closed && ok
	}
	lock_fd, locked := lock_private_record(dir, TRANSACTION)
	ok = locked == .Ok && approval_locked(dir, lock_fd, home, h, d, want, phase, ticket, permit, data)
	lock_closed := close_fd(lock_fd)
	dir_closed := close_fd(dir)
	return ok && lock_closed && dir_closed
}

approval_discard :: proc(home: string, ticket: ^Approval_Ticket) {
	if !ticket.reserved {return}
	h, d: posix.stat_t
	dir, st := open_private_area(home, APPROVAL_PARTS[:], false, &h, &d)
	if st != .Ok {return}
	lock_fd, locked := lock_private_record(dir, TRANSACTION)
	file: posix.stat_t
	if locked == .Ok && ticket.home_dev == u64(h.st_dev) && ticket.home_ino == u64(h.st_ino) &&
	   ticket.dir_dev == u64(d.st_dev) && ticket.dir_ino == u64(d.st_ino) &&
	   posix.fstatat(posix.FD(dir), MODEL_ACTIVE, &file, {.SYMLINK_NOFOLLOW}) == .OK && private_file(file) &&
	   ticket.file_dev == u64(file.st_dev) && ticket.file_ino == u64(file.st_ino) {
		if posix.unlinkat(posix.FD(dir), MODEL_ACTIVE, {}) == .OK {_ = posix.fsync(posix.FD(dir))}
	}
	_ = close_fd(lock_fd)
	_ = close_fd(dir)
	ticket^ = {}
}
