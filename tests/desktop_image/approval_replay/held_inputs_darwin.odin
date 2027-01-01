#+vet explicit-allocators

package main

import "core:c"
import "core:mem"
import "core:slice"
import "core:sys/posix"
import dd "../../../odin/desktopdelivery"

// Borrows the parent, checked manifest entries and independent pin for this
// call. The caller keeps the manifest bytes and the pin immutable. Every
// invocation observes the directory anew. Rows and descriptors stay local.
@(private)
validate_retained_inputs :: proc(
	parent: posix.FD, directory: string, entries: []Entry, pin: ^Pin, allocator: mem.Allocator,
) -> Result {
	if issue := validate_manifest_pin(pin); issue.err != .None do return {first = issue}
	limits := pin.limits
	if limits.trace_bytes >= u64(max(int)) {
		return {first = manifest_issue(.Bounds, "Manifest_Pin", "trace_bytes")}
	}
	if limits.trace_rows > u64(max(int) / size_of(Row)) {
		return {first = manifest_issue(.Bounds, "Manifest_Pin", "trace_rows")}
	}
	if len(entries) != limits.count {
		return {first = manifest_issue(.Membership, "Manifest_Order", "count")}
	}
	for entry, index in entries {
		if entry.bytes == 0 || entry.rows == 0 {
			field := "bytes" if entry.bytes == 0 else "rows"
			return {first = manifest_issue(.Invalid, "Manifest_Order", field, index)}
		}
		if entry.bytes > limits.trace_bytes {
			return {first = manifest_issue(.Bounds, "Manifest_Order", "trace_bytes", index)}
		}
		if entry.rows > limits.trace_rows {
			return {first = manifest_issue(.Bounds, "Manifest_Order", "trace_rows", index)}
		}
	}
	if issue := check_manifest_entries(entries, pin); issue.err != .None do return {first = issue}
	return observe_retained_inputs(parent, directory, entries, limits, allocator)
}

@(private = "file")
retained_record :: proc(result: ^Result, issue: Issue) {
	if issue.err != .None && result.first.err == .None do result.first = issue
}

@(private)
retained_cleanup :: proc(result: ^Result, ok: bool, stage, field: string, index: int = -1) {
	if ok do return
	issue := manifest_issue(.IO, stage, field, index)
	if result.cleanup.err == .None do result.cleanup = issue
	retained_record(result, issue)
}

@(private)
retained_close :: proc(result: ^Result, fd: posix.FD, stage: string, index: int = -1) {
	// The descriptor number cannot safely be reused or closed again on error.
	retained_cleanup(result, posix.close(fd) == .OK, stage, "fd", index)
}

// The production caller establishes exact manifest agreement first. This
// walk requires 1..APPROVAL_DIRECTED_COUNT unique valid leaves, positive
// bytes and rows bounded by the reviewed trace limits, and a known trace
// window. Private tests can exercise it with a subset of that capacity.
@(private)
observe_retained_inputs :: proc(
	parent: posix.FD, directory: string, entries: []Entry, limits: Limits, allocator: mem.Allocator,
) -> Result {
	if allocator.procedure == nil {
		return {first = manifest_issue(.Allocation, "Retained_Inventory", "stamps")}
	}
	dir := Retained_Directory{parent = parent, fd = -1}
	result := Result{first = manifest_issue(retained_directory_open(&dir, directory), "Retained_Directory", "name")}
	if result.first.err == .None {
		result = retained_walk(&dir, directory, entries, limits, allocator)
	}
	if dir.fd >= 0 do retained_close(&result, dir.fd, "Retained_Close_Directory")
	if result.first.err == .None && result.cleanup.err == .None do return {matched = true}
	return result
}

@(private = "file")
retained_walk :: proc(
	dir: ^Retained_Directory, directory: string, entries: []Entry, limits: Limits, allocator: mem.Allocator,
) -> Result {
	// Preflight bounds the entry count and the trace maxima.
	bytes := len(entries) * size_of(Retained_Stamp)
	storage, allocation := mem.alloc_bytes_non_zeroed(bytes, align_of(Retained_Stamp), allocator)
	if !retained_storage_ok(storage, allocation, bytes, align_of(Retained_Stamp)) {
		result := Result{first = manifest_issue(.Allocation, "Retained_Inventory", "stamps")}
		retained_release(&result, storage, allocator, "Retained_Inventory", "stamps")
		return result
	}
	stamps := mem.slice_data_cast([]Retained_Stamp, storage)
	trace_limit := int(limits.trace_bytes)
	result := retained_scan(dir, entries, stamps, trace_limit, true)
	retained_record(&result, manifest_issue(retained_directory_check(dir), "Retained_Inventory", "directory"))
	if result.first.err == .None {
		for entry, index in entries {
			result = retained_validate_file(dir, entry, stamps[index], index, limits, allocator)
			if result.first.err != .None do break
		}
	}
	if result.first.err == .None {
		result = retained_scan(dir, entries, stamps, trace_limit, false)
		retained_record(&result, manifest_issue(retained_spelling(dir.fd, directory), "Retained_Final_Directory", "name"))
	}
	retained_record(&result, manifest_issue(retained_directory_check(dir), "Retained_Final_Directory", "stamp"))
	retained_release(&result, storage, allocator, "Retained_Inventory", "stamps")
	return result
}

@(private = "file")
retained_storage_ok :: proc(storage: []u8, err: mem.Allocator_Error, bytes, alignment: int) -> bool {
	return err == nil && len(storage) == bytes && raw_data(storage) != nil &&
	       uintptr(raw_data(storage)) % uintptr(alignment) == 0
}

@(private = "file")
retained_release :: proc(
	result: ^Result, storage: []u8, allocator: mem.Allocator, stage, field: string, index: int = -1,
) {
	if raw_data(storage) != nil do retained_cleanup(result, delete(storage, allocator) == nil, stage, field, index)
}

@(private)
Retained_Stamp :: struct {
	dev: posix.dev_t,
	ino: posix.ino_t,
	mode: posix.mode_t,
	uid: posix.uid_t,
	gid: posix.gid_t,
	links: posix.nlink_t,
	size: posix.off_t,
	modified, changed, created: posix.timespec,
	flags, generation: u32,
}

@(private)
Retained_Directory :: struct {
	parent, fd: posix.FD,
	leaf: [MANIFEST_NAME_BYTES + 1]u8,
	parent_stamp, stamp: Retained_Stamp,
}

@(private = "file")
RETAINED_ATTEMPTS :: 8

@(private = "file")
RETAINED_DIRECTORY_FLAGS :: posix.O_Flags{.DIRECTORY, .NOFOLLOW, .NONBLOCK, .CLOEXEC}

@(private)
retained_open :: proc(parent: posix.FD, leaf: cstring, flags: posix.O_Flags) -> (posix.FD, dd.Error) {
	for _ in 0 ..< RETAINED_ATTEMPTS {
		fd := posix.openat(parent, leaf, flags)
		if fd >= 0 do return fd, .None
		#partial switch posix.errno() {
		case .EINTR: continue
		case .ENOENT, .ENOTDIR, .ELOOP: return -1, .Identity
		case: return -1, .IO
		}
	}
	return -1, .IO
}

@(private)
retained_stat :: proc(fd: posix.FD, leaf: cstring = nil) -> (Retained_Stamp, dd.Error) {
	for _ in 0 ..< RETAINED_ATTEMPTS {
		s: posix.stat_t
		status := posix.fstat(fd, &s) if leaf == nil else posix.fstatat(fd, leaf, &s, {.SYMLINK_NOFOLLOW})
		if status == .OK {
			return {s.st_dev, s.st_ino, s.st_mode, s.st_uid, s.st_gid, s.st_nlink, s.st_size,
				s.st_mtim, s.st_ctim, s.st_birthtimespec, s.st_flags, s.st_gen}, .None
		}
		#partial switch posix.errno() {
		case .EINTR: continue
		case .ENOENT, .ENOTDIR, .ELOOP: return {}, .Identity
		case: return {}, .IO
		}
	}
	return {}, .IO
}

@(private)
retained_directory_open :: proc(dir: ^Retained_Directory, basename: string) -> (err: dd.Error) {
	if len(basename) == 0 || basename == "." || basename == ".." do return .Invalid
	if len(basename) > MANIFEST_NAME_BYTES do return .Bounds
	for char in transmute([]u8)basename {
		if char == 0 || char == '/' do return .Invalid
	}
	copy(dir.leaf[:], basename)
	dir.leaf[len(basename)] = 0
	leaf := cstring(raw_data(dir.leaf[:]))
	dir.parent_stamp = retained_stat(dir.parent) or_return
	if !posix.S_ISDIR(dir.parent_stamp.mode) || dir.parent_stamp.ino == 0 do return .Identity
	dir.stamp = retained_stat(dir.parent, leaf) or_return
	if !posix.S_ISDIR(dir.stamp.mode) || dir.stamp.dev != dir.parent_stamp.dev ||
	   dir.stamp.ino == 0 || dir.stamp.ino == dir.parent_stamp.ino {
		return .Identity
	}
	if dir.stamp.uid != posix.geteuid() || dir.stamp.mode & (posix.S_IRWXG | posix.S_IRWXO) != {} do return .Authority
	dir.fd = retained_open(dir.parent, leaf, RETAINED_DIRECTORY_FLAGS) or_return
	retained_directory_check(dir) or_return
	retained_spelling(dir.fd, basename) or_return
	return retained_directory_check(dir)
}

@(private)
retained_directory_check :: proc(dir: ^Retained_Directory) -> (err: dd.Error) {
	// atime is omitted from stamps because observation itself can change it.
	held := retained_stat(dir.fd) or_return
	named := retained_stat(dir.parent, cstring(raw_data(dir.leaf[:]))) or_return
	parent := retained_stat(dir.parent) or_return
	if held != dir.stamp || named != dir.stamp || parent != dir.parent_stamp do return .Identity
	return .None
}

// Darwin lookup can accept a case or normalization alias. Fetch the actual
// basename from the held vnode without resolving a path or walking siblings.
foreign import retained_libc "system:c"

@(private = "file")
foreign retained_libc {
	@(link_name = "fgetattrlist")
	retained_getattrlist :: proc "c" (fd: posix.FD, attrs, buffer: rawptr, size: c.size_t, flags: c.uint) -> c.int ---
}

@(private)
retained_spelling :: proc(fd: posix.FD, name: string) -> dd.Error {
	attrs := struct {
		bitmap_count, reserved: u16,
		common, volume, directory, file, fork: u32,
	}{5, 0, 1, 0, 0, 0, 0} // ATTR_BIT_MAP_COUNT, ATTR_CMN_NAME.
	buffer: struct {
		length: u32,
		offset: i32, // Relative to this attrreference_t.
		name_length: u32,
		bytes: [MANIFEST_NAME_BYTES + 1]u8,
	}
	for _ in 0 ..< RETAINED_ATTEMPTS {
		if retained_getattrlist(fd, &attrs, &buffer, size_of(buffer), 0) == 0 {
			if buffer.length > size_of(buffer) || buffer.offset < 8 ||
			   buffer.offset > size_of(buffer) - 4 || buffer.offset % 4 != 0 {
				return .Identity
			}
			start := int(buffer.offset) - 8
			if buffer.name_length == 0 || buffer.name_length > u32(len(buffer.bytes) - start) ||
			   buffer.length < u32(12 + start) + buffer.name_length {
				return .Identity
			}
			end := start + int(buffer.name_length) - 1
			if buffer.bytes[end] != 0 || string(buffer.bytes[start:end]) != name do return .Identity
			return .None
		}
		if posix.errno() != .EINTR do break
	}
	return .IO
}

@(private)
retained_scan :: proc(
	dir: ^Retained_Directory, entries: []Entry, stamps: []Retained_Stamp, limit: int, capture: bool,
) -> Result {
	stage := "Retained_Inventory" if capture else "Retained_Final_Inventory"
	// A fresh open gives the scan its own offset. Once fdopendir succeeds
	// the stream owns that descriptor, including on a failed read.
	fd, err := retained_open(dir.fd, ".", RETAINED_DIRECTORY_FLAGS)
	if err != .None do return {first = manifest_issue(err, stage, "open")}
	held, stat_error := retained_stat(fd)
	if stat_error != .None || held != dir.stamp {
		err = stat_error if stat_error != .None else .Identity
		result := Result{first = manifest_issue(err, stage, "directory")}
		retained_close(&result, fd, stage)
		return result
	}
	stream: posix.DIR
	for _ in 0 ..< RETAINED_ATTEMPTS {
		stream = posix.fdopendir(fd)
		if stream != nil || posix.errno() != .EINTR do break
	}
	if stream == nil {
		err = .Allocation if posix.errno() == .ENOMEM else .IO
		result := Result{first = manifest_issue(err, stage, "fdopendir")}
		retained_close(&result, fd, stage)
		return result
	}
	result := Result{first = retained_read_listing(fd, stream, dir.stamp.dev, entries, stamps, limit, capture, stage)}
	retained_cleanup(&result, posix.closedir(stream) == .OK, stage, "closedir")
	return result
}

@(private = "file")
retained_read_listing :: proc(
	fd: posix.FD, stream: posix.DIR, device: posix.dev_t, entries: []Entry, stamps: []Retained_Stamp,
	limit: int, capture: bool, stage: string,
) -> Issue {
	seen: [APPROVAL_DIRECTED_COUNT]bool
	dot, dot_dot, eof: bool
	for _ in 0 ..< len(entries) + 3 { // Expected leaves, up to two dot entries, and EOF.
		item, err := retained_readdir(stream)
		if err != .None do return manifest_issue(err, stage, "readdir")
		if item == nil {
			eof = true
			break
		}
		length := int(item.d_namelen)
		if length <= 0 || length > MANIFEST_NAME_BYTES ||
		   int(item.d_reclen) <= int(offset_of(posix.dirent, d_name)) + length ||
		   item.d_name[length] != 0 {
			return manifest_issue(.Membership, stage, "name")
		}
		name := string(item.d_name[:length])
		switch name {
		case ".":
			if dot do return manifest_issue(.Membership, stage, "name")
			dot = true
			continue
		case "..":
			if dot_dot do return manifest_issue(.Membership, stage, "name")
			dot_dot = true
			continue
		}
		index := -1
		for entry, position in entries {
			if entry.name == name {
				index = position
				break
			}
		}
		if index < 0 do return manifest_issue(.Membership, stage, "name")
		if seen[index] do return manifest_issue(.Membership, stage, "name", index)
		stamp, stat_error := retained_stat(fd, cstring(raw_data(item.d_name[:])))
		if stat_error != .None do return manifest_issue(stat_error, stage, "stat", index)
		if stamp.ino != item.d_ino do return manifest_issue(.Identity, stage, "inode", index)
		if shape := retained_file_shape(stamp, device, entries[index].bytes, limit); shape != .None {
			field := "identity" if shape == .Identity else "bytes"
			return manifest_issue(shape, stage, field, index)
		}
		if capture {
			stamps[index] = stamp
		} else if stamps[index] != stamp {
			return manifest_issue(.Identity, stage, "stamp", index)
		}
		seen[index] = true
	}
	if !eof do return manifest_issue(.Membership, stage, "count")
	for _, index in entries {
		if !seen[index] do return manifest_issue(.Membership, stage, "name", index)
	}
	if capture {
		index, err := retained_distinct(stamps)
		if err != .None do return manifest_issue(err, stage, "inode", index)
	}
	return {}
}

@(private = "file")
retained_distinct :: proc(stamps: []Retained_Stamp) -> (int, dd.Error) {
	Inode_Index :: struct { ino: posix.ino_t, index: int }
	ordered: [APPROVAL_DIRECTED_COUNT]Inode_Index
	for stamp, index in stamps do ordered[index] = {stamp.ino, index}
	slice.sort_by(ordered[:len(stamps)], proc(a, b: Inode_Index) -> bool { return a.ino < b.ino || (a.ino == b.ino && a.index < b.index) })
	for index in 1 ..< len(stamps) {
		if ordered[index-1].ino == ordered[index].ino do return ordered[index].index, .Identity
	}
	return -1, .None
}

@(private = "file")
retained_readdir :: proc(stream: posix.DIR) -> (^posix.dirent, dd.Error) {
	for _ in 0 ..< RETAINED_ATTEMPTS {
		posix.set_errno(.NONE)
		item := posix.readdir(stream)
		if item != nil || posix.errno() == .NONE do return item, .None
		if posix.errno() != .EINTR do break
	}
	return nil, .IO
}

@(private)
retained_file_shape :: proc(stamp: Retained_Stamp, device: posix.dev_t, size: u64, limit: int) -> dd.Error {
	if !posix.S_ISREG(stamp.mode) || stamp.dev != device || stamp.ino == 0 || stamp.links != 1 do return .Identity
	if stamp.size < 0 || stamp.size > posix.off_t(limit) do return .Bounds
	if u64(stamp.size) != size do return .Membership
	return .None
}

@(private)
retained_file_check :: proc(
	dir: ^Retained_Directory, fd: posix.FD, leaf: cstring, expected: Retained_Stamp,
) -> (err: dd.Error) {
	held := retained_stat(fd) or_return
	named := retained_stat(dir.fd, leaf) or_return
	if held != expected || named != expected do return .Identity
	return retained_directory_check(dir)
}

@(private = "file")
retained_validate_file :: proc(
	dir: ^Retained_Directory, entry: Entry, stamp: Retained_Stamp, index: int, limits: Limits,
	allocator: mem.Allocator,
) -> Result {
	stage :: "Retained_Open_Trace"
	leaf_buffer: [MANIFEST_NAME_BYTES + 1]u8
	copy(leaf_buffer[:], entry.name)
	leaf := cstring(raw_data(leaf_buffer[:]))
	named, stat_error := retained_stat(dir.fd, leaf)
	if stat_error != .None do return {first = manifest_issue(stat_error, stage, "stat", index)}
	if named != stamp do return {first = manifest_issue(.Identity, stage, "stamp", index)}
	fd, err := retained_open(dir.fd, leaf, {.NOFOLLOW, .NONBLOCK, .NOCTTY, .CLOEXEC})
	if err != .None do return {first = manifest_issue(err, stage, "open", index)}

	result := Result{first = manifest_issue(retained_spelling(fd, entry.name), stage, "name", index)}
	retained_record(&result, manifest_issue(retained_file_check(dir, fd, leaf, stamp), stage, "stamp", index))
	if result.first.err == .None {
		result = retained_decode_file(dir, fd, leaf, entry, stamp, index, limits, allocator)
	}
	retained_close(&result, fd, "Retained_Close_Trace", index)
	return result
}

@(private = "file")
retained_decode_file :: proc(
	dir: ^Retained_Directory, fd: posix.FD, leaf: cstring, entry: Entry, stamp: Retained_Stamp,
	index: int, limits: Limits, allocator: mem.Allocator,
) -> Result {
	stage :: "Retained_Read_Trace"
	// The checked pin limits, entry bounds, and matched stat permit both
	// conversions and the row-storage multiplication.
	bytes := int(entry.bytes)
	source, allocation := mem.alloc_bytes_non_zeroed(bytes, align_of(u8), allocator)
	result: Result
	if !retained_storage_ok(source, allocation, bytes, align_of(u8)) {
		retained_record(&result, manifest_issue(.Allocation, stage, "bytes", index))
	} else {
		retained_record(&result, manifest_issue(retained_read_bytes(fd, source), stage, "bytes", index))
		retained_record(&result, manifest_issue(
			retained_file_check(dir, fd, leaf, stamp), "Retained_After_Read", "stamp", index,
		))
		if result.first.err == .None {
			result = retained_decode_rows(source, entry, index, limits, allocator)
			retained_record(&result, manifest_issue(
				retained_file_check(dir, fd, leaf, stamp), "Retained_After_Validation", "stamp", index,
			))
		}
	}
	retained_release(&result, source, allocator, stage, "bytes", index)
	return result
}

@(private = "file")
retained_decode_rows :: proc(source: []u8, entry: Entry, index: int, limits: Limits, allocator: mem.Allocator) -> Result {
	stage :: "Trace_Output"
	bytes := int(entry.rows) * size_of(Row)
	storage, allocation := mem.alloc_bytes_non_zeroed(bytes, align_of(Row), allocator)
	result: Result
	if !retained_storage_ok(storage, allocation, bytes, align_of(Row)) {
		result.first = manifest_issue(.Allocation, stage, "rows", index)
	} else {
		rows := mem.slice_data_cast([]Row, storage)
		context.allocator = allocator
		count, issue := decode_trace(source, entry, limits, rows)
		if issue.err != .None {
			issue.entry = index
			result.first = issue
		} else if count != len(rows) {
			result.first = manifest_issue(.Membership, stage, "rows", index)
		}
	}
	retained_release(&result, storage, allocator, stage, "rows", index)
	return result
}

@(private)
retained_read_bytes :: proc(fd: posix.FD, bytes: []u8) -> (err: dd.Error) {
	for offset := 0; offset < len(bytes); {
		count := retained_pread(fd, bytes[offset:], offset) or_return
		if count == 0 do return .Membership
		offset += count
	}
	extra: [1]u8
	count := retained_pread(fd, extra[:], len(bytes)) or_return
	if count != 0 do return .Membership
	return .None
}

@(private = "file")
retained_pread :: proc(fd: posix.FD, bytes: []u8, offset: int) -> (int, dd.Error) {
	for _ in 0 ..< RETAINED_ATTEMPTS {
		count := posix.pread(fd, raw_data(bytes), uint(len(bytes)), posix.off_t(offset))
		if count >= 0 && count <= len(bytes) do return int(count), .None
		if count >= 0 || posix.errno() != .EINTR do break
	}
	return 0, .IO
}
