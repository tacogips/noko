#+build darwin
package deliverylocal

import "core:sys/posix"
import dd ".."

// lifetime: all three entry points borrow the same synchronous IO check
// and its latch through the final close. Parent and store FDs stay borrowed.
@(private)
load_stage_metadata_checked :: proc(workspace: ^Workspace, pin: dd.Bundle_Pin, io: ^Read_IO_Check) -> (Stage_Creation, Read_IO_Failure) {
	creation, _ := load_stage_metadata_impl(workspace, pin, nil, io, true, close_install_read_checked)
	return creation, read_io_failure(io)
}

@(private)
verify_stage_tree_checked :: proc(parent: posix.FD, leaf: cstring, device: u64, creation: ^Stage_Creation, io: ^Read_IO_Check) -> Read_IO_Failure {
	verify_stage_tree_impl(parent, leaf, device, creation, nil, io, true, close_install_read_checked)
	return read_io_failure(io)
}

@(private)
verify_stage_node_checked :: proc(parent: posix.FD, leaf: cstring, mode: u16, device: u64, creation: ^Stage_Creation, member: int,
                                  io: ^Read_IO_Check) -> Read_IO_Failure {
	verify_stage_node_impl(parent, leaf, mode, device, creation, nil, member, io, true, close_install_read_checked)
	return read_io_failure(io)
}

@(private = "file")
stage_read_open :: proc(parent: posix.FD, leaf: cstring, mode: u16, device: u64, cleanup: ^dd.Error,
                        io: ^Read_IO_Check, $checked: bool) -> (posix.FD, Install_Node, dd.Error) {
	when checked {
		fd, node, failure := open_install_node_checked(parent, leaf, mode, device, io)
		return fd, node, failure.primary
	} else {
		return open_install_node(parent, leaf, mode, device, cleanup)
	}
}

@(private = "file")
stage_read_recheck :: proc(parent: posix.FD, leaf: cstring, fd: posix.FD, mode: u16, device: u64, node: Install_Node,
                           io: ^Read_IO_Check, $checked: bool) -> dd.Error {
	last: Install_Node
	when checked {
		last, _ = verify_install_node_checked(parent, leaf, fd, mode, device, io)
		if !read_io_ready(io, checked) do return read_io_primary(io, checked)
	} else {
		named: bool
		last, named = verify_install_node(parent, leaf, fd, mode, device)
		if !named do return .Identity
	}
	if !same_node(node, last) do return read_io_primary(io, checked, .Identity)
	return .None
}

@(private)
load_stage_metadata_impl :: proc(workspace: ^Workspace, pin: dd.Bundle_Pin, cleanup: ^dd.Error,
                                 io: ^Read_IO_Check, $checked: bool,
                                 $release: proc(posix.FD, ^Read_IO_Check) -> Read_IO_Failure) -> (Stage_Creation, dd.Error) {
	if !read_io_ready(io, checked) do return {}, read_io_primary(io, checked)
	when checked {
		if workspace == nil do return {}, read_io_primary(io, checked, .Invalid)
	}
	store := workspace.metadata_store
	if store == nil do return {}, .None
	if !directory_current_impl(store, io, checked) {
		when checked do return {}, read_io_primary(io, checked)
		return {}, .Identity
	}
	buffer: [64]u8
	name := pin_name("stage-metadata-", pin.generation, &buffer)
	when checked {
		_, exists, lookup := named_install_checked(store.fd, name, io)
		if !exists || !read_io_ready(io, checked) do return {}, lookup.primary
	} else {
		_, exists, lookup := named_install(store.fd, name)
		if lookup != .None || !exists do return {}, lookup
	}

	mode :: FILE_MODE | 0o400
	fd, node, err := stage_read_open(store.fd, name, mode, store.id.device, cleanup, io, checked)
	if fd < 0 do return {}, err
	bytes: [STAGE_METADATA_SIZE]u8
	ok := node.stat.st_size == len(bytes)
	when checked {
		if ok {
			read_install_checked(fd, bytes[:], 0, io)
		} else {
			read_io_primary(io, checked, .Identity)
		}
		if read_io_ready(io, checked) do stage_read_recheck(store.fd, name, fd, mode, store.id.device, node, io, checked)
		failure := release(fd, io)
		if failure != {} do return {}, failure.primary
	} else {
		ok = ok && read_install(fd, bytes[:], 0)
		err = stage_read_recheck(store.fd, name, fd, mode, store.id.device, node, io, checked)
		if posix.close(fd) != .OK {
			cleanup^ = .IO
			return {}, .IO
		}
		if !ok || err != .None do return {}, .Identity
	}
	if !directory_current_impl(store, io, checked) {
		when checked do return {}, read_io_primary(io, checked)
		return {}, .Identity
	}

	// The hash, comparisons and decode together process one fixed-size record.
	if !read_io_tick(io, checked, 1) do return {}, read_io_primary(io, checked)
	creation, decoded := decode_stage_metadata(bytes[:], workspace.directory.id, pin)
	if decoded != .None do return {}, read_io_primary(io, checked, decoded)
	if !read_io_tick(io, checked, 0) do return {}, read_io_primary(io, checked)
	return creation, .None
}

@(private = "file")
decode_stage_metadata :: proc(bytes: []u8, workspace: dd.Root_ID, pin: dd.Bundle_Pin) -> (Stage_Creation, dd.Error) {
	payload_end :: STAGE_METADATA_SIZE - len(dd.Digest{})
	sum := record_digest(bytes[:payload_end])
	if string(bytes[:len(STAGE_METADATA_MAGIC)]) != STAGE_METADATA_MAGIC ||
	   string(bytes[payload_end:]) != string(sum[:]) {
		return {}, .Identity
	}
	wire := Record_Wire{data = bytes[len(STAGE_METADATA_MAGIC):payload_end], reading = true, ok = true}
	id: dd.Root_ID
	pinned: dd.Bundle_Pin
	creation: Stage_Creation
	wire_stage_metadata(&wire, &id, &pinned, &creation)
	if !wire.ok || wire.offset != len(wire.data) || id != workspace || pinned != pin do return {}, .Identity
	return creation, .None
}

@(private)
verify_stage_tree_impl :: proc(parent: posix.FD, leaf: cstring, device: u64, creation: ^Stage_Creation, cleanup: ^dd.Error,
                               io: ^Read_IO_Check, $checked: bool,
                               $release: proc(posix.FD, ^Read_IO_Check) -> Read_IO_Failure) -> dd.Error {
	when checked {
		if !read_io_ready(io, checked) do return read_io_primary(io, checked)
		if !read_io_leaf_valid(leaf) do return read_io_primary(io, checked, .Invalid)
	} else {
		if leaf == nil || !valid_leaf(string(leaf)) do return .Invalid
	}
	return verify_stage_node_impl(parent, leaf, DIR_MODE | 0o755, device, creation, cleanup, -1, io, checked, release)
}

@(private)
verify_stage_node_impl :: proc(parent: posix.FD, leaf: cstring, mode: u16, device: u64, creation: ^Stage_Creation, cleanup: ^dd.Error,
                               member: int, io: ^Read_IO_Check, $checked: bool,
                               $release: proc(posix.FD, ^Read_IO_Check) -> Read_IO_Failure) -> dd.Error {
	when checked {
		if !read_io_ready(io, checked) do return read_io_primary(io, checked)
		if creation == nil || member < -1 || member >= dd.BUNDLE_MEMBER_COUNT {
			return read_io_primary(io, checked, .Invalid)
		}
	}
	fd, node, err := stage_read_open(parent, leaf, mode, device, cleanup, io, checked)
	if fd < 0 do return err
	if !stage_metadata_matches(node, creation.nodes[member+1]) {
		err = read_io_primary(io, checked, .Identity)
	} else if mode & TYPE_MASK == DIR_MODE {
		names: [dd.BUNDLE_MEMBER_COUNT]cstring
		expected: u16
		for part, i in install_layout {
			if part.parent != member do continue
			names[i] = part.name
			expected |= member_bit(i)
		}
		listed: u16
		when checked {
			failure: Read_IO_Failure
			listed, failure = list_install_checked(fd, names[:], io)
			err = failure.primary
		} else {
			listed, err = list_install(fd, names[:], cleanup)
		}
		if read_io_ready(io, checked) && err == .None && listed != expected {
			err = read_io_primary(io, checked, .Membership)
		}
		if read_io_ready(io, checked) && err == .None {
			for part, i in install_layout {
				if part.parent != member do continue
				err = verify_stage_node_impl(fd, part.name, part.mode, device, creation, cleanup, i, io, checked, release)
				if err != .None || !read_io_ready(io, checked) do break
			}
		}
	}
	when checked {
		if read_io_ready(io, checked) do stage_read_recheck(parent, leaf, fd, mode, device, node, io, checked)
		return release(fd, io).primary
	} else {
		if stage_read_recheck(parent, leaf, fd, mode, device, node, io, checked) != .None do err = .Identity
		if posix.close(fd) != .OK {
			cleanup^ = .IO
			if err == .None do err = .IO
		}
		return err
	}
}
