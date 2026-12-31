#+vet explicit-allocators

package imagenative

import dd "../../desktopdelivery"
import "core:crypto/sha2"
import "core:mem"
import "core:strings"
import "core:sys/posix"

Held_File_Error :: enum {
	Invalid, None, Bounds, Identity, Volume, Metadata, Mismatch, IO, Allocation, Cleanup,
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
	ticket_name: [HELD_FILE_TICKET_NAME_MAX]u8,
	stamp: Held_File_Stamp,
}

Held_File_Expectation :: union {Held_File_Content, Held_File_Pin}

Held_File_Request :: struct {
	parent_id: dd.Root_ID,
	leaf: string,
	uid: posix.uid_t, // Trusted expected owner of the file.
	mode: u16, // Exact permission bits, without type bits.
	max_length: u64, // Supply the approved bound for the role.
	expected: Held_File_Expectation, // Nil for initial observation.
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
) -> (Held_File_Observation, Held_File_Error) {
	return observe_held_file_impl(parent_fd, file_fd, request, "", allocator)
}

// Use only when the independently approved layout selects this file and
// exact ticket attribute. The name borrows for the call; the pin copies it.
// The attribute must be present, alone, nonempty and within the record bound.
observe_held_file_with_ticket :: proc(
	parent_fd, file_fd: posix.FD, request: Held_File_Request, ticket_name: string,
	allocator: mem.Allocator,
) -> (Held_File_Observation, Held_File_Error) {
	if len(ticket_name) == 0 || len(ticket_name) > HELD_FILE_TICKET_NAME_MAX ||
	   strings.index_byte(ticket_name, 0) >= 0 {
		return {}, .Invalid
	}
	return observe_held_file_impl(parent_fd, file_fd, request, ticket_name, allocator)
}

destroy_held_file :: proc(observation: ^Held_File_Observation) -> Held_File_Error {
	if observation == nil do return .None
	bytes, allocator := observation.bytes, observation.allocator
	observation^ = {}
	if bytes != nil && delete(bytes, allocator) != .None do return .Cleanup
	return .None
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
	s: posix.stat_t
	for {
		if posix.fstat(fd, &s) == .OK do return held_file_stamp(s), .None
		if posix.errno() != .EINTR do return {}, .IO
	}
}

// Lookup by name can accept alternate case or Unicode normalization on Darwin.
// Require the byte spelling returned by the directory and its actual inode.
// Opening "." creates a fresh enumeration offset and leaves the borrowed FD alone.
@(private)
held_file_exact_entry :: proc(
	parent_fd: posix.FD, leaf: string, inode: u64, $close_listing: type_of(posix.closedir),
) -> Held_File_Error {
	fd: posix.FD
	for {
		fd = posix.openat(parent_fd, ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
		if fd >= 0 do break
		if posix.errno() != .EINTR do return .IO
	}
	dir: posix.DIR
	for {
		dir = posix.fdopendir(fd)
		if dir != nil do break
		if posix.errno() == .EINTR do continue
		if posix.close(fd) != .OK do return .Cleanup
		return .IO
	}
	err := Held_File_Error.Identity
	for {
		posix.errno(.NONE)
		entry := posix.readdir(dir)
		if entry == nil {
			why := posix.errno()
			if why == .EINTR do continue
			if why != .NONE do err = .IO
			break
		}
		n := int(entry.d_namelen)
		if n <= 0 || n >= len(entry.d_name) {
			err = .IO
			break
		}
		if n != len(leaf) do continue
		if string(transmute([]u8)entry.d_name[:n]) != leaf do continue
		if u64(entry.d_ino) == inode do err = .None
		break
	}
	if close_listing(dir) != .OK do return .Cleanup
	return err
}

@(private)
held_file_at :: proc(parent_fd: posix.FD, leaf: cstring) -> (Held_File_Stamp, Held_File_Error) {
	s: posix.stat_t
	for {
		if posix.fstatat(parent_fd, leaf, &s, {.SYMLINK_NOFOLLOW}) == .OK {
			return held_file_stamp(s), .None
		}
		#partial switch posix.errno() {
		case .EINTR: continue
		case .ENOENT, .ENOTDIR: return {}, .Identity
		case: return {}, .IO
		}
	}
}

@(private)
held_file_edge :: proc(
	parent_fd, file_fd: posix.FD, request: Held_File_Request, leaf: cstring,
) -> (Held_File_Stamp, Held_File_Stamp, Held_File_Error) {
	parent, err := held_file_stat(parent_fd)
	if err != .None do return {}, {}, err
	if !posix.S_ISDIR(parent.mode) || parent.id != request.parent_id do return {}, {}, .Identity

	file, read := held_file_stat(file_fd)
	if read != .None do return {}, {}, read
	if file.id.device != parent.id.device do return {}, {}, .Volume
	if file.id.inode == 0 || !posix.S_ISREG(file.mode) || file.links != 1 {
		return {}, {}, .Identity
	}
	if file.mode != posix.S_IFREG | transmute(posix.mode_t)request.mode || file.uid != request.uid {
		return {}, {}, .Metadata
	}
	if exact := held_file_exact_entry(parent_fd, request.leaf, file.id.inode, posix.closedir); exact != .None {
		return {}, {}, exact
	}
	named, looked := held_file_at(parent_fd, leaf)
	if looked != .None do return {}, {}, looked
	current, file_checked := held_file_stat(file_fd)
	if file_checked != .None do return {}, {}, file_checked
	parent_now, parent_checked := held_file_stat(parent_fd)
	if parent_checked != .None do return {}, {}, parent_checked
	if named != file || current != file || parent_now != parent do return {}, {}, .Identity
	return parent, file, .None
}

@(private)
held_file_pread :: proc(fd: posix.FD, bytes: []u8, offset: u64) -> (int, Held_File_Error) {
	for {
		n := posix.pread(fd, raw_data(bytes), uint(len(bytes)), posix.off_t(offset))
		if n >= 0 && n <= len(bytes) do return n, .None
		if n >= 0 || posix.errno() != .EINTR do return 0, .IO
	}
}

@(private)
held_file_hash :: proc(fd: posix.FD, length: u64, retained: []u8) -> (Held_File_Content, Held_File_Error) {
	scratch: [64 * 1024]u8
	hash: sha2.Context_256
	sha2.init_256(&hash)
	for offset: u64 = 0; offset < length; {
		count := int(min(length - offset, u64(len(scratch))))
		block := scratch[:count]
		if retained != nil do block = retained[int(offset):][:count]
		n, err := held_file_pread(fd, block, offset)
		if err != .None do return {}, err
		if n == 0 do return {}, .Identity
		sha2.update(&hash, block[:n])
		offset += u64(n)
	}
	extra, err := held_file_pread(fd, scratch[:1], length)
	if err != .None do return {}, err
	if extra != 0 do return {}, .Identity
	content := Held_File_Content{length = length}
	sha2.final(&hash, content.digest[:])
	return content, .None
}

@(private)
observe_held_file_impl :: proc(
	parent_fd, file_fd: posix.FD, request: Held_File_Request, ticket: string,
	allocator: mem.Allocator,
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
	parent, file, err := held_file_edge(parent_fd, file_fd, request, name)
	if err != .None do return {}, err
	if file.length <= 0 || u64(file.length) > request.max_length do return {}, .Bounds
	pin := Held_File_Pin{parent = parent.id, id = file.id, stamp = file}
	copy(pin.leaf[:], request.leaf)
	copy(pin.ticket_name[:], ticket)
	pin.ticket, err = held_file_metadata(file_fd, ticket)
	if err != .None do return {}, err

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
	if request.expected != nil && (wanted.length != u64(file.length) || wanted.digest == {}) {
		return {}, .Mismatch
	}

	working: Held_File_Observation
	if request.retain {
		bytes, allocated := make([]u8, int(file.length), allocator)
		if allocated != .None do return {}, .Allocation
		working.bytes, working.allocator = bytes, allocator
	}
	pin.content, err = held_file_hash(file_fd, u64(file.length), working.bytes)
	if err == .None {
		ticket_after: Held_File_Content
		ticket_after, err = held_file_metadata(file_fd, ticket)
		if err == .None && ticket_after != pin.ticket do err = .Metadata
	}
	if err == .None {
		parent_after, file_after, checked := held_file_edge(parent_fd, file_fd, request, name)
		err = checked
		if err == .None && (parent_after != parent || file_after != file) do err = .Identity
	}
	if err == .None && request.expected != nil && wanted != pin.content do err = .Mismatch
	if err != .None {
		if destroy_held_file(&working) != .None do return {}, .Cleanup
		return {}, err
	}
	working.pin = pin
	return working, .None
}
