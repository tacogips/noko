#+vet explicit-allocators

package main

import "core:c"
import "core:mem"
import "core:slice"
import "core:sys/posix"
import dd "../../../odin/desktopdelivery"

Retained_Input_Stage :: enum {
	None, Manifest, Directory, Inventory, Open_Trace, Read_Trace,
	After_Read, Validate_Trace, After_Validation, Final_Inventory, Final_Directory,
	Close_Trace, Close_Directory,
}

Retained_Input_Issue :: struct {
	error: dd.Error,
	stage: Retained_Input_Stage,
	index: int, // Zero-based manifest position, or -1 if no expected entry applies.
}

Retained_Input_Result :: struct {
	first, cleanup: Retained_Input_Issue,
}

@(private)
Retained_Input_Limits :: struct {
	count, trace_bytes: int,
	rows, trace_rows, bytes: u64,
}

@(private)
retained_limits :: #force_inline proc(corpus: Corpus) -> Retained_Input_Limits {
	// Frozen original inventory and maxima in wfreeze74.log and wdepth75.log.
	switch corpus {
	case .Directed: return {DIRECTED_ENTRIES, 12095, DIRECTED_ROWS, 35, 5880113}
	case .Seeded:
		return {SEEDED_ENTRIES, 346681, SEEDED_ENTRIES * SEEDED_ROWS_PER_ENTRY, SEEDED_ROWS_PER_ENTRY, 346524099}
	case .Invalid: return {}
	}
	return {}
}

// Borrows the independently pinned and validated manifest, and the live
// parent FD, for the call. Keep both unchanged. directory is the exact
// basename of the private corpus under parent. Each invocation reobserves
// custody and validates original bytes in manifest order. Success is wire
// validity for this observation. No bytes or descriptors escape the call.
validate_retained_inputs :: proc(
	parent: posix.FD, directory: string, entries: []Entry, corpus: Corpus, allocator: mem.Allocator,
) -> Retained_Input_Result {
	limits := retained_limits(corpus)
	if limits.count == 0 do return {{.Invalid, .Manifest, -1}, {}}
	if len(entries) != limits.count do return {{.Membership, .Manifest, -1}, {}}
	index, rows, bytes, err := retained_preflight(entries, corpus, limits)
	if err != .None do return {{err, .Manifest, index}, {}}
	if rows != limits.rows || bytes != limits.bytes do return {{.Membership, .Manifest, -1}, {}}
	return observe_retained_inputs(parent, directory, entries, corpus, allocator)
}

@(private)
retained_preflight :: proc(
	entries: []Entry, corpus: Corpus, limits: Retained_Input_Limits,
) -> (int, u64, u64, dd.Error) {
	if len(entries) == 0 || len(entries) > limits.count do return -1, 0, 0, .Membership
	rows, bytes: u64
	for entry, index in entries {
		if len(entry.name) > MANIFEST_NAME_BYTES || entry.bytes > u64(limits.trace_bytes) ||
		   entry.rows > limits.trace_rows {
			return index, 0, 0, .Bounds
		}
		if entry.bytes == 0 || entry.rows == 0 || !manifest_basename(entry.name) {
			return index, 0, 0, .Invalid
		}
		if retained_entry_index(entry.name, corpus) != index do return index, 0, 0, .Identity
		if corpus == .Seeded && entry.rows != SEEDED_ROWS_PER_ENTRY do return index, 0, 0, .Membership
		// Both sums are bounded by the entry count and the per-entry limits.
		rows += entry.rows
		bytes += entry.bytes
	}
	return -1, rows, bytes, .None
}

@(private = "file")
retained_entry_index :: proc(name: string, corpus: Corpus) -> int {
	if !manifest_basename(name) do return -1
	if corpus == .Directed {
		ordinal, valid := directed_ordinal(name)
		if valid do return ordinal - 1
	} else if corpus == .Seeded {
		ordinal, valid := manifest_ordinal(name[:len(name)-len(TRACE_SUFFIX)], 3, false)
		if valid do return ordinal
	}
	return -1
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

@(private = "file")
retained_record :: proc(result: ^Retained_Input_Result, err: dd.Error, stage: Retained_Input_Stage, index: int) {
	if err != .None && result.first.error == .None do result.first = {err, stage, index}
}

@(private)
retained_cleanup :: proc(result: ^Retained_Input_Result, ok: bool, stage: Retained_Input_Stage, index: int) {
	if ok do return
	if result.cleanup.error == .None do result.cleanup = {.IO, stage, index}
	retained_record(result, .IO, stage, index)
}

// Only the public gate supplies the full approved inventory. This internal
// filesystem walk is also exercised on bounded private test inventories.
@(private)
observe_retained_inputs :: proc(
	parent: posix.FD, directory: string, entries: []Entry, corpus: Corpus, allocator: mem.Allocator,
) -> Retained_Input_Result {
	index, _, _, preflight := retained_preflight(entries, corpus, retained_limits(corpus))
	if preflight != .None do return {{preflight, .Manifest, index}, {}}
	dir := Retained_Directory{parent = parent, fd = -1}
	result: Retained_Input_Result
	retained_record(&result, retained_directory_open(&dir, directory), .Directory, -1)
	if result.first.error == .None {
		result = retained_walk(&dir, entries, corpus, allocator)
	}
	if dir.fd >= 0 {
		retained_cleanup(&result, posix.close(dir.fd) == .OK, .Close_Directory, -1)
	}
	return result
}

@(private = "file")
retained_walk :: proc(
	dir: ^Retained_Directory, entries: []Entry, corpus: Corpus, allocator: mem.Allocator,
) -> Retained_Input_Result {
	// Preflight bounds the positive entry count. Verify actual storage before casting.
	bytes := len(entries) * size_of(Retained_Stamp)
	storage, allocation := mem.alloc_bytes(bytes, align_of(Retained_Stamp), allocator)
	if allocation != nil || len(storage) != bytes || raw_data(storage) == nil {
		result := Retained_Input_Result{first = {.Allocation, .Inventory, -1}}
		if raw_data(storage) != nil {
			retained_cleanup(&result, delete(storage, allocator) == nil, .Inventory, -1)
		}
		return result
	}
	stamps := mem.slice_data_cast([]Retained_Stamp, storage)

	result := retained_scan(dir, entries, stamps, corpus, .Inventory)
	if result.first.error == .None {
		retained_record(&result, retained_directory_check(dir), .Inventory, -1)
	}
	if result.first.error == .None {
		for entry, index in entries {
			result = retained_validate_file(dir, entry, stamps[index], index, corpus, allocator)
			if result.first.error != .None do break
		}
	}
	if result.first.error == .None {
		result = retained_scan(dir, entries, stamps, corpus, .Final_Inventory)
		retained_record(&result, retained_directory_spelling(dir.fd, string(cstring(raw_data(dir.leaf[:])))),
			.Final_Directory, -1)
	}
	retained_record(&result, retained_directory_check(dir), .Final_Directory, -1)
	retained_cleanup(&result, delete(storage, allocator) == nil, .Inventory, -1)
	return result
}

@(private = "file")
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
	if !posix.S_ISDIR(dir.parent_stamp.mode) do return .Identity
	dir.stamp = retained_stat(dir.parent, leaf) or_return
	if !posix.S_ISDIR(dir.stamp.mode) || dir.stamp.dev != dir.parent_stamp.dev ||
	   dir.stamp.ino == 0 || dir.stamp.ino == dir.parent_stamp.ino {
		return .Identity
	}
	if dir.stamp.uid != posix.geteuid() || dir.stamp.mode & (posix.S_IRWXG | posix.S_IRWXO) != {} do return .Authority
	dir.fd = retained_open(dir.parent, leaf, RETAINED_DIRECTORY_FLAGS) or_return
	retained_directory_check(dir) or_return
	retained_directory_spelling(dir.fd, basename) or_return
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

@(private = "file")
retained_directory_spelling :: proc(fd: posix.FD, name: string) -> dd.Error {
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

@(private = "file")
retained_scan :: proc(
	dir: ^Retained_Directory, entries: []Entry, stamps: []Retained_Stamp, corpus: Corpus,
	stage: Retained_Input_Stage,
) -> Retained_Input_Result {
	// Obtain a fresh directory stream without sharing or resetting an offset.
	fd, err := retained_open(dir.fd, ".", RETAINED_DIRECTORY_FLAGS)
	if err != .None do return {{err, stage, -1}, {}}
	stream: posix.DIR
	for _ in 0 ..< RETAINED_ATTEMPTS {
		stream = posix.fdopendir(fd)
		if stream != nil || posix.errno() != .EINTR do break
	}
	result: Retained_Input_Result
	if stream == nil {
		err = .Allocation if posix.errno() == .ENOMEM else .IO
		retained_record(&result, err, stage, -1)
		retained_cleanup(&result, posix.close(fd) == .OK, stage, -1)
		return result
	}
	// fdopendir now owns fd.
	index, scan_error := retained_read_listing(fd, stream, dir.stamp.dev, entries, stamps, corpus, stage == .Inventory)
	retained_record(&result, scan_error, stage, index)
	retained_cleanup(&result, posix.closedir(stream) == .OK, stage, -1)
	return result
}

@(private = "file")
retained_read_listing :: proc(
	fd: posix.FD, stream: posix.DIR, device: posix.dev_t, entries: []Entry, stamps: []Retained_Stamp,
	corpus: Corpus, capture: bool,
) -> (int, dd.Error) {
	seen: [DIRECTED_ENTRIES]bool
	dot, dot_dot: bool
	for _ in 0 ..< len(entries) + 3 { // At most two dot entries, all expected entries, and EOF.
		item, err := retained_readdir(stream)
		if err != .None do return -1, err
		if item == nil do break
		length := int(item.d_namelen)
		if length <= 0 || length > MANIFEST_NAME_BYTES ||
		   int(item.d_reclen) <= int(offset_of(posix.dirent, d_name)) + length ||
		   item.d_name[length] != 0 {
			return -1, .Membership
		}
		name := string(item.d_name[:length])
		switch name {
		case ".":
			if dot do return -1, .Membership
			dot = true
			continue
		case "..":
			if dot_dot do return -1, .Membership
			dot_dot = true
			continue
		}
		index := retained_entry_index(name, corpus)
		if index < 0 || index >= len(entries) do return -1, .Membership
		if name != entries[index].name || seen[index] do return index, .Membership
		stamp, stat_error := retained_stat(fd, cstring(raw_data(item.d_name[:])))
		if stat_error != .None do return index, stat_error
		if stamp.ino != item.d_ino do return index, .Identity
		if shape := retained_file_shape(stamp, device, entries[index].bytes, retained_limits(corpus).trace_bytes);
		   shape != .None {
			return index, shape
		}
		if capture {
			stamps[index] = stamp
		} else if stamps[index] != stamp {
			return index, .Identity
		}
		seen[index] = true
	}

	for _, index in entries {
		if !seen[index] do return index, .Membership
	}
	if capture do return retained_distinct(stamps)
	return -1, .None
}

@(private = "file")
retained_distinct :: proc(stamps: []Retained_Stamp) -> (int, dd.Error) {
	Inode_Index :: struct { ino: posix.ino_t, index: int }
	ordered: [DIRECTED_ENTRIES]Inode_Index
	for stamp, index in stamps do ordered[index] = {stamp.ino, index}
	slice.sort_by(ordered[:len(stamps)], proc(a, b: Inode_Index) -> bool { return a.ino < b.ino })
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

@(private = "file")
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
	dir: ^Retained_Directory, entry: Entry, stamp: Retained_Stamp, index: int, corpus: Corpus,
	allocator: mem.Allocator,
) -> Retained_Input_Result {
	leaf_buffer: [MANIFEST_NAME_BYTES + 1]u8
	copy(leaf_buffer[:], entry.name)
	leaf := cstring(raw_data(leaf_buffer[:]))
	named, stat_error := retained_stat(dir.fd, leaf)
	if stat_error != .None do return {{stat_error, .Open_Trace, index}, {}}
	if named != stamp do return {{.Identity, .Open_Trace, index}, {}}
	fd, err := retained_open(dir.fd, leaf, {.NOFOLLOW, .NONBLOCK, .CLOEXEC})
	if err != .None do return {{err, .Open_Trace, index}, {}}

	result: Retained_Input_Result
	retained_record(&result, retained_file_check(dir, fd, leaf, stamp), .Open_Trace, index)
	if result.first.error == .None {
		// Preflight and the matched stat bounded this positive size.
		bytes := int(entry.bytes)
		source, allocation := mem.alloc_bytes_non_zeroed(bytes, align_of(u8), allocator)
		if allocation != nil || len(source) != bytes || raw_data(source) == nil {
			retained_record(&result, .Allocation, .Read_Trace, index)
		} else {
			retained_record(&result, retained_read_bytes(fd, source), .Read_Trace, index)
			retained_record(&result, retained_file_check(dir, fd, leaf, stamp), .After_Read, index)
			if result.first.error == .None {
				context.allocator = allocator
				retained_record(&result, validate_trace(source, entry, corpus), .Validate_Trace, index)
				retained_record(&result, retained_file_check(dir, fd, leaf, stamp), .After_Validation, index)
			}
		}
		if raw_data(source) != nil {
			retained_cleanup(&result, delete(source, allocator) == nil, .Read_Trace, index)
		}
	}
	retained_cleanup(&result, posix.close(fd) == .OK, .Close_Trace, index)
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
