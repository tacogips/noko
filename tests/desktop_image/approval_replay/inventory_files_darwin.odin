#+build darwin
#+vet explicit-allocators

package main

import "core:mem"
import "core:sys/posix"
import dd "../../../odin/desktopdelivery"

@(private = "file")
Approval_Manifest_File :: struct {
	parent, fd: posix.FD,
	parent_stamp, stamp: Retained_Stamp,
	leaf: [MANIFEST_NAME_BYTES + 1]u8,
}

// Borrows both parents, the leaves and the validated pin for this call. The
// caller keeps them open or immutable, respectively, and closes the parents.
// Only the manifest FD and its exact byte buffer are owned here.
@(private)
inventory_observe :: proc(
	manifest_parent, corpus_parent: posix.FD, manifest_leaf, directory: string,
	pin: ^Pin, allocator: mem.Allocator,
) -> Result {
	if err := approval_observe_leaf(manifest_leaf); err != .None {
		return {first = manifest_issue(err, "Arguments", "manifest")}
	}
	if err := approval_observe_leaf(directory); err != .None {
		return {first = manifest_issue(err, "Arguments", "directory")}
	}
	if issue := validate_manifest_pin(pin); issue.err != .None do return {first = issue}
	if allocator.procedure == nil {
		return {first = manifest_issue(.Allocation, "Read_Manifest", "bytes")}
	}

	manifest_stamp, issue := approval_parent_stamp(manifest_parent, "Manifest_Parent")
	if issue.err != .None do return {first = issue}
	corpus_stamp: Retained_Stamp
	corpus_stamp, issue = approval_parent_stamp(corpus_parent, "Corpus_Parent")
	if issue.err != .None do return {first = issue}
	if manifest_stamp.dev == corpus_stamp.dev && manifest_stamp.ino == corpus_stamp.ino {
		return {first = manifest_issue(.Identity, "Corpus_Parent", "identity")}
	}

	// The pin bounds manifest_bytes to count * MANIFEST_LINE_BYTES.
	bytes := int(pin.limits.manifest_bytes)
	manifest := Approval_Manifest_File{parent = manifest_parent, parent_stamp = manifest_stamp, fd = -1}
	copy(manifest.leaf[:], manifest_leaf)
	if issue = approval_manifest_open(&manifest, bytes); issue.err != .None {
		return {first = issue}
	}

	result := Result{first = approval_manifest_recheck(&manifest, manifest_leaf, "Open_Manifest")}
	if result.first.err == .None {
		result = approval_manifest_consume(
			&manifest, manifest_leaf, corpus_parent, corpus_stamp, directory, bytes, pin, allocator,
		)
	}

	// Check the actual held vnode after the corpus walk and buffer release.
	// Keep the original refusal if a later check or close also fails.
	approval_observe_first(&result, approval_manifest_recheck(&manifest, manifest_leaf, "Manifest_Final"))
	approval_observe_first(&result, approval_parent_recheck(corpus_parent, corpus_stamp, "Corpus_Parent_Final"))
	retained_close(&result, manifest.fd, "Close_Manifest")
	result.matched = result.matched && result.first.err == .None && result.cleanup.err == .None
	return result
}

@(private = "file")
approval_observe_leaf :: proc(leaf: string) -> dd.Error {
	if len(leaf) > MANIFEST_NAME_BYTES do return .Bounds
	if leaf == "" || leaf == "." || leaf == ".." do return .Invalid
	for byte in transmute([]u8)leaf {
		if byte <= ' ' || byte >= 0x7f || byte == '/' do return .Invalid
	}
	return .None
}

@(private = "file")
approval_observe_first :: proc(result: ^Result, issue: Issue) {
	if result.first.err == .None && issue.err != .None do result.first = issue
}

@(private = "file")
approval_parent_stamp :: proc(fd: posix.FD, stage: string) -> (Retained_Stamp, Issue) {
	stamp, err := retained_stat(fd)
	if err != .None do return {}, manifest_issue(err, stage, "fd")
	if !posix.S_ISDIR(stamp.mode) || stamp.ino == 0 {
		return {}, manifest_issue(.Identity, stage, "identity")
	}
	return stamp, {}
}

@(private = "file")
approval_parent_recheck :: proc(fd: posix.FD, expected: Retained_Stamp, stage: string) -> Issue {
	stamp, issue := approval_parent_stamp(fd, stage)
	if issue.err != .None do return issue
	if stamp != expected do return manifest_issue(.Identity, stage, "stamp")
	return {}
}

@(private = "file")
approval_manifest_open :: proc(manifest: ^Approval_Manifest_File, bytes: int) -> Issue {
	stage :: "Open_Manifest"
	leaf := cstring(raw_data(manifest.leaf[:]))
	stamp, err := retained_stat(manifest.parent, leaf)
	if err != .None do return manifest_issue(err, stage, "name")
	if !posix.S_ISREG(stamp.mode) || stamp.ino == 0 || stamp.links != 1 ||
	   stamp.dev != manifest.parent_stamp.dev {
		return manifest_issue(.Identity, stage, "identity")
	}
	if stamp.size < 0 || stamp.size > posix.off_t(bytes) {
		return manifest_issue(.Bounds, stage, "bytes")
	}
	if stamp.size != posix.off_t(bytes) {
		return manifest_issue(.Membership, stage, "bytes")
	}
	fd, open_error := retained_open(manifest.parent, leaf, {.NOFOLLOW, .NONBLOCK, .NOCTTY, .CLOEXEC})
	if open_error != .None do return manifest_issue(open_error, stage, "open")
	manifest.fd, manifest.stamp = fd, stamp
	return {}
}

@(private = "file")
approval_manifest_recheck :: proc(manifest: ^Approval_Manifest_File, name, stage: string) -> Issue {
	held, held_error := retained_stat(manifest.fd)
	if held_error != .None do return manifest_issue(held_error, stage, "fd")
	if held != manifest.stamp do return manifest_issue(.Identity, stage, "held")
	if err := retained_spelling(manifest.fd, name); err != .None {
		return manifest_issue(err, stage, "name")
	}
	named, named_error := retained_stat(manifest.parent, cstring(raw_data(manifest.leaf[:])))
	if named_error != .None do return manifest_issue(named_error, stage, "name")
	if named != manifest.stamp do return manifest_issue(.Identity, stage, "named")
	return approval_parent_recheck(manifest.parent, manifest.parent_stamp, stage)
}

@(private = "file")
approval_manifest_consume :: proc(
	manifest: ^Approval_Manifest_File, name: string,
	corpus_parent: posix.FD, corpus_stamp: Retained_Stamp, directory: string,
	bytes: int, pin: ^Pin, allocator: mem.Allocator,
) -> Result {
	source, allocation := mem.alloc_bytes_non_zeroed(bytes, align_of(u8), allocator)
	result: Result
	if allocation != nil || len(source) != bytes || raw_data(source) == nil {
		result.first = manifest_issue(.Allocation, "Read_Manifest", "bytes")
	} else {
		if err := retained_read_bytes(manifest.fd, source); err != .None {
			result.first = manifest_issue(err, "Read_Manifest", "bytes")
		}
		approval_observe_first(&result, approval_manifest_recheck(manifest, name, "After_Manifest_Read"))
		approval_observe_first(&result, approval_parent_recheck(corpus_parent, corpus_stamp, "Corpus_Parent"))
		if result.first.err == .None {
			result = approval_manifest_walk(manifest, name, corpus_parent, corpus_stamp, directory, source, pin, allocator)
		}
	}
	if raw_data(source) != nil {
		// Release the allocator's actual length, including a malformed return.
		retained_cleanup(&result, delete(source, allocator) == nil, "Manifest_Release", "bytes")
	}
	return result
}

@(private = "file")
approval_manifest_walk :: proc(
	manifest: ^Approval_Manifest_File, name: string, corpus_parent: posix.FD, corpus_stamp: Retained_Stamp,
	directory: string, source: []u8, pin: ^Pin, allocator: mem.Allocator,
) -> Result {
	entries_storage: [APPROVAL_DIRECTED_COUNT]Entry
	entries := entries_storage[:pin.limits.count]
	if issue := check_manifest(source, entries, pin); issue.err != .None do return {first = issue}
	if issue := approval_manifest_recheck(manifest, name, "Manifest_Before_Corpus"); issue.err != .None {
		return {first = issue}
	}
	if issue := approval_parent_recheck(corpus_parent, corpus_stamp, "Corpus_Parent"); issue.err != .None {
		return {first = issue}
	}
	// Entries borrow this same source. Neither they nor the input names
	// outlive this call. The nested walk owns all its descriptors and buffers.
	return validate_retained_inputs(corpus_parent, directory, entries, pin, allocator)
}
