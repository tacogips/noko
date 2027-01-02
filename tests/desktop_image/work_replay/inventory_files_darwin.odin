#+vet explicit-allocators

package main

import "core:c"
import "core:mem"
import "core:sys/posix"
import dd "../../../odin/desktopdelivery"

@(private = "file")
INVENTORY_IO_ATTEMPTS :: 8

Inventory_Manifest :: struct {
	parent: posix.FD,
	parent_stamp, stamp: Retained_Stamp,
	leaf: [MANIFEST_NAME_BYTES + 1]u8,
}

inventory_observe :: proc(request: Inventory_Request, parents: Inventory_Parents,
	pin: Inventory_Pin, allocator: mem.Allocator,
) -> Inventory_Result {
	// Both leaves have been validated at the entry point. Recheck here
	// because this procedure copies the manifest leaf into fixed storage.
	if err := inventory_leaf(request.manifest); err != .None {
		return {first = inventory_issue(err, "Arguments", 3)}
	}
	if err := inventory_leaf(request.directory); err != .None {
		return {first = inventory_issue(err, "Arguments", 4)}
	}
	if pin.limits.count == 0 || pin.limits != retained_limits(request.corpus) {
		return {first = inventory_issue(.Unsupported, "Evidence_Pin")}
	}
	digest, digest_error := inventory_binary_digest(pin)
	if digest_error != .None do return {first = inventory_issue(.Unsupported, "Evidence_Pin")}

	directed_storage: [DIRECTED_ENTRIES]Directed_Trace
	directed: []Directed_Trace
	if request.corpus == .Directed {
		directed = directed_storage[:]
		issue := inventory_directed(INVENTORY_DIRECTED_DATA, directed)
		if issue.error != .None do return {first = issue}
	}

	manifest := Inventory_Manifest{parent = parents.manifest}
	copy(manifest.leaf[:], request.manifest)
	manifest_parent, manifest_error := inventory_parent(parents.manifest)
	if manifest_error != .None do return {first = inventory_issue(manifest_error, "Manifest_Parent")}
	manifest.parent_stamp = manifest_parent
	corpus_parent, corpus_error := inventory_parent(parents.corpus)
	if corpus_error != .None do return {first = inventory_issue(corpus_error, "Corpus_Parent")}

	source, result := inventory_read_manifest(&manifest, request.manifest, pin.manifest_bytes, allocator)
	if result.first.error != .None do return result
	inventory_record(&result, inventory_check_parent(parents.corpus, corpus_parent, "Corpus_Parent"))
	if result.first.error == .None {
		result = inventory_observe_corpus(request, &manifest, parents.corpus, corpus_parent,
			pin, digest, source, directed, allocator)
	}
	if delete(source, allocator) != nil {
		inventory_cleanup(&result, inventory_issue(.Allocation, "Manifest_Release"))
	}
	return result
}

@(private = "file")
inventory_observe_corpus :: proc(request: Inventory_Request, manifest: ^Inventory_Manifest,
	corpus_parent: posix.FD, corpus_stamp: Retained_Stamp, pin: Inventory_Pin, digest: dd.Digest,
	source: []u8, directed: []Directed_Trace, allocator: mem.Allocator,
) -> Inventory_Result {
	entry_storage: [DIRECTED_ENTRIES]Entry
	entries := entry_storage[:pin.limits.count]

	result := Inventory_Result{first = inventory_decode(source, digest, entries, request.corpus, directed)}
	if result.first.error == .None {
		inventory_record(&result, inventory_issue(inventory_manifest_named(manifest), "Manifest_Before_Corpus"))
		inventory_record(&result, inventory_check_parent(corpus_parent, corpus_stamp, "Corpus_Parent"))
	}
	if result.first.error == .None {
		retained := validate_retained_inputs(corpus_parent, request.directory, entries, request.corpus, allocator)
		if retained.first.error != .None {
			result.first = inventory_retained_issue(retained.first)
		}
		if retained.cleanup.error != .None {
			inventory_cleanup(&result, inventory_retained_issue(retained.cleanup))
		}
		inventory_record(&result, inventory_issue(inventory_manifest_named(manifest), "Manifest_After_Corpus"))
		inventory_record(&result, inventory_check_parent(corpus_parent, corpus_stamp, "Corpus_Parent_Final"))
	}
	return result
}

@(private = "file")
inventory_retained_issue :: proc(issue: Retained_Input_Issue) -> Inventory_Issue {
	// A literal stage namespace avoids allocating strings on a refusal.
	stages := [Retained_Input_Stage]string{
		.None = "Retained_None",
		.Manifest = "Retained_Manifest",
		.Directory = "Retained_Directory",
		.Inventory = "Retained_Inventory",
		.Open_Trace = "Retained_Open_Trace",
		.Read_Trace = "Retained_Read_Trace",
		.After_Read = "Retained_After_Read",
		.Validate_Trace = "Retained_Validate_Trace",
		.After_Validation = "Retained_After_Validation",
		.Final_Inventory = "Retained_Final_Inventory",
		.Final_Directory = "Retained_Final_Directory",
		.Close_Trace = "Retained_Close_Trace",
		.Close_Directory = "Retained_Close_Directory",
	}
	return inventory_issue(issue.error, stages[issue.stage], issue.index)
}

inventory_parent :: proc(fd: posix.FD) -> (stamp: Retained_Stamp, err: dd.Error) {
	held := retained_stat(fd) or_return
	if !posix.S_ISDIR(held.mode) || held.ino == 0 do return {}, .Identity
	return held, .None
}

@(private = "file")
inventory_check_parent :: proc(fd: posix.FD, expected: Retained_Stamp, stage: string) -> Inventory_Issue {
	actual, err := inventory_parent(fd)
	if err != .None do return inventory_issue(err, stage)
	if actual != expected do return inventory_issue(.Identity, stage)
	return {}
}

inventory_close_parents :: proc(result: ^Inventory_Result, parents: Inventory_Parents) {
	// Do not retry close. On failure there is no safe permission to reuse
	// the descriptor number. main terminates after writing the report.
	if posix.close(parents.corpus) != .OK {
		inventory_cleanup(result, inventory_issue(.IO, "Close_Corpus_Parent"))
	}
	if parents.manifest != parents.corpus && posix.close(parents.manifest) != .OK {
		inventory_cleanup(result, inventory_issue(.IO, "Close_Manifest_Parent"))
	}
}

inventory_manifest_shape :: proc(stamp: Retained_Stamp, device: posix.dev_t, bytes: int) -> dd.Error {
	if bytes <= 0 || bytes > MANIFEST_BYTES do return .Unsupported
	if !posix.S_ISREG(stamp.mode) || stamp.dev != device || stamp.ino == 0 || stamp.links != 1 do return .Identity
	if stamp.size < 0 || stamp.size > posix.off_t(bytes) do return .Bounds
	if stamp.size != posix.off_t(bytes) do return .Membership
	return .None
}

inventory_manifest_named :: proc(manifest: ^Inventory_Manifest) -> (err: dd.Error) {
	named := retained_stat(manifest.parent, cstring(raw_data(manifest.leaf[:]))) or_return
	parent := inventory_parent(manifest.parent) or_return
	if named != manifest.stamp || parent != manifest.parent_stamp do return .Identity
	return .None
}

inventory_manifest_held :: proc(manifest: ^Inventory_Manifest, fd: posix.FD, name: string) -> (err: dd.Error) {
	held := retained_stat(fd) or_return
	if held != manifest.stamp do return .Identity
	inventory_manifest_spelling(fd, name) or_return
	return inventory_manifest_named(manifest)
}

@(private = "file")
inventory_open_manifest :: proc(manifest: ^Inventory_Manifest, bytes: int) -> (posix.FD, dd.Error) {
	leaf := cstring(raw_data(manifest.leaf[:]))
	named, err := retained_stat(manifest.parent, leaf)
	if err != .None do return -1, err
	if err = inventory_manifest_shape(named, manifest.parent_stamp.dev, bytes); err != .None do return -1, err
	manifest.stamp = named
	for _ in 0 ..< INVENTORY_IO_ATTEMPTS {
		fd := posix.openat(manifest.parent, leaf, {.NOFOLLOW, .NONBLOCK, .NOCTTY, .CLOEXEC})
		if fd >= 0 do return fd, .None
		#partial switch posix.errno() {
		case .EINTR: continue
		case .ENOENT, .ENOTDIR, .ELOOP: return -1, .Identity
		case: return -1, .IO
		}
	}
	return -1, .IO
}

inventory_read_manifest :: proc(manifest: ^Inventory_Manifest, name: string, bytes: int,
	allocator: mem.Allocator,
) -> ([]u8, Inventory_Result) {
	fd, err := inventory_open_manifest(manifest, bytes)
	if err != .None do return nil, {first = inventory_issue(err, "Open_Manifest")}

	result: Inventory_Result
	source: []u8
	inventory_record(&result, inventory_issue(inventory_manifest_held(manifest, fd, name), "Open_Manifest"))
	if result.first.error == .None {
		allocation: mem.Allocator_Error
		// Keep the allocator's actual length. non_zero_make uses the requested length.
		source, allocation = mem.alloc_bytes_non_zeroed(bytes, align_of(u8), allocator)
		if allocation != nil || len(source) != bytes || raw_data(source) == nil {
			inventory_record(&result, inventory_issue(.Allocation, "Read_Manifest"))
		} else {
			inventory_record(&result, inventory_issue(retained_read_bytes(fd, source), "Read_Manifest"))
			inventory_record(&result, inventory_issue(inventory_manifest_held(manifest, fd, name), "After_Manifest_Read"))
		}
	}
	if posix.close(fd) != .OK {
		inventory_cleanup(&result, inventory_issue(.IO, "Close_Manifest"))
	}
	if result.first.error != .None {
		if raw_data(source) != nil && delete(source, allocator) != nil {
			inventory_cleanup(&result, inventory_issue(.Allocation, "Manifest_Release"))
		}
		return nil, result
	}
	return source, result
}

foreign import inventory_libc "system:c"

@(private = "file")
foreign inventory_libc {
	@(link_name = "fgetattrlist")
	inventory_getattrlist :: proc "c" (fd: posix.FD, attrs, buffer: rawptr, size: c.size_t, flags: c.uint) -> c.int ---
}

// Resolve the kernel's actual leaf spelling from the held vnode. A named
// fstatat alone can accept a case alias on Darwin.
@(private = "file")
inventory_manifest_spelling :: proc(fd: posix.FD, name: string) -> dd.Error {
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
	for _ in 0 ..< INVENTORY_IO_ATTEMPTS {
		if inventory_getattrlist(fd, &attrs, &buffer, size_of(buffer), 0) == 0 {
			if buffer.length > size_of(buffer) || buffer.offset < 8 ||
			   buffer.offset % 4 != 0 || buffer.offset > size_of(buffer) - 4 {
				return .Identity
			}
			start := int(buffer.offset) - 8
			if buffer.name_length != u32(len(name) + 1) ||
			   buffer.name_length > u32(len(buffer.bytes) - start) ||
			   buffer.length < u32(12 + start) + buffer.name_length {
				return .Identity
			}
			end := start + len(name)
			if buffer.bytes[end] != 0 || string(buffer.bytes[start:end]) != name do return .Identity
			return .None
		}
		if posix.errno() != .EINTR do break
	}
	return .IO
}
