#+build darwin
package deliverylocal

import "core:mem"
import "core:sys/posix"
import dd ".."

// lifetime: every checked entry borrows the same synchronous IO check through
// its last observation and release. No helper replaces or resets its latch.
// Even after a partial open the caller owns the descriptors marked held.
@(private)
bundle_dirs_checked :: proc(tree: ^Bundle_Files, parent: posix.FD, app: cstring, io: ^Read_IO_Check) -> Read_IO_Failure {
	bundle_dirs_impl(tree, parent, app, 0, io, false, true)
	return read_io_failure(io)
}

// Consumes all held descriptors, including on failure or with a missing check.
@(private)
close_bundle_dirs_checked :: proc(tree: ^Bundle_Files, parent: posix.FD, app: cstring, unchanged: bool,
                                  io: ^Read_IO_Check) -> Read_IO_Failure {
	missing: Read_IO_Check
	active := io if io != nil else &missing
	close_bundle_dirs_impl(tree, parent, app, unchanged, active, true)
	return read_io_failure(active)
}

@(private)
verify_member_checked :: proc(dir: posix.FD, member: dd.Member, version: string, number: u64,
                               io: ^Read_IO_Check) -> Read_IO_Failure {
	verify_member_impl(dir, member, version, number, io, true)
	return read_io_failure(io)
}

@(private)
verify_tree_checked :: proc(tree: ^Bundle_Files, bundle: ^dd.Bundle, io: ^Read_IO_Check) -> Read_IO_Failure {
	verify_tree_impl(tree, bundle, io, true)
	return read_io_failure(io)
}

@(private)
inspect_tree_checked :: proc(parent: posix.FD, app: cstring, bundle: ^dd.Bundle, io: ^Read_IO_Check) -> (dd.Root_ID, Read_IO_Failure) {
	id, _ := inspect_tree_impl(parent, app, bundle, io, true)
	return id, read_io_failure(io)
}

// Only a clean outcome transfers the box FD and manifest to the caller.
@(private)
open_staged_checked :: proc(workspace: ^Workspace, pin: dd.Bundle_Pin, allocator: mem.Allocator,
                             io: ^Read_IO_Check) -> (posix.FD, []u8, dd.Outcome) {
	return open_staged_impl(workspace, pin, allocator, io, true)
}

@(private)
close_bundle_dirs_impl :: proc(tree: ^Bundle_Files, parent: posix.FD, app: cstring, unchanged: bool,
                               io: ^Read_IO_Check, $checked: bool) -> dd.Error {
	when checked {
		if tree == nil do return read_io_primary(io, checked, .Invalid)
		read_io_ready(io, checked)
	}
	names, parents := BUNDLE_DIR_NAMES, BUNDLE_DIR_PARENTS
	err: dd.Error
	#reverse for node, i in tree.dirs {
		if i not_in tree.held do continue
		old := parent if i == .App else tree.dirs[parents[i]].fd
		buffer: [256]u8
		leaf := app if i == .App else leaf_c(names[i], &buffer)
		finished := finish_node_impl(old, leaf, node, unchanged, .None, io, checked)
		when checked do err = finished
		else do err = first_error(err, finished)
	}
	tree.held = {}
	when checked do return read_io_primary(io, checked)
	return err
}

@(private)
verify_member_impl :: proc(dir: posix.FD, member: dd.Member, version: string, number: u64,
                           io: ^Read_IO_Check, $checked: bool) -> dd.Error {
	if !read_io_ready(io, checked) do return read_io_primary(io, checked)
	when checked {
		// Standalone callers get the same caps as members of a parsed record.
		limit: u64
		switch member.kind {
		case .Plist: limit = dd.MAX_RECORD_BYTES
		case .Icon: limit = dd.MAX_ICON_BYTES
		case .Executable: limit = dd.MAX_IMAGE_BYTES
		case .Invalid, .Directory: return read_io_primary(io, checked, .Membership)
		}
		if member.length == 0 || member.length > limit do return read_io_primary(io, checked, .Bounds)
		if len(member.name) > 256 do return read_io_primary(io, checked, .Invalid)
	}
	buffer: [256]u8
	leaf := member_leaf(member.name, &buffer)
	allocator := context.allocator
	bytes, err := read_leaf_impl(dir, leaf, member.mode, int(member.length), allocator, io, checked)
	if err != .None || !read_io_ready(io, checked) do return err
	// The allocation stays local. A release fault updates the caller's latch
	// before any checked caller can advance to the next member.
	defer read_io_cleanup(io, checked, read_io_free_error(delete(bytes, allocator)))
	if u64(len(bytes)) != member.length do return read_io_primary(io, checked, .Pin)
	digest := hash_bytes_impl(bytes, io, checked)
	if !read_io_ready(io, checked) do return read_io_primary(io, checked)
	if digest != member.digest do return read_io_primary(io, checked, .Pin)
	progress: ^Read_Progress_Check
	when checked do progress = io.progress
	#partial switch member.kind {
	case .Plist:
		if !read_io_tick(io, checked, 1) do return read_io_primary(io, checked)
		plist: [4096]u8
		if string(bytes) != render_plist(version, number, plist[:]) do return read_io_primary(io, checked, .Metadata)
		if !read_io_tick(io, checked, 0) do return read_io_primary(io, checked)
	case .Icon:
		if !valid_icon_impl(bytes, progress, checked) do return read_io_primary(io, checked, .Icon)
	case .Executable:
		if !valid_image_impl(bytes, progress, checked) do return read_io_primary(io, checked, .Image)
	}
	return .None
}

@(private)
verify_tree_impl :: proc(tree: ^Bundle_Files, bundle: ^dd.Bundle, io: ^Read_IO_Check, $checked: bool) -> dd.Error {
	if !read_io_ready(io, checked) do return read_io_primary(io, checked)
	when checked {
		if tree == nil || bundle == nil || tree.held != {.App, .Contents, .MacOS, .Resources} {
			return read_io_primary(io, checked, .Invalid)
		}
	}
	app, contents, macos, resources := APP_NAMES, CONTENTS_NAMES, MACOS_NAMES, RESOURCES_NAMES
	expected := [Bundle_Dir][]string{.App = app[:], .Contents = contents[:], .MacOS = macos[:], .Resources = resources[:]}
	for names, dir in expected {
		err := exact_names_impl(tree.dirs[dir].fd, names, io, checked)
		if err != .None || !read_io_ready(io, checked) do return err
	}
	parents := MEMBER_PARENT
	for m, i in bundle.members {
		if m.kind == .Directory do continue
		err := verify_member_impl(tree.dirs[parents[i]].fd, m, bundle.version, bundle.build_number, io, checked)
		if err != .None || !read_io_ready(io, checked) do return err
	}
	return .None
}

@(private)
inspect_tree_impl :: proc(parent: posix.FD, app: cstring, bundle: ^dd.Bundle,
                          io: ^Read_IO_Check, $checked: bool) -> (dd.Root_ID, dd.Error) {
	tree: Bundle_Files
	err := bundle_dirs_impl(&tree, parent, app, 0, io, false, checked)
	if err == .None && read_io_ready(io, checked) do err = verify_tree_impl(&tree, bundle, io, checked)
	closed := close_bundle_dirs_impl(&tree, parent, app, true, io, checked)
	when checked {
		if closed != .None || !read_io_ready(io, checked) do return {}, closed
	} else {
		if closed != .None do return {}, closed
		if err != .None do return {}, err
	}
	return identity(tree.dirs[.App].stat), .None
}

@(private)
open_staged_impl :: proc(workspace: ^Workspace, pin: dd.Bundle_Pin, allocator: mem.Allocator,
                         io: ^Read_IO_Check, $checked: bool) -> (posix.FD, []u8, dd.Outcome) {
	fd, _, err := workspace_descriptor_impl(workspace, io, checked)
	if err != .None || !read_io_ready(io, checked) do return -1, nil, staged_read_outcome(err, .None, false, io, checked)
	if pin.generation == {} || pin.digest == {} do return -1, nil, refusal(read_io_primary(io, checked, .Pin))
	buffer: [64]u8
	leaf := pin_name("stage-", pin.generation, &buffer)
	box, opened := open_node_impl(fd, leaf, DIR_MODE, 0o700, io, checked)
	if opened != .None || !read_io_ready(io, checked) do return -1, nil, staged_read_outcome(opened, .None, false, io, checked)
	names := STAGE_NAMES
	err = exact_names_impl(box.fd, names[:], io, checked)
	manifest: []u8
	if err == .None && read_io_ready(io, checked) {
		manifest, err = read_leaf_impl(box.fd, BUNDLE_RECORD, 0o600, dd.MAX_RECORD_BYTES, allocator, io, checked)
	}
	if err == .None && read_io_ready(io, checked) {
		// The entire canonical record and the tree encoding fit in one
		// bounded memory unit. Latch a parse failure before the return tick.
		if read_io_tick(io, checked, 1) {
			bundle, parsed := parse_bundle_record(manifest, pin)
			err = read_io_primary(io, checked, parsed)
			if err == .None && read_io_tick(io, checked, 0) {
				_, err = inspect_tree_impl(box.fd, dd.BUNDLE_NAME, &bundle, io, checked)
			}
		}
	}
	cleanup: dd.Error
	if err == .None && read_io_ready(io, checked) && workspace.metadata_store != nil {
		when checked {
			creation, loaded := load_stage_metadata_checked(workspace, pin, io)
			if loaded == {} do verify_stage_tree_checked(box.fd, dd.BUNDLE_NAME, identity(box.stat).device, &creation, io)
			err = read_io_primary(io, checked)
		} else {
			creation, loaded := load_stage_metadata(workspace, pin, &cleanup)
			err = loaded
			if err == .None do err = verify_stage_tree(box.fd, dd.BUNDLE_NAME, identity(box.stat).device, &creation, &cleanup)
		}
	}
	if err == .None && read_io_ready(io, checked) && !node_still_named_impl(fd, leaf, box, true, io, checked) {
		when checked do err = read_io_primary(io, checked)
		else do err = .Identity
	}
	if err == .None && read_io_ready(io, checked) do _, _, err = workspace_descriptor_impl(workspace, io, checked)
	if err != .None || cleanup != .None || !read_io_ready(io, checked) {
		read_io_cleanup(io, checked, read_io_free_error(delete(manifest, allocator)))
		closed := close_fd(box.fd)
		when checked do read_io_cleanup(io, checked, closed)
		else do cleanup = first_error(cleanup, closed)
		return -1, nil, staged_read_outcome(err, cleanup, true, io, checked)
	}
	return box.fd, manifest, refusal(.None)
}

@(private = "file")
staged_read_outcome :: proc(err, cleanup: dd.Error, held_box: bool, io: ^Read_IO_Check, $checked: bool) -> dd.Outcome {
	primary := err
	released := cleanup
	when checked {
		failure := read_io_failure(io)
		primary, released = failure.primary, failure.cleanup
	}
	outcome := refusal(primary)
	outcome.cleanup = released
	if (held_box && primary == .Identity) || released != .None {
		outcome.decision, outcome.publication = .Recovery_Required, .Recovery_Required
	}
	return outcome
}
