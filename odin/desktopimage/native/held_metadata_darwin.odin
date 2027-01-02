package imagenative

import "core:crypto/sha2"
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

@(private)
held_metadata_identity :: proc(st: posix.stat_t) -> Held_Metadata_Identity {
	return {{u64(u32(st.st_dev)), u64(st.st_ino)}, st.st_gen, st.st_birthtimespec}
}

@(private)
held_metadata_stable :: proc(a, b: posix.stat_t) -> bool {
	return held_metadata_identity(a) == held_metadata_identity(b) &&
	       a.st_uid == b.st_uid && a.st_gid == b.st_gid && a.st_mode == b.st_mode &&
	       a.st_nlink == b.st_nlink && a.st_flags == b.st_flags && a.st_size == b.st_size &&
	       a.st_mtim == b.st_mtim && a.st_ctim == b.st_ctim
}

@(private)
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

@(private)
held_metadata_creation_no_acl :: proc(fd: posix.FD, $checked: bool, c: ^Read_Checks) -> Held_Metadata_Failure {
	return held_metadata_no_acl_impl(HELD_METADATA_SYSTEM, fd, checked, c)
}

@(private)
held_metadata_creation_stamp :: proc(fd: posix.FD, $checked: bool, c: ^Read_Checks) -> (Held_Metadata_Stamp, Held_Metadata_Failure) {
	stamp, _, failure := held_metadata_read_impl(HELD_METADATA_SYSTEM, fd, {mode = .No_Ticket}, nil, checked, c)
	return stamp, failure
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
