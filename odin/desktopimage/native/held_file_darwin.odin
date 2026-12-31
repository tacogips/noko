#+vet explicit-allocators

package imagenative

import dd "../../desktopdelivery"
import image ".."
import "core:crypto/sha2"
import "core:mem"
import "core:strings"
import "core:sys/posix"

Held_File_Error :: enum {
	Invalid, None, Bounds, Identity, Volume, Metadata, Mismatch, IO, Allocation, Cleanup,
}

// Optional diagnostic detail for cleanup failures, including a prior denial.
Held_File_Failure :: struct {
	primary, cleanup: Held_File_Error,
}

Held_File_Content :: struct {
	length: u64,
	digest: dd.Digest,
}

@(private)
Held_File_Stamp :: struct {
	id: dd.Root_ID,
	mode: posix.mode_t,
	uid: posix.uid_t,
	gid: posix.gid_t,
	length: posix.off_t,
	links: posix.nlink_t,
	modified, changed, created: posix.timespec,
	flags, generation: u32,
}

// Value snapshot for reobserving the same local node. A ticket's measurement
// is zero when absent; ticket_name and leaf contain zero-padded byte spellings.
Held_File_Pin :: struct {
	parent, id: dd.Root_ID,
	content, ticket: Held_File_Content,
	leaf: [255]u8,
	ticket_name: [image.MAX_TICKET_ATTRIBUTE_NAME]u8,
	stamp: Held_File_Stamp,
	provenance: Held_Metadata_Stamp,
	binding: Held_Metadata_Binding,
	ticket_mode: Held_Metadata_Ticket_Mode,
}

Held_File_Expectation :: union {Held_File_Content, Held_File_Pin}

Held_File_Request :: struct {
	parent_id: dd.Root_ID,
	leaf: string,
	uid: posix.uid_t, // Trusted expected owner of the file.
	mode: u16, // Exact permission bits, without type bits.
	max_length: u64, // Supply the approved bound for the role.
	expected: Held_File_Expectation, // Nil measures bytes without proving original contents.
	metadata_scope: Held_Metadata_Scope, // Trusted issuance scope and exact relative slot.
	metadata_policy: Held_Metadata_Policy,
	creation_pin: ^Held_Metadata_Pin, // Borrowed from the independent owner.
	// Only the owner may authorize a move. Keep the creation scope, and supply
	// the independently checked new parent and leaf above.
	moved: bool,
	ticket: Held_Metadata_Ticket,
	ticket_check: Held_Metadata_Ticket_Check,
	ticket_scratch: ^Held_Metadata_Scratch, // Exclusive borrow for a required ticket.
	retain: bool, // Use false for streaming a DMG or ZIP.
}

// pin owns no resources. A nonempty bytes result has one owner and must be
// released with destroy_held_file. Do not copy an owning result.
Held_File_Observation :: struct {
	pin: Held_File_Pin,
	bytes: []u8,
	allocator: mem.Allocator,
}

@(private)
HELD_SHA256_MAX_BYTES :: (u64(1) << 61) - 1

// The descriptors and request strings borrow for the call. The caller holds
// exclusive custody, pins the parent independently and keeps both FDs live
// without closing/reusing them. The leaf checks the local edge under that
// parent; the caller revalidates ancestors and authority. The allocator must
// outlive retained bytes. Streaming makes no caller-allocator allocations.
observe_held_file :: proc(
	parent_fd, file_fd: posix.FD, request: Held_File_Request, allocator: mem.Allocator,
	failure: ^Held_File_Failure = nil,
) -> (Held_File_Observation, Held_File_Error) {
	return held_file_observe(parent_fd, file_fd, request, "", allocator, failure, false, false, nil, held_file_system_pread)
}

// Use only for the file and exact attribute selected by independent policy.
// The required ticket is measured once, then rechecked against a pinned value.
observe_held_file_with_ticket :: proc(
	parent_fd, file_fd: posix.FD, request: Held_File_Request, ticket_name: string,
	allocator: mem.Allocator, failure: ^Held_File_Failure = nil,
) -> (Held_File_Observation, Held_File_Error) {
	return held_file_observe(parent_fd, file_fd, request, ticket_name, allocator, failure, true, false, nil, held_file_system_pread)
}

destroy_held_file :: proc(observation: ^Held_File_Observation) -> Held_File_Error {
	if observation == nil do return .None
	bytes, allocator := observation.bytes, observation.allocator
	observation^ = {}
	if bytes != nil && delete(bytes, allocator) != .None do return .Cleanup
	return .None
}

@(private)
held_file_cleanup :: proc(primary: Held_File_Error, failure: ^Held_File_Failure) -> Held_File_Error {
	if failure != nil do failure^ = {primary, .Cleanup}
	return .Cleanup
}

@(private)
held_file_stamp :: proc(s: posix.stat_t) -> Held_File_Stamp {
	return {
		id = {u64(u32(s.st_dev)), u64(s.st_ino)},
		mode = s.st_mode, uid = s.st_uid, gid = s.st_gid, length = s.st_size, links = s.st_nlink,
		modified = s.st_mtim, changed = s.st_ctim, created = s.st_birthtimespec,
		flags = s.st_flags, generation = s.st_gen,
	}
}

@(private)
held_file_stat :: proc(fd: posix.FD) -> (Held_File_Stamp, Held_File_Error) {
	return held_file_stat_impl(fd, false, nil)
}

@(private)
held_file_at :: proc(parent_fd: posix.FD, leaf: cstring) -> (Held_File_Stamp, Held_File_Error) {
	return held_file_at_impl(parent_fd, leaf, false, nil)
}

@(private)
held_file_exact_entry :: proc(
	parent_fd: posix.FD, leaf: string, inode: u64, $close_listing: type_of(posix.closedir),
	failure: ^Held_File_Failure = nil,
) -> Held_File_Error {
	return held_file_exact_entry_impl(parent_fd, leaf, inode, close_listing, failure, false, nil)
}

@(private)
held_file_pread :: proc(fd: posix.FD, bytes: []u8, offset: u64) -> (int, Held_File_Error) {
	return held_file_pread_impl(fd, bytes, offset, false, nil, held_file_system_pread)
}

@(private)
held_file_hash :: proc(fd: posix.FD, length: u64, retained: []u8) -> (Held_File_Content, Held_File_Error) {
	return held_file_hash_impl(fd, length, retained, false, nil, held_file_system_pread)
}

@(private)
held_file_stat_impl :: proc(fd: posix.FD, $checked: bool, c: ^Read_Checks) -> (Held_File_Stamp, Held_File_Error) {
	s: posix.stat_t
	when checked { interruptions: int }
	for {
		when checked {
			if !read_file_progress(c, 1) do return {}, .Invalid
		}
		// The edge classifies the returned stamp before its success check.
		if posix.fstat(fd, &s) == .OK do return held_file_stamp(s), .None
		if posix.errno() != .EINTR do return {}, .IO
		when checked {
			if !read_file_interrupted(c, &interruptions) do return {}, .Invalid
		}
	}
}

// Lookup by name can accept alternate case or Unicode normalization on Darwin.
// Require the byte spelling returned by the directory and its actual inode.
// Opening "." creates a fresh enumeration offset and leaves the borrowed FD alone.
@(private)
held_file_exact_entry_impl :: proc(
	parent_fd: posix.FD, leaf: string, inode: u64, $close_listing: type_of(posix.closedir),
	failure: ^Held_File_Failure, $checked: bool, c: ^Read_Checks,
) -> Held_File_Error {
	fd: posix.FD
	when checked { interruptions: int }
	for {
		when checked {
			if !read_file_progress(c, 1) do return .Invalid
		}
		fd = posix.openat(parent_fd, ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
		if fd >= 0 do break
		if posix.errno() != .EINTR do return .IO
		when checked {
			if !read_file_interrupted(c, &interruptions) do return .Invalid
		}
	}

	err := Held_File_Error.None
	dir: posix.DIR
	when checked {
		if !read_file_progress(c, 0) do err = .Invalid
		interruptions = 0
	}
	for err == .None {
		when checked {
			if !read_file_progress(c, 1) {
				err = .Invalid
				break
			}
		}
		dir = posix.fdopendir(fd)
		if dir != nil do break
		if posix.errno() != .EINTR {
			err = .IO
			break
		}
		when checked {
			if !read_file_interrupted(c, &interruptions) do err = .Invalid
		}
	}
	if dir == nil {
		if posix.close(fd) != .OK do return held_file_cleanup(err, failure)
		return err
	}

	when checked {
		if !read_file_progress(c, 0) do err = .Invalid
		interruptions = 0
	}
	found := false
	for err == .None {
		when checked {
			if !read_file_progress(c, 1) {
				err = .Invalid
				break
			}
		}
		posix.errno(.NONE)
		entry := posix.readdir(dir)
		if entry == nil {
			why := posix.errno()
			if why == .EINTR {
				when checked {
					if !read_file_interrupted(c, &interruptions) do err = .Invalid
				}
				continue
			}
			if why != .NONE {
				err = .IO
			} else if !found {
				err = .Identity
			}
			break
		}
		n := int(entry.d_namelen)
		if n <= 0 || n >= len(entry.d_name) ||
		   int(entry.d_reclen) <= int(offset_of(posix.dirent, d_name)) + n || entry.d_name[n] != 0 {
			err = .IO
			break
		}
		exact := string(entry.d_name[:n]) == leaf
		same_inode := u64(entry.d_ino) == inode
		if exact || same_inode {
			if found || !exact || !same_inode {
				err = .Identity
				break
			}
			found = true
		}
		when checked {
			interruptions = 0
			if !read_file_progress(c, 0) do err = .Invalid
		}
	}
	if close_listing(dir) != .OK do return held_file_cleanup(err, failure)
	when checked {
		if err == .None && !read_file_progress(c, 0) do return .Invalid
	}
	return err
}

@(private)
held_file_at_impl :: proc(
	parent_fd: posix.FD, leaf: cstring, $checked: bool, c: ^Read_Checks,
) -> (Held_File_Stamp, Held_File_Error) {
	s: posix.stat_t
	when checked { interruptions: int }
	for {
		when checked {
			if !read_file_progress(c, 1) do return {}, .Invalid
		}
		if posix.fstatat(parent_fd, leaf, &s, {.SYMLINK_NOFOLLOW}) == .OK {
			when checked {
				if !read_file_progress(c, 0) do return {}, .Invalid
			}
			return held_file_stamp(s), .None
		}
		#partial switch posix.errno() {
		case .EINTR:
			when checked {
				if !read_file_interrupted(c, &interruptions) do return {}, .Invalid
			}
		case .ENOENT, .ENOTDIR: return {}, .Identity
		case: return {}, .IO
		}
	}
}

@(private)
held_file_edge :: proc(
	parent_fd, file_fd: posix.FD, request: Held_File_Request, leaf: cstring,
	failure: ^Held_File_Failure, $checked: bool, c: ^Read_Checks,
) -> (Held_File_Stamp, Held_File_Stamp, Held_File_Error) {
	parent, err := held_file_stat_impl(parent_fd, checked, c)
	if err != .None do return {}, {}, err
	if !posix.S_ISDIR(parent.mode) || parent.id != request.parent_id do return {}, {}, .Identity
	when checked {
		if !read_file_progress(c, 0) do return {}, {}, .Invalid
	}

	file, read := held_file_stat_impl(file_fd, checked, c)
	if read != .None do return {}, {}, read
	if file.id.device != parent.id.device do return {}, {}, .Volume
	if parent.flags != 0 || file.flags != 0 do return {}, {}, .Metadata
	if file.id.inode == 0 || !posix.S_ISREG(file.mode) || file.links != 1 {
		return {}, {}, .Identity
	}
	if file.mode != posix.S_IFREG | transmute(posix.mode_t)request.mode || file.uid != request.uid {
		return {}, {}, .Metadata
	}
	when checked {
		if !read_file_progress(c, 0) do return {}, {}, .Invalid
	}
	if exact := held_file_exact_entry_impl(parent_fd, request.leaf, file.id.inode, posix.closedir, failure, checked, c); exact != .None {
		return {}, {}, exact
	}
	named, looked := held_file_at_impl(parent_fd, leaf, checked, c)
	if looked != .None do return {}, {}, looked
	current, file_checked := held_file_stat_impl(file_fd, checked, c)
	if file_checked != .None do return {}, {}, file_checked
	when checked {
		if !read_file_progress(c, 0) do return {}, {}, .Invalid
	}
	parent_now, parent_checked := held_file_stat_impl(parent_fd, checked, c)
	if parent_checked != .None do return {}, {}, parent_checked
	if named != file || current != file || parent_now != parent do return {}, {}, .Identity
	return parent, file, .None
}

@(private)
held_file_system_pread :: proc(_: rawptr, fd: posix.FD, bytes: []u8, offset: u64) -> (int, posix.Errno) {
	n := posix.pread(fd, raw_data(bytes), uint(len(bytes)), posix.off_t(offset))
	return n, posix.errno() if n < 0 else .NONE
}

// The hash loop classifies early EOF and a nonempty probe before checking
// successful returns. Other users keep the original uninstrumented semantics.
@(private)
held_file_pread_impl :: proc(
	fd: posix.FD, bytes: []u8, offset: u64, $checked: bool, c: ^Read_Checks,
	$pread: type_of(held_file_system_pread),
) -> (int, Held_File_Error) {
	when checked { interruptions: int }
	data: rawptr
	for {
		when checked {
			if !read_file_progress(c, 1) do return 0, .Invalid
			data = c.data
		}
		n, why := pread(data, fd, bytes, offset)
		if n >= 0 && n <= len(bytes) do return n, .None
		if n >= 0 || why != .EINTR do return 0, .IO
		when checked {
			if !read_file_interrupted(c, &interruptions) do return 0, .Invalid
		}
	}
}

@(private)
held_file_hash_impl :: proc(
	fd: posix.FD, length: u64, retained: []u8, $checked: bool, c: ^Read_Checks,
	$pread: type_of(held_file_system_pread),
) -> (Held_File_Content, Held_File_Error) {
	when checked {
		if length == 0 || length > HELD_SHA256_MAX_BYTES ||
		   (retained != nil && u64(len(retained)) != length) {
			return {}, .Bounds
		}
	}
	scratch: [64 * 1024]u8
	hash: sha2.Context_256
	sha2.init_256(&hash)
	for offset: u64 = 0; offset < length; {
		count := int(min(length - offset, u64(len(scratch))))
		when checked {
			count = min(count, int(READ_FILE_BYTE_LIMIT - offset % READ_FILE_BYTE_LIMIT))
		}
		block := scratch[:count]
		if retained != nil do block = retained[int(offset):][:count]
		n, err := held_file_pread_impl(fd, block, offset, checked, c, pread)
		if err != .None do return {}, err
		if n == 0 do return {}, .Identity
		when checked {
			if !read_file_progress(c, 0) || !read_file_progress(c, 1) do return {}, .Invalid
		}
		sha2.update(&hash, block[:n])
		offset += u64(n)
		when checked {
			if !read_file_progress(c, 0, offset < length && offset % READ_FILE_BYTE_LIMIT == 0) {
				return {}, .Invalid
			}
		}
	}
	extra, err := held_file_pread_impl(fd, scratch[:1], length, checked, c, pread)
	if err != .None do return {}, err
	if extra != 0 do return {}, .Identity
	when checked {
		if !read_file_progress(c, 0) do return {}, .Invalid
	}
	content := Held_File_Content{length = length}
	sha2.final(&hash, content.digest[:])
	when checked {
		if !read_file_progress(c, 0) do return {}, .Invalid
	}
	return content, .None
}

@(private)
held_file_metadata_error :: proc(err: dd.Error) -> Held_File_Error {
	#partial switch err {
	case .None: return .None
	case .Pin, .Invalid: return .Invalid
	case .Identity: return .Identity
	case .Metadata: return .Metadata
	case: return .IO
	}
}

@(private)
held_file_check_edge :: proc(
	parent_fd, file_fd: posix.FD, request: Held_File_Request, name: cstring,
	parent, file: Held_File_Stamp, failure: ^Held_File_Failure, $checked: bool, c: ^Read_Checks,
) -> Held_File_Error {
	parent_now, file_now, edge_err := held_file_edge(parent_fd, file_fd, request, name, failure, checked, c)
	if edge_err != .None do return edge_err
	if parent_now != parent || file_now != file do return .Identity
	when checked {
		if !read_file_progress(c, 0) do return .Invalid
	}
	return .None
}

@(private)
held_file_read_metadata :: proc(
	fd: posix.FD, request: Held_File_Request, file: Held_File_Stamp, failure: ^Held_File_Failure,
	$checked: bool, c: ^Read_Checks,
) -> (Held_Metadata_Observation, Held_File_Error) {
	when checked {
		// The metadata reader has no progress argument yet. Bracket the entire
		// observation, including its internal ACL, xattr and ticket rounds.
		if !read_file_progress(c, 1) do return {}, .Invalid
	}
	observed, err := held_metadata_reobserve(fd, request.metadata_scope, request.ticket, request.ticket_scratch)
	primary := held_file_metadata_error(err.primary)
	if err.cleanup != .None do return {}, held_file_cleanup(primary, failure)
	if primary != .None do return {}, primary
	if observed.identity != (Held_Metadata_Identity{file.id, file.generation, file.created}) {
		return {}, .Identity
	}
	when checked {
		if !read_file_progress(c, 0) do return {}, .Invalid
	}
	return observed, .None
}

@(private)
held_file_observe :: proc(
	parent_fd, file_fd: posix.FD, request: Held_File_Request, ticket_name: string,
	allocator: mem.Allocator, failure: ^Held_File_Failure, $ticket: bool,
	$checked: bool, c: ^Read_Checks,
	$pread: type_of(held_file_system_pread),
) -> (Held_File_Observation, Held_File_Error) {
	if failure != nil do failure^ = {}
	when ticket {
		if request.ticket.mode != .Required do return {}, .Invalid
		when checked {
			if len(ticket_name) != len(request.ticket.name) do return {}, .Invalid
			if len(ticket_name) > image.MAX_TICKET_ATTRIBUTE_NAME {
				equal, outcome := read_equal(c, transmute([]u8)ticket_name, transmute([]u8)request.ticket.name)
				if engine_bad(outcome) || !equal do return {}, .Invalid
			} else if ticket_name != request.ticket.name {
				return {}, .Invalid
			}
		} else {
			if ticket_name != request.ticket.name do return {}, .Invalid
		}
		if _, full := request.expected.(Held_File_Pin); full && request.ticket_check.mode != .Pinned {
			return {}, .Invalid
		}
	} else {
		if request.ticket.mode == .Required do return {}, .Invalid
	}
	observation, err := observe_held_file_impl(parent_fd, file_fd, request, allocator, failure, checked, c, pread)
	when checked {
		if err == .Cleanup && c != nil && c.stopped {
			// The caller observes the saved outcome before mapping the placeholder.
			_ = read_stop(c, {.Unknown, .IO, .IO})
		}
	}
	return observation, err
}

@(private)
observe_held_file_impl :: proc(
	parent_fd, file_fd: posix.FD, request: Held_File_Request,
	allocator: mem.Allocator, failure: ^Held_File_Failure, $checked: bool, c: ^Read_Checks,
	$pread: type_of(held_file_system_pread),
) -> (Held_File_Observation, Held_File_Error) {
	if parent_fd < 0 || file_fd < 0 || request.parent_id.device == 0 ||
	   request.parent_id.inode == 0 || len(request.leaf) == 0 || len(request.leaf) > 255 ||
	   request.leaf == "." || request.leaf == ".." || strings.index_byte(request.leaf, '/') >= 0 ||
	   strings.index_byte(request.leaf, 0) >= 0 || request.mode > 0o777 {
		return {}, .Invalid
	}
	if request.max_length == 0 || request.max_length > HELD_SHA256_MAX_BYTES ||
	   (request.retain && request.max_length > dd.MAX_IMAGE_BYTES) {
		return {}, .Bounds
	}
	if request.retain && allocator.procedure == nil do return {}, .Invalid

	leaf: [256]u8
	copy(leaf[:], request.leaf)
	name := cstring(raw_data(leaf[:]))
	parent, file, err := held_file_edge(parent_fd, file_fd, request, name, failure, checked, c)
	if err != .None do return {}, err
	if file.length <= 0 || u64(file.length) > request.max_length do return {}, .Bounds
	when checked {
		if !read_file_progress(c, 0) do return {}, .Invalid
	}

	scope := request.metadata_scope
	if scope.kind != .File do return {}, .Invalid
	when checked {
		if len(scope.slot) > image.MAX_INVENTORY_PATH do return {}, .Invalid
	}
	issuance_leaf := scope.slot[strings.last_index_byte(scope.slot, '/') + 1:]
	if request.moved {
		if request.metadata_policy != .Creation_Pin do return {}, .Invalid
		// A move cannot change the spelling of a policy-selected ticket host.
		if request.ticket.mode != .No_Ticket && issuance_leaf != request.leaf do return {}, .Invalid
	} else if scope.parent != parent.id || issuance_leaf != request.leaf {
		return {}, .Invalid
	}
	metadata, measured := held_file_read_metadata(file_fd, request, file, failure, checked, c)
	if measured != .None do return {}, measured
	if checked := held_file_check_edge(parent_fd, file_fd, request, name, parent, file, failure, checked, c); checked != .None {
		return {}, checked
	}

	pin := Held_File_Pin{
		parent = parent.id, id = file.id, stamp = file, provenance = metadata.stamp,
		binding = metadata.binding, ticket_mode = metadata.ticket.mode,
		ticket = {metadata.value.length, metadata.value.digest},
	}
	copy(pin.leaf[:], request.leaf)
	copy(pin.ticket_name[:], metadata.ticket.name[:])

	wanted: Held_File_Content
	#partial switch expected in request.expected {
	case Held_File_Content:
		wanted = expected
	case Held_File_Pin:
		custody := expected
		custody.content = {}
		if custody != pin do return {}, .Mismatch
		wanted = expected.content
	}
	if verified := held_metadata_compare(&metadata, scope, file.id, request.metadata_policy,
	                                    request.creation_pin, request.ticket, request.ticket_check); verified != .None {
		return {}, held_file_metadata_error(verified)
	}
	if request.expected != nil && (wanted.length != u64(file.length) || wanted.digest == {}) {
		return {}, .Mismatch
	}

	working: Held_File_Observation
	if request.retain {
		when checked {
			if !read_file_progress(c, 1) do return {}, .Invalid
		}
		// The retained role bound fits int on Darwin. Publish the exact
		// allocation size so either the unwind or the caller frees it once.
		bytes, allocated := make([]u8, int(file.length), allocator)
		if allocated != .None do return {}, .Allocation
		working.bytes, working.allocator = bytes, allocator
	}
	when checked {
		if request.retain && !read_file_progress(c, 0) do err = .Invalid
	}
	if err == .None {
		pin.content, err = held_file_hash_impl(file_fd, u64(file.length), working.bytes, checked, c, pread)
	}
	if err == .None {
		err = held_file_check_edge(parent_fd, file_fd, request, name, parent, file, failure, checked, c)
	}
	if err == .None {
		metadata_after: Held_Metadata_Observation
		metadata_after, err = held_file_read_metadata(file_fd, request, file, failure, checked, c)
		if err == .None && metadata_after != metadata do err = .Metadata
	}
	if err == .None {
		err = held_file_check_edge(parent_fd, file_fd, request, name, parent, file, failure, checked, c)
	}
	if err == .None && request.expected != nil && wanted != pin.content do err = .Mismatch
	when checked {
		if err == .None && !read_file_progress(c, 0) do err = .Invalid
	}
	if err != .None {
		if destroy_held_file(&working) != .None && err != .Cleanup do return {}, held_file_cleanup(err, failure)
		return {}, err
	}
	working.pin = pin
	return working, .None
}
