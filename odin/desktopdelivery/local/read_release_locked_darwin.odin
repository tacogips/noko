#+build darwin
package deliverylocal

import "core:mem"
import "core:strings"
import "core:sys/posix"
import dd ".."

// lifetime: progress.data, the original lease, workspace and metadata owner,
// and the independent request are borrowed synchronously. The caller owns
// the returned snapshot only on success and destroys it with release_source_destroy.
read_release_source_checked :: proc(workspace: ^Workspace, expected: Release_Source_Expected,
                                    lease: Release_Source_Lease, allocator: mem.Allocator,
                                    progress: Read_Progress) -> (Release_Source, dd.Outcome) {
	// Validate the borrowed progress at its first use, after the original
	// argument checks, so a missing progress adapter cannot mask them.
	check := Read_Progress_Check{progress = progress}
	io := Read_IO_Check{progress = &check}
	return read_release_source_impl(workspace, expected, lease, allocator, &io, true)
}

@(private)
release_locked_open :: proc(node: ^Release_Source_Node, parent: posix.FD, name: cstring, mode: u16,
                             device: u64, cleanup: ^dd.Error, io: ^Read_IO_Check, $checked: bool) -> dd.Error {
	when checked do return release_open_node_checked(node, parent, name, mode, device, io).primary
	return release_open_node(node, parent, name, mode, device, cleanup)
}

@(private)
release_locked_image :: proc(node: ^Release_Source_Node, slot: ^[]u8, member: dd.Member,
                              allocator: mem.Allocator, io: ^Read_IO_Check, $checked: bool) -> dd.Error {
	bytes: []u8
	when checked {
		failure: Read_IO_Failure
		bytes, failure = release_read_checked(node, dd.MAX_IMAGE_BYTES, allocator, io)
		if failure != {} do return failure.primary
	} else {
		err: dd.Error
		bytes, err = release_read(node, dd.MAX_IMAGE_BYTES, allocator)
		if err != .None do return err
	}
	slot^ = bytes
	if u64(len(bytes)) != member.length do return read_io_primary(io, checked, .Pin)
	digest := hash_bytes_impl(bytes, io, checked)
	if !read_io_ready(io, checked) do return read_io_primary(io, checked)
	if digest != member.digest do return read_io_primary(io, checked, .Pin)
	when checked {
		if !valid_image_impl(bytes, io.progress, true) do return read_io_primary(io, checked, .Image)
	} else {
		if !valid_image(bytes) do return .Image
	}
	return .None
}

@(private)
release_locked_clone_version :: proc(version: string, allocator: mem.Allocator,
                                      io: ^Read_IO_Check) -> (string, dd.Error) {
	kept, allocation := strings.clone(version, allocator)
	if allocation != nil || kept == "" do return "", read_io_primary(io, true, .Allocation)
	if kept != version {
		err := read_io_primary(io, true, .Allocation)
		read_io_cleanup(io, true, read_io_free_error(delete(kept, allocator)))
		return "", err
	}
	return kept, .None
}

@(private)
release_locked_free :: proc(bytes: []u8, allocator: mem.Allocator, io: ^Read_IO_Check, $checked: bool) {
	err := delete(bytes, allocator)
	read_io_cleanup(io, checked, read_io_free_error(err))
}

@(private)
release_locked_discard :: proc(out: ^Release_Source, io: ^Read_IO_Check) {
	if out.description.version != "" {
		read_io_cleanup(io, true, read_io_free_error(delete(out.description.version, out.allocator)))
	}
	#reverse for bytes in out.files {
		if bytes != nil do release_locked_free(bytes, out.allocator, io, true)
	}
	out^ = {}
}

@(private)
release_locked_outcome :: proc(err: dd.Error, io: ^Read_IO_Check, $checked: bool) -> dd.Outcome {
	when checked {
		read_io_primary(io, checked, err)
		failure := read_io_failure(io)
		result := refusal(failure.primary)
		result.cleanup = failure.cleanup
		if failure.cleanup != .None do result.decision, result.publication = .Recovery_Required, .Recovery_Required
		return result
	}
	return refusal(err)
}
