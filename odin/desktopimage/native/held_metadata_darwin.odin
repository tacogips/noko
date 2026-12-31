package imagenative

import "core:crypto/sha2"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import image ".."
import dd "../../desktopdelivery"

@(private)
Held_Metadata_Kind :: enum u8 { Invalid, File, Directory }

// Inputs are independently retained by the caller. Slots are relative to root,
// with "" denoting the root itself. Creation verifies the exact path. Across
// authorized moves the owner retains the issuance slot and separately checks
// the new name and custody. parent identifies the immediate containing node.
@(private)
Held_Metadata_Scope :: struct {
	run, attempt: dd.ID,
	request: dd.Digest,
	root, parent: dd.Root_ID,
	slot: string,
	kind: Held_Metadata_Kind,
}

@(private)
Held_Metadata_Binding :: struct {
	run, attempt: dd.ID,
	request: dd.Digest,
	root, parent: dd.Root_ID,
	slot: [image.MAX_INVENTORY_PATH]u8,
	kind: Held_Metadata_Kind,
}

@(private)
Held_Metadata_Identity :: struct {
	id: dd.Root_ID,
	generation: u32,
	birth: posix.timespec,
}

// The installer stamp type is package-private to deliverylocal. Keep its
// packed convention here without using the installer's singleton reader.
@(private)
Held_Metadata_Stamp :: struct #packed {
	tag: u8,
	digest: dd.Digest,
}

@(private)
HELD_METADATA_ABSENT :: Held_Metadata_Stamp{tag = 1}

@(private)
Held_Metadata_Pin :: struct {
	binding: Held_Metadata_Binding,
	identity: Held_Metadata_Identity,
	stamp: Held_Metadata_Stamp,
}

@(private)
Held_Metadata_Policy :: enum u8 { Invalid, Creation_Pin, Absence_Only }
@(private)
Held_Metadata_Ticket_Mode :: enum u8 { Invalid, No_Ticket, Forbidden, Required }

// For Forbidden and Required, host is the policy's exact slot under the same
// root as scope.slot. This borrows the selection for the duration of the call.
@(private)
Held_Metadata_Ticket :: struct {
	mode: Held_Metadata_Ticket_Mode,
	host, name: string,
}

@(private)
Held_Metadata_Ticket_Value :: struct {
	length: u64,
	digest: dd.Digest,
}

@(private)
Held_Metadata_Ticket_Check :: struct {
	mode: enum u8 { No_Value, Measure, Pinned },
	value: Held_Metadata_Ticket_Value,
}

@(private)
Held_Metadata_Ticket_Slot :: struct {
	mode: Held_Metadata_Ticket_Mode,
	name: [image.MAX_TICKET_ATTRIBUTE_NAME + 1]u8,
}

@(private)
Held_Metadata_Observation :: struct {
	binding: Held_Metadata_Binding,
	identity: Held_Metadata_Identity,
	stamp: Held_Metadata_Stamp,
	ticket: Held_Metadata_Ticket_Slot,
	value: Held_Metadata_Ticket_Value,
}

@(private)
Held_Metadata_Failure :: struct {
	primary, cleanup: dd.Error,
}

@(private)
Held_Metadata_Scratch :: struct {
	first, next: [dd.MAX_RECORD_BYTES]u8,
}

@(private)
held_metadata_id_valid :: proc(id: dd.Root_ID) -> bool {
	return id.device != 0 && id.inode != 0
}

@(private = "file")
held_metadata_identity :: proc(st: posix.stat_t) -> Held_Metadata_Identity {
	return {{u64(u32(st.st_dev)), u64(st.st_ino)}, st.st_gen, st.st_birthtimespec}
}

@(private = "file")
held_metadata_stable :: proc(a, b: posix.stat_t) -> bool {
	return held_metadata_identity(a) == held_metadata_identity(b) &&
	       a.st_uid == b.st_uid && a.st_gid == b.st_gid && a.st_mode == b.st_mode &&
	       a.st_nlink == b.st_nlink && a.st_flags == b.st_flags && a.st_size == b.st_size &&
	       a.st_mtim == b.st_mtim && a.st_ctim == b.st_ctim
}

@(private = "file")
held_metadata_type_valid :: proc(st: posix.stat_t, kind: Held_Metadata_Kind) -> bool {
	if st.st_flags != 0 || st.st_size < 0 || st.st_nlink == 0 do return false
	mode := transmute(u16)st.st_mode & 0o170000
	return (kind == .File && mode == 0o100000 && st.st_nlink == 1) ||
	       (kind == .Directory && mode == 0o040000)
}

@(private = "file")
held_metadata_stamp_valid :: proc(stamp: Held_Metadata_Stamp) -> bool {
	return stamp == HELD_METADATA_ABSENT || (stamp.tag == 2 && stamp.digest != {})
}

@(private = "file")
held_metadata_ticket_valid :: proc(value: Held_Metadata_Ticket_Value) -> bool {
	return value.length > 0 && value.length <= dd.MAX_RECORD_BYTES && value.digest != {}
}

// lifetime: fd, scope, ticket, and (only for Required) exclusive caller scratch borrow for
// this call. The caller brackets parent, exact name, and fd across metadata
// and all other observations. This call also checks the held stat itself.
@(private)
held_metadata_reobserve :: proc(fd: posix.FD, scope: Held_Metadata_Scope, ticket: Held_Metadata_Ticket,
                                scratch: ^Held_Metadata_Scratch) -> (Held_Metadata_Observation, Held_Metadata_Failure) {
	return held_metadata_reobserve_impl(fd, scope, ticket, scratch, false, nil, HELD_METADATA_SYSTEM, held_metadata_stat)
}

// Trusted callers bracket the named edge and compare the returned observation
// to independently held policy and custody. On failure, consult the stopped
// latch before mapping Invalid and preserve cleanup independently. Scratch
// holds working bytes only. lifetime: c shares the caller's latch through
// those checks and this synchronous fd and exclusive scratch borrow.
@(private)
held_metadata_reobserve_checked :: proc(
	c: ^Read_Checks, fd: posix.FD, scope: Held_Metadata_Scope, ticket: Held_Metadata_Ticket,
	scratch: ^Held_Metadata_Scratch,
) -> (Held_Metadata_Observation, Held_Metadata_Failure) {
	return held_metadata_reobserve_impl(fd, scope, ticket, scratch, true, c, HELD_METADATA_SYSTEM, held_metadata_stat)
}

@(private = "file")
held_metadata_stat :: proc(_: rawptr, fd: posix.FD, out: ^posix.stat_t) -> posix.result {
	return posix.fstat(fd, out)
}

@(private = "file")
held_metadata_reobserve_impl :: proc(
	fd: posix.FD, scope: Held_Metadata_Scope, ticket: Held_Metadata_Ticket, scratch: ^Held_Metadata_Scratch,
	$checked: bool, c: ^Read_Checks, reader: Held_Metadata_Reader, $stat: type_of(held_metadata_stat),
) -> (Held_Metadata_Observation, Held_Metadata_Failure) {
	binding, bound := held_metadata_binding(scope)
	if bound != .None do return {}, {primary = bound}
	slot, selected := held_metadata_ticket_slot(scope, ticket)
	if selected != .None do return {}, {primary = selected}
	if slot.mode == .Required && scratch == nil do return {}, {primary = .Invalid}
	before, after: posix.stat_t
	when checked {
		if !read_file_progress(c, 1) do return {}, {primary = .Invalid}
	}
	// Reobservation has always treated fstat interruption as a local error.
	if stat(reader.user, fd, &before) != .OK do return {}, {primary = .IO}
	id := held_metadata_identity(before)
	if !held_metadata_type_valid(before, scope.kind) || !held_metadata_id_valid(id.id) ||
	   id.id.device != binding.root.device || (scope.slot == "" && id.id != scope.root) {
		return {}, {primary = .Identity}
	}
	when checked {
		if !read_file_progress(c, 0) do return {}, {primary = .Invalid}
	}
	stamp, value, failure := held_metadata_read_impl(reader, fd, slot, scratch, checked, c)
	if failure != {} do return {}, failure
	when checked {
		if !read_file_progress(c, 1) do return {}, {primary = .Invalid}
	}
	if stat(reader.user, fd, &after) != .OK do return {}, {primary = .IO}
	if !held_metadata_stable(before, after) do return {}, {primary = .Identity}
	when checked {
		if !read_file_progress(c, 0) do return {}, {primary = .Invalid}
	}
	return {binding, id, stamp, slot, value}, {}
}

// expected must come from the independent owner under the current custody
// lease. Measure is only for the first observation of a selected ticket.
// The caller enforces stapler validation and uses Pinned for every recheck.
@(private)
held_metadata_compare :: proc(observed: ^Held_Metadata_Observation, scope: Held_Metadata_Scope,
                              expected_id: dd.Root_ID, policy: Held_Metadata_Policy, expected: ^Held_Metadata_Pin,
                              ticket: Held_Metadata_Ticket, ticket_check: Held_Metadata_Ticket_Check) -> dd.Error {
	binding, bound := held_metadata_binding(scope)
	if bound != .None || !held_metadata_id_valid(expected_id) || expected_id.device != binding.root.device ||
	   (scope.slot == "" && expected_id != scope.root) {
		return .Pin
	}
	slot, selected := held_metadata_ticket_slot(scope, ticket)
	if selected != .None do return selected
	if observed == nil || observed.binding != binding || observed.identity.id != expected_id ||
	   !held_metadata_stamp_valid(observed.stamp) || observed.ticket != slot {
		return .Metadata
	}
	switch policy {
	case .Invalid: return .Pin
	case .Creation_Pin:
		if expected == nil || !held_metadata_stamp_valid(expected.stamp) ||
		   expected.binding != binding || expected.identity != observed.identity {
			return .Pin
		}
		if expected.stamp != observed.stamp do return .Metadata
	case .Absence_Only:
		if expected != nil do return .Pin
		if observed.stamp != HELD_METADATA_ABSENT do return .Metadata
	}
	if slot.mode == .Required {
		if !held_metadata_ticket_valid(observed.value) do return .Metadata
		switch ticket_check.mode {
		case .No_Value: return .Pin
		case .Measure:
			if ticket_check.value != {} do return .Pin
		case .Pinned:
			if !held_metadata_ticket_valid(ticket_check.value) do return .Pin
			if observed.value != ticket_check.value do return .Metadata
		}
	} else {
		if ticket_check != {} do return .Pin
		if observed.value != {} do return .Metadata
	}
	return .None
}

@(private)
Held_Metadata_Custody :: struct {
	user: rawptr,
	// The owner holds exclusive writer custody continuously and checks the
	// current lease and authorization for this exact scope synchronously.
	// The callback must leave the tree and the borrowed descriptors intact.
	current: proc(rawptr, Held_Metadata_Scope) -> dd.Error,
}

@(private)
Held_Metadata_Create_Failure :: struct {
	primary, cleanup: dd.Error,
	// The owner must contain the slot when true. No identity is published
	// on failure, and automatic removal of the named entry is unsafe.
	entry_may_exist: bool,
}

@(private = "file")
held_metadata_private_directory :: proc(st: posix.stat_t) -> bool {
	return held_metadata_type_valid(st, .Directory) && st.st_uid == posix.geteuid() &&
	       transmute(u16)st.st_mode == 0o040700
}

@(private = "file")
HELD_METADATA_OPEN_DIR :: posix.O_Flags{.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}

@(private = "file")
Held_Metadata_Sibling :: struct {
	name: [256]u8,
	stat: posix.stat_t,
}

@(private = "file")
held_metadata_scan :: proc(fd: posix.FD, leaf: string, inode: u64,
                           siblings: ^[dynamic]Held_Metadata_Sibling = nil) -> Held_Metadata_Failure {
	scan := posix.openat(fd, ".", HELD_METADATA_OPEN_DIR)
	if scan < 0 do return {primary = .IO}
	stream := posix.fdopendir(scan)
	if stream == nil {
		cleanup: dd.Error
		if posix.close(scan) != .OK do cleanup = .IO
		return {primary = .IO, cleanup = cleanup}
	}
	failure: Held_Metadata_Failure
	found := false
	for {
		posix.set_errno(.NONE)
		entry := posix.readdir(stream)
		if entry == nil {
			if posix.errno() != .NONE do failure.primary = .IO
			break
		}
		n := int(entry.d_namelen)
		if n == 0 || n > 255 || int(entry.d_reclen) <= int(offset_of(posix.dirent, d_name)) + n ||
		   entry.d_name[n] != 0 {
			failure.primary = .Membership
			break
		}
		// lifetime: name borrows the dirent until the next readdir.
		name := string(entry.d_name[:n])
		if name == "." || name == ".." do continue
		if leaf != "" && (name == leaf || u64(entry.d_ino) == inode) {
			if found || name != leaf || u64(entry.d_ino) != inode {
				failure.primary = .Identity
				break
			}
			found = true
			continue
		}
		if siblings == nil {
			if leaf != "" do continue
			failure.primary = .Membership
			break
		}
		row: Held_Metadata_Sibling
		copy(row.name[:], name)
		if posix.fstatat(fd, cstring(raw_data(row.name[:])), &row.stat, {.SYMLINK_NOFOLLOW}) != .OK {
			failure.primary = .IO
			break
		}
		if u64(row.stat.st_ino) != u64(entry.d_ino) {
			failure.primary = .Identity
			break
		}
		if _, err := append(siblings, row); err != nil {
			failure.primary = .Allocation
			break
		}
	}
	if posix.closedir(stream) != .OK do failure.cleanup = .IO
	if failure.primary == .None && leaf != "" && !found do failure.primary = .Membership
	return failure
}

@(private = "file")
held_metadata_sort_siblings :: proc(rows: []Held_Metadata_Sibling) {
	slice.sort_by(rows, proc(a, b: Held_Metadata_Sibling) -> bool {
		for byte, i in a.name {
			if byte != b.name[i] do return byte < b.name[i]
		}
		return false
	})
}

// Darwin filesystems can count every immediate entry (APFS) or only
// subdirectories. Both endpoints must fit the same convention. Widen the
// reported counts and bound the measured count before adding "." and "..".
@(private)
held_metadata_parent_links :: proc(before, after, entries, directories: u64, kind: Held_Metadata_Kind) -> bool {
	if directories > entries || (kind != .File && kind != .Directory) do return false
	directory_delta: u64 = 1 if kind == .Directory else 0
	limit := u64(max(u16))
	return (entries <= limit - 3 && before == entries + 2 && after == entries + 3) ||
	       (directories <= limit - 2 - directory_delta &&
	        before == directories + 2 && after == directories + 2 + directory_delta)
}

@(private = "file")
held_metadata_same_siblings :: proc(before, after: []Held_Metadata_Sibling, device: u64) -> bool {
	if len(before) != len(after) do return false
	for row, i in before {
		if row.name != after[i].name || held_metadata_identity(row.stat).id.device != device ||
		   !held_metadata_stable(row.stat, after[i].stat) ||
		   (i > 0 && row.name == before[i - 1].name) {
			return false
		}
	}
	return true
}

// Verify the exact route to the parent from the pinned root. The caller keeps
// the ancestor namespace under custody for the whole creation operation.
@(private = "file")
held_metadata_parent_route :: proc(root_fd: posix.FD, scope: Held_Metadata_Scope,
                                   parent: posix.stat_t) -> Held_Metadata_Failure {
	path := scope.slot
	current := root_fd
	owned := false
	failure: Held_Metadata_Failure
	for {
		slash := strings.index_byte(path, '/')
		if slash < 0 {
			st: posix.stat_t
			if posix.fstat(current, &st) != .OK {
				failure.primary = .IO
			} else if !held_metadata_stable(st, parent) {
				failure.primary = .Identity
			}
			break
		}
		part := path[:slash]
		z: [image.MAX_INVENTORY_PATH + 1]u8
		copy(z[:], part)
		name := cstring(raw_data(z[:]))
		before, held, after: posix.stat_t
		if posix.fstatat(current, name, &before, {.SYMLINK_NOFOLLOW}) != .OK {
			failure.primary = .IO
			break
		}
		if !held_metadata_type_valid(before, .Directory) || before.st_uid != posix.geteuid() ||
		   transmute(u16)before.st_mode & 0o022 != 0 ||
		   held_metadata_identity(before).id.device != scope.root.device {
			failure.primary = .Identity
			break
		}
		next := posix.openat(current, name, HELD_METADATA_OPEN_DIR)
		if next < 0 {
			failure.primary = .IO
			break
		}
		if posix.fstat(next, &held) != .OK {
			failure.primary = .IO
		} else if !held_metadata_stable(before, held) {
			failure.primary = .Identity
		} else {
			failure = held_metadata_no_acl(HELD_METADATA_SYSTEM, next)
			if failure == {} do failure = held_metadata_scan(current, part, u64(held.st_ino))
			if failure == {} {
				if posix.fstatat(current, name, &after, {.SYMLINK_NOFOLLOW}) != .OK {
					failure.primary = .IO
				} else if !held_metadata_stable(held, after) {
					failure.primary = .Identity
				}
			}
		}
		if owned && posix.close(current) != .OK do failure.cleanup = .IO
		current, owned = next, true
		if failure != {} do break
		path = path[slash + 1:]
	}
	if owned && posix.close(current) != .OK do failure.cleanup = .IO
	return failure
}

@(private = "file")
held_metadata_fresh_stat :: proc(st: posix.stat_t, scope: Held_Metadata_Scope) -> bool {
	id := held_metadata_identity(st).id
	if !held_metadata_id_valid(id) || id.device != scope.parent.device do return false
	if scope.kind == .Directory do return held_metadata_private_directory(st) && st.st_nlink == 2
	return held_metadata_type_valid(st, .File) && st.st_uid == posix.geteuid() &&
	       transmute(u16)st.st_mode == 0o100600 && st.st_size == 0
}

// Borrow root and parent descriptors, scope, and custody callback state only
// for this call. The caller holds the independent lease throughout, including
// subsequent use. On success the caller owns fd and the fixed creation pin.
// The parent can already contain siblings. The owner authorizes that namespace
// under the lease; creation checks that only the requested entry is added.
@(private)
held_metadata_capture_create :: proc(root_fd, parent_fd: posix.FD, scope: Held_Metadata_Scope,
                                     custody: Held_Metadata_Custody) -> (posix.FD, Held_Metadata_Pin, Held_Metadata_Create_Failure) {
	binding, bound := held_metadata_binding(scope)
	if bound != .None || scope.slot == "" do return -1, {}, {primary = .Pin}
	if custody.current == nil do return -1, {}, {primary = .Authority}
	if err := custody.current(custody.user, scope); err != .None do return -1, {}, {primary = err}
	root, parent: posix.stat_t
	if posix.fstat(root_fd, &root) != .OK || posix.fstat(parent_fd, &parent) != .OK {
		return -1, {}, {primary = .IO}
	}
	if held_metadata_identity(root).id != scope.root || held_metadata_identity(parent).id != scope.parent ||
	   !held_metadata_private_directory(root) || !held_metadata_private_directory(parent) {
		return -1, {}, {primary = .Identity}
	}
	for fd in ([2]posix.FD{root_fd, parent_fd}) {
		if failure := held_metadata_no_acl(HELD_METADATA_SYSTEM, fd); failure != {} {
			return -1, {}, {primary = failure.primary, cleanup = failure.cleanup}
		}
	}
	if failure := held_metadata_parent_route(root_fd, scope, parent); failure != {} {
		return -1, {}, {primary = failure.primary, cleanup = failure.cleanup}
	}
	siblings: [dynamic]Held_Metadata_Sibling
	defer delete(siblings)
	if failure := held_metadata_scan(parent_fd, "", 0, &siblings); failure != {} {
		return -1, {}, {primary = failure.primary, cleanup = failure.cleanup}
	}
	held_metadata_sort_siblings(siblings[:])
	if err := custody.current(custody.user, scope); err != .None do return -1, {}, {primary = err}
	root_now, parent_now: posix.stat_t
	if posix.fstat(root_fd, &root_now) != .OK || posix.fstat(parent_fd, &parent_now) != .OK {
		return -1, {}, {primary = .IO}
	}
	if !held_metadata_stable(root, root_now) || !held_metadata_stable(parent, parent_now) {
		return -1, {}, {primary = .Identity}
	}

	leaf := scope.slot[strings.last_index_byte(scope.slot, '/') + 1:]
	z: [image.MAX_INVENTORY_PATH + 1]u8
	copy(z[:], leaf)
	name := cstring(raw_data(z[:]))

	// No adoption or retry after a failed exclusive operation. For mkdirat
	// the first no-follow lookup follows immediately, before any other work.
	named_before, parent_after: posix.stat_t
	fd: posix.FD
	if scope.kind == .Directory {
		if posix.mkdirat(parent_fd, name, transmute(posix.mode_t)u16(0o700)) != .OK {
			if posix.errno() == .EEXIST do return -1, {}, {primary = .Identity}
			return -1, {}, {primary = .IO, entry_may_exist = true}
		}
		if posix.fstatat(parent_fd, name, &named_before, {.SYMLINK_NOFOLLOW}) != .OK {
			return -1, {}, {primary = .IO, entry_may_exist = true}
		}
		if !held_metadata_fresh_stat(named_before, scope) {
			return -1, {}, {primary = .Identity, entry_may_exist = true}
		}
		if posix.fstat(parent_fd, &parent_after) != .OK {
			return -1, {}, {primary = .IO, entry_may_exist = true}
		}
		fd = posix.openat(parent_fd, name, HELD_METADATA_OPEN_DIR)
	} else {
		fd = posix.openat(parent_fd, name, {.CREAT, .EXCL, .RDWR, .NOFOLLOW, .CLOEXEC, .NONBLOCK},
		                  transmute(posix.mode_t)u16(0o600))
		if fd < 0 && posix.errno() == .EEXIST do return -1, {}, {primary = .Identity}
	}
	if fd < 0 do return -1, {}, {primary = .IO, entry_may_exist = true}

	held: posix.stat_t
	stamp: Held_Metadata_Stamp
	failure: Held_Metadata_Failure
	if scope.kind == .File && posix.fstat(parent_fd, &parent_after) != .OK {
		failure.primary = .IO
	} else {
		held, stamp, failure = held_metadata_capture_created(root_fd, parent_fd, fd, name, leaf,
			scope, custody, root, parent, parent_after, named_before, siblings[:])
	}
	if failure != {} {
		if posix.close(fd) != .OK do failure.cleanup = .IO
		return -1, {}, {failure.primary, failure.cleanup, true}
	}
	return fd, {binding, held_metadata_identity(held), stamp}, {}
}

// This file-local inspection is reachable only after successful exclusive
// creation. It cannot issue a creation pin.
@(private = "file")
held_metadata_capture_created :: proc(root_fd, parent_fd, fd: posix.FD, name: cstring, leaf: string,
                                      scope: Held_Metadata_Scope, custody: Held_Metadata_Custody,
                                      root, parent, parent_after, named_before: posix.stat_t,
                                      siblings: []Held_Metadata_Sibling) -> (posix.stat_t, Held_Metadata_Stamp, Held_Metadata_Failure) {
	held, named, parent_now: posix.stat_t
	if posix.fstat(fd, &held) != .OK ||
	   posix.fstatat(parent_fd, name, &named, {.SYMLINK_NOFOLLOW}) != .OK ||
	   posix.fstat(parent_fd, &parent_now) != .OK {
		return {}, {}, {primary = .IO}
	}
	if !held_metadata_fresh_stat(held, scope) || !held_metadata_stable(held, named) ||
	   !held_metadata_stable(parent_after, parent_now) ||
	   (scope.kind == .Directory && !held_metadata_stable(held, named_before)) {
		return {}, {}, {primary = .Identity}
	}

	directories: u64
	for sibling in siblings {
		if transmute(u16)sibling.stat.st_mode & 0o170000 == 0o040000 do directories += 1
	}
	if !held_metadata_parent_links(u64(parent.st_nlink), u64(parent_after.st_nlink),
		u64(len(siblings)), directories, scope.kind) {
		return {}, {}, {primary = .Identity}
	}
	// Size, times and the validated count may change only at creation.
	normalized := parent_after
	normalized.st_size = parent.st_size
	normalized.st_mtim = parent.st_mtim
	normalized.st_ctim = parent.st_ctim
	normalized.st_nlink = parent.st_nlink
	if !held_metadata_stable(parent, normalized) do return {}, {}, {primary = .Identity}
	if failure := held_metadata_scan(parent_fd, leaf, u64(held.st_ino)); failure != {} do return {}, {}, failure
	if scope.kind == .Directory {
		if failure := held_metadata_scan(fd, "", 0); failure != {} do return {}, {}, failure
	}
	stamp, _, observed := held_metadata_read(HELD_METADATA_SYSTEM, fd, {mode = .No_Ticket}, nil)
	if observed != {} do return {}, {}, observed
	if err := custody.current(custody.user, scope); err != .None do return {}, {}, {primary = err}
	if failure := held_metadata_parent_route(root_fd, scope, parent_after); failure != {} do return {}, {}, failure
	siblings_after: [dynamic]Held_Metadata_Sibling
	defer delete(siblings_after)
	if failure := held_metadata_scan(parent_fd, leaf, u64(held.st_ino), &siblings_after); failure != {} {
		return {}, {}, failure
	}
	held_metadata_sort_siblings(siblings_after[:])
	if !held_metadata_same_siblings(siblings, siblings_after[:], scope.parent.device) {
		return {}, {}, {primary = .Identity}
	}

	last, last_named, last_parent, last_root: posix.stat_t
	if posix.fstat(fd, &last) != .OK ||
	   posix.fstatat(parent_fd, name, &last_named, {.SYMLINK_NOFOLLOW}) != .OK ||
	   posix.fstat(parent_fd, &last_parent) != .OK ||
	   posix.fstat(root_fd, &last_root) != .OK {
		return {}, {}, {primary = .IO}
	}
	root_expected := parent_after if scope.root == scope.parent else root
	if !held_metadata_stable(held, last) || !held_metadata_stable(last, last_named) ||
	   !held_metadata_stable(parent_after, last_parent) || !held_metadata_stable(root_expected, last_root) {
		return {}, {}, {primary = .Identity}
	}
	return held, stamp, {}
}

@(private = "file")
HELD_METADATA_PROVENANCE :: "com.apple.provenance"
@(private = "file")
HELD_METADATA_PROVENANCE_MAX :: 4096
@(private = "file")
HELD_METADATA_LIST_MAX :: len(HELD_METADATA_PROVENANCE) + 1 + image.MAX_TICKET_ATTRIBUTE_NAME + 1
@(private = "file")
HELD_METADATA_SHOW_COMPRESSION :: i32(0x0020)
@(private = "file")
HELD_METADATA_ENOATTR :: posix.Errno(93)

foreign import held_metadata_libc "system:c"
@(default_calling_convention = "c")
foreign held_metadata_libc {
	@(private = "file", link_name = "acl_get_fd_np")
	held_metadata_acl_get_native :: proc(fd, kind: i32) -> rawptr ---
	@(private = "file", link_name = "acl_get_entry")
	held_metadata_acl_entry_native :: proc(acl: rawptr, which: i32, entry: ^rawptr) -> i32 ---
	@(private = "file", link_name = "acl_free")
	held_metadata_acl_free_native :: proc(acl: rawptr) -> i32 ---
	@(private = "file", link_name = "flistxattr")
	held_metadata_list_native :: proc(fd: i32, buffer: rawptr, size: uint, flags: i32) -> int ---
	@(private = "file", link_name = "fgetxattr")
	held_metadata_get_native :: proc(fd: i32, name: cstring, buffer: rawptr, size: uint, position: u32, flags: i32) -> int ---
}

// Production binds the system reader here. Controlled readers are available
// only to tests and cannot issue a creation pin.
@(private = "file")
Held_Metadata_Reader :: struct {
	user: rawptr,
	acl_get: proc(rawptr, posix.FD) -> (rawptr, posix.Errno),
	acl_entry: proc(rawptr, rawptr) -> (i32, posix.Errno, rawptr),
	acl_free: proc(rawptr, rawptr) -> i32,
	list: proc(rawptr, posix.FD, []u8, i32) -> (int, posix.Errno),
	get: proc(rawptr, posix.FD, cstring, []u8, i32) -> (int, posix.Errno),
}

@(private = "file")
HELD_METADATA_SYSTEM :: Held_Metadata_Reader{
	acl_get = held_metadata_acl_get,
	acl_entry = held_metadata_acl_entry,
	acl_free = held_metadata_acl_free,
	list = held_metadata_list,
	get = held_metadata_get,
}

@(private = "file")
held_metadata_acl_get :: proc(_: rawptr, fd: posix.FD) -> (rawptr, posix.Errno) {
	posix.set_errno(.NONE)
	acl := held_metadata_acl_get_native(i32(fd), 0x100) // ACL_TYPE_EXTENDED
	return acl, posix.errno()
}

@(private = "file")
held_metadata_acl_entry :: proc(_: rawptr, acl: rawptr) -> (i32, posix.Errno, rawptr) {
	entry: rawptr
	posix.set_errno(.NONE)
	status := held_metadata_acl_entry_native(acl, 0, &entry) // ACL_FIRST_ENTRY
	return status, posix.errno(), entry
}

@(private = "file")
held_metadata_acl_free :: proc(_: rawptr, acl: rawptr) -> i32 {
	return held_metadata_acl_free_native(acl)
}

@(private = "file")
held_metadata_list :: proc(_: rawptr, fd: posix.FD, out: []u8, flags: i32) -> (int, posix.Errno) {
	count := held_metadata_list_native(i32(fd), raw_data(out), uint(len(out)), flags)
	return count, posix.errno()
}

@(private = "file")
held_metadata_get :: proc(_: rawptr, fd: posix.FD, name: cstring, out: []u8, flags: i32) -> (int, posix.Errno) {
	count := held_metadata_get_native(i32(fd), name, raw_data(out), uint(len(out)), 0, flags)
	return count, posix.errno()
}

@(private = "file")
held_metadata_no_acl :: proc(reader: Held_Metadata_Reader, fd: posix.FD) -> Held_Metadata_Failure {
	return held_metadata_no_acl_impl(reader, fd, false, nil)
}

@(private = "file")
held_metadata_no_acl_impl :: proc(
	reader: Held_Metadata_Reader, fd: posix.FD, $checked: bool, c: ^Read_Checks,
) -> Held_Metadata_Failure {
	when checked {
		if !read_file_progress(c, 1) do return {primary = .Invalid}
	}
	acl, why := reader.acl_get(reader.user, fd)
	failure: Held_Metadata_Failure
	if acl == nil {
		if why != .ENOENT do return {primary = .IO}
	} else {
		// acl_get already transferred ownership. Always free it once, even
		// if the check after acquisition vetoes the query for an entry.
		when checked {
			if !read_file_progress(c, 0) || !read_file_progress(c, 1) do failure.primary = .Invalid
		}
		if failure.primary == .None {
			status, first_error, entry := reader.acl_entry(reader.user, acl)
			if status == 0 {
				failure.primary = .Metadata
			} else if status != -1 || first_error != .EINVAL || entry != nil {
				failure.primary = .IO
			}
		}
		// Teardown is mandatory after both a veto and a local error.
		if reader.acl_free(reader.user, acl) != 0 do failure.cleanup = .IO
	}
	when checked {
		if failure == {} && !read_file_progress(c, 0) do failure.primary = .Invalid
	}
	return failure
}

@(private = "file")
Held_Metadata_Names :: bit_set[enum {Provenance, Ticket}]

@(private = "file")
held_metadata_read_error :: proc(why: posix.Errno) -> dd.Error {
	return .Metadata if why == .ERANGE || why == HELD_METADATA_ENOATTR else .IO
}

@(private = "file")
held_metadata_names :: proc(reader: Held_Metadata_Reader, fd: posix.FD, ticket: cstring,
                            flags: i32, $checked: bool, c: ^Read_Checks) -> (Held_Metadata_Names, dd.Error) {
	bytes: [HELD_METADATA_LIST_MAX]u8
	when checked {
		if !read_file_progress(c, 1) do return {}, .Invalid
	}
	size, why := reader.list(reader.user, fd, nil, flags)
	if size == -1 do return {}, held_metadata_read_error(why)
	if size < 0 || size > len(bytes) do return {}, .Metadata
	when checked {
		if !read_file_progress(c, 0) || !read_file_progress(c, 1) do return {}, .Invalid
	}
	// Use real storage even when the query returns zero. Fill it with a
	// non-delimiter so an unwritten suffix cannot supply an apparent NUL.
	for &byte in bytes do byte = 0xff
	when checked {
		if !read_file_progress(c, 1) do return {}, .Invalid
	}
	count, read_error := reader.list(reader.user, fd, bytes[:], flags)
	if count == -1 do return {}, held_metadata_read_error(read_error)
	if count != size do return {}, .Metadata
	when checked {
		// One bounded parser block (at most HELD_METADATA_LIST_MAX bytes).
		if !read_file_progress(c, 0) || !read_file_progress(c, 1) do return {}, .Invalid
	}

	names: Held_Metadata_Names
	start := 0
	for byte, i in bytes[:count] {
		if byte != 0 do continue
		name := string(bytes[start:i])
		switch name {
		case HELD_METADATA_PROVENANCE:
			if .Provenance in names do return {}, .Metadata
			names += {.Provenance}
		case string(ticket):
			if name == "" || .Ticket in names do return {}, .Metadata
			names += {.Ticket}
		case: return {}, .Metadata
		}
		start = i + 1
	}
	if start != count do return {}, .Metadata
	when checked {
		if !read_file_progress(c, 0) do return {}, .Invalid
	}
	return names, .None
}

@(private = "file")
held_metadata_read_value :: proc(reader: Held_Metadata_Reader, fd: posix.FD, name: cstring,
                                 out: []u8, present: bool, flags: i32, $checked: bool, c: ^Read_Checks) -> (int, dd.Error) {
	when checked {
		if !read_file_progress(c, 1) do return 0, .Invalid
	}
	size, why := reader.get(reader.user, fd, name, nil, flags)
	if !present && size == -1 && why == HELD_METADATA_ENOATTR {
		when checked {
			if !read_file_progress(c, 0) do return 0, .Invalid
		}
		return 0, .None
	}
	if size == -1 do return 0, held_metadata_read_error(why)
	if !present || size <= 0 || size > len(out) do return 0, .Metadata
	when checked {
		if !read_file_progress(c, 0) || !read_file_progress(c, 1) do return 0, .Invalid
	}
	count, read_error := reader.get(reader.user, fd, name, out[:size], flags)
	if count == -1 do return 0, held_metadata_read_error(read_error)
	if count != size do return 0, .Metadata
	when checked {
		if !read_file_progress(c, 0) || !read_file_progress(c, 1) do return 0, .Invalid
	}
	last, last_error := reader.get(reader.user, fd, name, nil, flags)
	if last == -1 do return 0, held_metadata_read_error(last_error)
	if last != size do return 0, .Metadata
	when checked {
		if !read_file_progress(c, 0) do return 0, .Invalid
	}
	return size, .None
}

@(private = "file")
held_metadata_provenance_stamp :: proc(bytes: []u8) -> Held_Metadata_Stamp {
	if len(bytes) == 0 do return HELD_METADATA_ABSENT
	n := u32(len(bytes))
	length := [4]u8{u8(n), u8(n >> 8), u8(n >> 16), u8(n >> 24)}
	hash: sha2.Context_256
	sha2.init_256(&hash)
	sha2.update(&hash, transmute([]u8)string("NOKO-PROVENANCE\x00"))
	sha2.update(&hash, length[:])
	sha2.update(&hash, bytes)
	stamp := Held_Metadata_Stamp{tag = 2}
	sha2.final(&hash, stamp.digest[:])
	return stamp
}

@(private = "file")
held_metadata_read :: proc(
	reader: Held_Metadata_Reader, fd: posix.FD, slot: Held_Metadata_Ticket_Slot, scratch: ^Held_Metadata_Scratch,
) -> (Held_Metadata_Stamp, Held_Metadata_Ticket_Value, Held_Metadata_Failure) {
	return held_metadata_read_impl(reader, fd, slot, scratch, false, nil)
}

@(private = "file")
held_metadata_read_impl :: proc(
	reader: Held_Metadata_Reader, fd: posix.FD, slot: Held_Metadata_Ticket_Slot,
	scratch: ^Held_Metadata_Scratch, $checked: bool, c: ^Read_Checks,
) -> (Held_Metadata_Stamp, Held_Metadata_Ticket_Value, Held_Metadata_Failure) {
	ticket := slot.name
	name := cstring(raw_data(ticket[:]))
	required := slot.mode == .Required
	if required && scratch == nil do return {}, {}, {primary = .Invalid}

	first, next: [HELD_METADATA_PROVENANCE_MAX]u8
	provenance_length, ticket_length: int
	first_names: Held_Metadata_Names
	for round in 0..<2 {
		if failure := held_metadata_no_acl_impl(reader, fd, checked, c); failure != {} do return {}, {}, failure
		visible, listed := held_metadata_names(reader, fd, name, HELD_METADATA_SHOW_COMPRESSION, checked, c)
		if listed != .None do return {}, {}, {primary = listed}
		ordinary, agreed := held_metadata_names(reader, fd, name, 0, checked, c)
		if agreed != .None do return {}, {}, {primary = agreed}
		if ordinary != visible || (.Ticket in visible) != required || (round != 0 && visible != first_names) {
			return {}, {}, {primary = .Metadata}
		}
		first_names = visible
		provenance := first[:] if round == 0 else next[:]
		length, read := held_metadata_read_value(reader, fd, HELD_METADATA_PROVENANCE, provenance, .Provenance in visible, 0, checked, c)
		if read != .None do return {}, {}, {primary = read}
		if round != 0 {
			if err := held_metadata_equal(first[:provenance_length], next[:length], checked, c); err != .None {
				return {}, {}, {primary = err}
			}
		}
		provenance_length = length

		if slot.mode == .No_Ticket do continue
		// On the first ordinary read retain a baseline. Compare every other
		// view and round byte for byte against it using the second buffer.
		for flags in ([2]i32{0, HELD_METADATA_SHOW_COMPRESSION}) {
			out: []u8
			baseline := round == 0 && flags == 0
			if required && scratch != nil {
				out = scratch.first[:] if baseline else scratch.next[:]
			}
			n, ticket_read := held_metadata_read_value(reader, fd, name, out, required, flags, checked, c)
			if ticket_read != .None do return {}, {}, {primary = ticket_read}
			if baseline {
				ticket_length = n
			} else if required && scratch != nil {
				if err := held_metadata_equal(scratch.first[:ticket_length], scratch.next[:n], checked, c); err != .None {
					return {}, {}, {primary = err}
				}
			}
		}
	}

	when checked {
		if !read_file_progress(c, 1) do return {}, {}, {primary = .Invalid}
	}
	stamp := held_metadata_provenance_stamp(first[:provenance_length])
	when checked {
		if stamp.tag == 2 && stamp.digest == {} do return {}, {}, {primary = .Metadata}
		if !read_file_progress(c, 0) do return {}, {}, {primary = .Invalid}
	}
	value: Held_Metadata_Ticket_Value
	if required && scratch != nil {
		when checked {
			if !read_file_progress(c, 1) do return {}, {}, {primary = .Invalid}
		}
		value.length = u64(ticket_length)
		hash: sha2.Context_256
		sha2.init_256(&hash)
		sha2.update(&hash, scratch.first[:ticket_length])
		sha2.final(&hash, value.digest[:])
		when checked {
			if value.digest == {} do return {}, {}, {primary = .Metadata}
			if !read_file_progress(c, 0) do return {}, {}, {primary = .Invalid}
		}
	}
	when !checked {
		if (stamp.tag == 2 && stamp.digest == {}) || (required && value.digest == {}) {
			return {}, {}, {primary = .Metadata}
		}
	}
	return stamp, value, {}
}

// Both operands together fit in one memory block under the existing caps.
@(private = "file")
held_metadata_equal :: proc(a, b: []u8, $checked: bool, c: ^Read_Checks) -> dd.Error {
	if len(a) != len(b) do return .Metadata
	when checked {
		if !read_file_progress(c, 1) do return .Invalid
	}
	if string(a) != string(b) do return .Metadata
	when checked {
		if !read_file_progress(c, 0) do return .Invalid
	}
	return .None
}

// Test-only syscall bindings and fixtures never issue a creation pin.
when ODIN_TEST {
	@(private)
	Held_Metadata_Test_Reader :: Held_Metadata_Reader
	@(private)
	HELD_METADATA_TEST_LIST_MAX :: HELD_METADATA_LIST_MAX
	@(private)
	HELD_METADATA_TEST_SYSTEM :: HELD_METADATA_SYSTEM
	@(private)
	held_metadata_test_read :: proc(reader: Held_Metadata_Test_Reader, fd: posix.FD, slot: Held_Metadata_Ticket_Slot,
	                                scratch: ^Held_Metadata_Scratch) -> (Held_Metadata_Stamp, Held_Metadata_Ticket_Value, Held_Metadata_Failure) {
		return held_metadata_read(reader, fd, slot, scratch)
	}

	@(private)
	held_metadata_test_reobserve :: proc(
		c: ^Read_Checks, fd: posix.FD, scope: Held_Metadata_Scope, ticket: Held_Metadata_Ticket,
		scratch: ^Held_Metadata_Scratch, reader: Held_Metadata_Test_Reader, $stat: type_of(held_metadata_stat),
	) -> (Held_Metadata_Observation, Held_Metadata_Failure) {
		return held_metadata_reobserve_impl(fd, scope, ticket, scratch, true, c, reader, stat)
	}
}
