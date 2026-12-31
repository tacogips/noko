#+build darwin
package deliverylocal

import "core:mem"
import "core:slice"
import "core:sys/posix"
import dd ".."

// lifetime: the caller lends the same IO latch, held descriptors, request,
// creation pins and immutable bytes through both calls. The caller retains
// r and out and tears them down even on failure. Only a clean stage open
// transfers the exact-size manifest allocation to the caller.
@(private)
release_open_stage_checked :: proc(workspace: ^Workspace, e: ^Release_Source_Expected,
                                    r: ^Release_Source_Read, creation: ^Stage_Creation,
                                    allocator: mem.Allocator, io: ^Read_IO_Check) -> ([]u8, Read_IO_Failure) {
	manifest, _ := release_open_stage_impl(workspace, e, r, creation, allocator, io, true, release_revalidation_close)
	return manifest, read_io_failure(io)
}

@(private)
release_revalidate_checked :: proc(r: ^Release_Source_Read, e: ^Release_Source_Expected, creation: ^Stage_Creation,
                                    build_bytes, manifest, evidence: []u8, out: ^Release_Source,
                                    lease: Release_Source_Lease, io: ^Read_IO_Check) -> Read_IO_Failure {
	release_revalidate_impl(r, e, creation, build_bytes, manifest, evidence, out, lease, io, true, release_revalidation_close)
	return read_io_failure(io)
}

@(private)
release_revalidation_close :: proc(fd: posix.FD) -> dd.Error {
	return .None if posix.close(fd) == .OK else .IO
}

@(private = "file")
release_revalidation_ready :: proc(r: ^Release_Source_Read, e: ^Release_Source_Expected, io: ^Read_IO_Check,
                                    $checked: bool) -> bool {
	when checked {
		if r != nil do read_io_cleanup(io, checked, r.cleanup)
		if !read_io_ready(io, checked) do return false
		if r == nil || e == nil {
			read_io_primary(io, checked, .Invalid)
			return false
		}
	}
	return true
}

@(private)
release_open_stage_impl :: proc(workspace: ^Workspace, e: ^Release_Source_Expected,
                                 r: ^Release_Source_Read, creation: ^Stage_Creation, allocator: mem.Allocator,
                                 io: ^Read_IO_Check, $checked: bool, $release: proc(posix.FD) -> dd.Error) -> ([]u8, dd.Error) {
	if !release_revalidation_ready(r, e, io, checked) do return nil, read_io_primary(io, checked)
	fd, manifest, outcome := open_staged_impl(workspace, e.bundle, allocator, io, checked)
	when checked {
		read_io_primary(io, checked, outcome.primary)
		read_io_cleanup(io, checked, outcome.cleanup)
	} else {
		r.cleanup = first_error(r.cleanup, outcome.cleanup)
	}

	err := outcome.primary
	if err == .None && r.cleanup == .None && read_io_ready(io, checked) {
		err = release_check_open_stage(r, fd, e.workspace.id.device, manifest, creation, io, checked)
	}
	if fd >= 0 {
		closed := release(fd)
		when checked do read_io_cleanup(io, checked, closed)
		else {
			if closed != .None do r.cleanup = closed
		}
	}
	if err != .None || r.cleanup != .None || !read_io_ready(io, checked) {
		if manifest != nil do read_io_cleanup(io, checked, read_io_free_error(delete(manifest, allocator)))
		return nil, read_io_primary(io, checked, err)
	}
	return manifest, .None
}

@(private = "file")
release_check_open_stage :: proc(r: ^Release_Source_Read, fd: posix.FD, device: u64, manifest: []u8,
                                  creation: ^Stage_Creation, io: ^Read_IO_Check, $checked: bool) -> dd.Error {
	box := &r.stage_box
	when checked {
		if !box.held do return read_io_primary(io, checked, .Invalid)
		if identity(box.node.stat).device != device do return read_io_primary(io, checked, .Identity)
		// This view borrows the fd returned by open_staged. Verify that
		// descriptor against the first box's exact observation before the
		// currency helper's last tick. The outer call owns the close.
		view := Release_Source_Node{held = true, parent = box.parent, fd = fd, leaf = box.leaf,
		                            mode = box.mode, node = box.node}
		ok, failure := release_node_current_checked(&view, io)
		if failure != {} do return failure.primary
		if !ok do return read_io_primary(io, checked, .Identity)
	} else {
		held, ok := verify_install_node(box.parent, release_node_leaf(box), fd, box.mode, device)
		if !ok || !same_node(held, box.node) do return .Identity
	}
	err: dd.Error
	when checked {
		err = release_readback_checked(&r.bundle_record, manifest, io).primary
	} else {
		err = release_readback(&r.bundle_record, manifest)
	}
	if err != .None || !read_io_ready(io, checked) do return err
	return verify_stage_tree_impl(fd, dd.BUNDLE_NAME, device, creation, &r.cleanup, io, checked, close_install_read_checked)
}

@(private = "file")
release_revalidate_reopen :: proc(node: ^Release_Source_Node, bytes: []u8, limit: u64, cleanup: ^dd.Error,
                                  io: ^Read_IO_Check, $checked: bool) -> dd.Error {
	when checked {
		// A different length is refused by the reopen's pinned size
		// check in its original position, without reading those bytes.
		if node.node.stat.st_size == posix.off_t(len(bytes)) && u64(len(bytes)) > limit {
			return read_io_primary(io, checked, .Bounds)
		}
		return release_reopen_checked(node, bytes, io).primary
	}
	return release_reopen(node, bytes, cleanup)
}

@(private)
release_revalidate_impl :: proc(r: ^Release_Source_Read, e: ^Release_Source_Expected, creation: ^Stage_Creation,
                                 build_bytes, manifest, evidence: []u8, out: ^Release_Source, lease: Release_Source_Lease,
                                 io: ^Read_IO_Check, $checked: bool, $release: proc(posix.FD) -> dd.Error) -> dd.Error {
	if !release_revalidation_ready(r, e, io, checked) do return read_io_primary(io, checked)
	err: dd.Error
	when checked do err = release_box_names_checked(r, io).primary
	else do err = release_box_names(r)
	if err != .None || r.cleanup != .None || !read_io_ready(io, checked) do return err
	err = release_revalidate_reopen(&r.build_record, build_bytes, dd.MAX_RECORD_BYTES, &r.cleanup, io, checked)
	if err != .None || r.cleanup != .None || !read_io_ready(io, checked) do return err
	err = release_revalidate_reopen(&r.bundle_record, manifest, dd.MAX_RECORD_BYTES, &r.cleanup, io, checked)
	if err != .None || r.cleanup != .None || !read_io_ready(io, checked) do return err

	// Reload the named evidence independently. Keep the first descriptor
	// held by r, and close the second one before allowing any member work.
	node: Release_Source_Node
	original := &r.evidence
	when checked {
		if !original.held || original.leaf[len(original.leaf)-1] != 0 do return read_io_primary(io, checked, .Invalid)
		err = release_open_node_checked(&node, original.parent, release_node_leaf(original), original.mode,
		                                e.workspace.id.device, io).primary
	} else {
		err = release_open_node(&node, original.parent, release_node_leaf(original), original.mode,
		                        e.workspace.id.device, &r.cleanup)
	}
	if node.held {
		if err == .None && read_io_ready(io, checked) {
			err = release_revalidate_evidence(original, &node, e, creation, evidence, io, checked)
		}
		closed := release(node.fd)
		when checked do read_io_cleanup(io, checked, closed)
		else {
			if closed != .None do r.cleanup = closed
		}
	}
	if err != .None || r.cleanup != .None || !read_io_ready(io, checked) do return err

	when checked {
		if out == nil do return read_io_primary(io, checked, .Invalid)
	}
	for part, i in install_layout {
		if part.kind == .Directory do continue
		bytes := out.files[i]
		err = release_revalidate_reopen(&r.app[i+1], bytes, member_limit(i), &r.cleanup, io, checked)
		if err != .None || r.cleanup != .None || !read_io_ready(io, checked) do return err
		if part.kind == .Executable {
			err = release_revalidate_reopen(&r.images[part.role], bytes, dd.MAX_IMAGE_BYTES, &r.cleanup, io, checked)
			if err != .None || r.cleanup != .None || !read_io_ready(io, checked) do return err
		}
	}
	err = verify_stage_tree_impl(r.stage_box.fd, dd.BUNDLE_NAME, e.workspace.id.device, creation, &r.cleanup,
	                             io, checked, close_install_read_checked)
	if err != .None || r.cleanup != .None || !read_io_ready(io, checked) do return err
	when checked {
		if lease.current == nil do return read_io_primary(io, checked, .Authority)
	}
	// This is the original mandatory current site. A veto-only progress
	// sample cannot stand in for it, and a lease refusal must latch first.
	err = read_io_primary(io, checked, lease.current(lease.data))
	if err != .None || !read_io_ready(io, checked) do return err
	return release_nodes_current_impl(r, io, checked)
}

@(private = "file")
release_revalidate_evidence :: proc(original, node: ^Release_Source_Node, e: ^Release_Source_Expected,
                                     creation: ^Stage_Creation, evidence: []u8, io: ^Read_IO_Check,
                                     $checked: bool) -> dd.Error {
	reloaded: [STAGE_METADATA_SIZE]u8
	if !same_node(node.node, original.node) do return read_io_primary(io, checked, .Identity)
	when checked {
		ok, failure := release_node_current_checked(original, io)
		if failure != {} do return failure.primary
		if !ok do return read_io_primary(io, checked, .Identity)
	} else {
		if !release_node_current(original) do return .Identity
	}
	if node.node.stat.st_size != len(reloaded) do return read_io_primary(io, checked, .Identity)
	err := read_exact_impl(node.fd, reloaded[:], 0, io, checked)
	if err != .None || !read_io_ready(io, checked) do return err
	pins, parsed := release_decode_evidence_impl(reloaded[:], e.workspace.id, e.bundle, io, checked)
	if parsed != .None || !read_io_ready(io, checked) do return read_io_primary(io, checked, parsed)
	when checked {
		if creation == nil do return read_io_primary(io, checked, .Invalid)
	}
	// Both comparisons are bounded by the fixed evidence record size.
	if !read_io_tick(io, checked, 1) do return read_io_primary(io, checked)
	if pins != creation^ || !slice.equal(reloaded[:], evidence) do return read_io_primary(io, checked, .Identity)
	if !read_io_tick(io, checked, 0) do return read_io_primary(io, checked)
	when checked {
		reloaded_current, reloaded_failure := release_node_current_checked(node, io)
		if reloaded_failure != {} do return reloaded_failure.primary
		if !reloaded_current do return read_io_primary(io, checked, .Identity)
	} else {
		if !release_node_current(node) do return .Identity
	}
	return .None
}
