#+build darwin
package deliverylocal

import "core:strings"
import "core:sys/posix"
import dd ".."

// The launcher retains this independently pinned owner, outside the stage
// tree, under its exclusive run lease. It must outlive the borrowed binding.
workspace_bind_stage_metadata :: proc(workspace, store: ^Workspace) -> dd.Error {
	if workspace == nil || store == nil || workspace.metadata_store != nil ||
	   !directory_current(&workspace.directory) || !directory_current(&store.directory) ||
	   workspace.directory.id == store.directory.id ||
	   workspace.directory.id.device != store.directory.id.device {
		return .Authority
	}
	input := string(workspace.directory.path[:workspace.directory.length])
	custody := string(store.directory.path[:store.directory.length])
	if len(custody) > len(input) && strings.has_prefix(custody, input) && custody[len(input)] == '/' {
		return .Authority
	}
	workspace.metadata_store = &store.directory
	return .None
}

// Fixed producer inventory. Index zero is Noko.app and the other entries
// follow the canonical bundle member layout.
Stage_Creation :: struct {
	nodes: [dd.BUNDLE_MEMBER_COUNT + 1]Metadata_Pin,
}

@(private)
stage_metadata_matches :: proc(node: Install_Node, expected: Metadata_Pin) -> bool {
	if expected == {} do return node.stamp == METADATA_ABSENT
	return metadata_pin(node) == expected
}

// Used by the trusted stage producer while it owns a private parent.
stage_create_directory :: proc(parent: posix.FD, leaf: cstring, device: u64, creation: ^Stage_Creation, index: int, cleanup: ^dd.Error) -> (posix.FD, dd.Error) {
	if creation == nil || cleanup == nil || leaf == nil || index < 0 ||
	   index >= len(creation.nodes) || creation.nodes[index] != {} {
		return -1, .Invalid
	}
	if index == 0 {
		if string(leaf) != dd.BUNDLE_NAME do return -1, .Invalid
	} else {
		part := install_layout[index-1]
		if part.kind != .Directory || string(leaf) != string(part.name) do return -1, .Invalid
	}
	fd, node, err := fresh_directory(parent, leaf, device, cleanup)
	if err == .None do creation.nodes[index] = metadata_pin(node)
	return fd, err
}

stage_write_member :: proc(parent: posix.FD, leaf: cstring, device: u64, mode: u16, bytes: []u8, creation: ^Stage_Creation, index: int, cleanup: ^dd.Error) -> dd.Error {
	if creation == nil || cleanup == nil || leaf == nil || index < 1 ||
	   index >= len(creation.nodes) || creation.nodes[index] != {} {
		return .Invalid
	}
	part := install_layout[index-1]
	if part.kind == .Directory || string(leaf) != string(part.name) ||
	   mode != part.mode & 0o777 || len(bytes) == 0 || u64(len(bytes)) > member_limit(index-1) {
		return .Invalid
	}
	fd, node, err := fresh_file(parent, leaf, device, cleanup)
	if err != .None do return err
	creation.nodes[index] = metadata_pin(node)
	final_mode := FILE_MODE | mode
	changed, status := chmod_install_node(parent, leaf, fd, node, final_mode)
	err = status
	if err == .None && !write_install(fd, bytes) do err = .IO
	if err == .None {
		written, ok := verify_install_node(parent, leaf, fd, final_mode, device)
		if !ok || !node_changed_as_expected(changed, written, false, true) ||
		   written.stat.st_size != posix.off_t(len(bytes)) {
			err = .Identity
		} else if !install_sync(fd) {
			err = .IO
		} else {
			err = readback(fd, bytes)
			last, named := verify_install_node(parent, leaf, fd, final_mode, device)
			if !named || !same_node(written, last) do err = .Identity
		}
	}
	if posix.close(fd) != .OK {
		cleanup^ = .IO
		if err == .None do err = .IO
	}
	return err
}

@(private)
STAGE_METADATA_MAGIC :: "NOKO-STAGE-METADATA\x00\x01"
@(private)
STAGE_METADATA_SIZE :: len(STAGE_METADATA_MAGIC) + 16 + 48 + (dd.BUNDLE_MEMBER_COUNT + 1) * 49 + 32

@(private)
wire_stage_metadata :: proc(w: ^Record_Wire, workspace: ^dd.Root_ID, pin: ^dd.Bundle_Pin, creation: ^Stage_Creation) {
	wire_id(w, workspace)
	wire_pin(w, pin)
	for &node in creation.nodes {
		wire_id(w, &node.id)
		wire_stamp(w, &node.stamp)
		if node.id.inode == 0 || node.id.device != workspace.device || !valid_stamp(node.stamp, true) do w.ok = false
	}
}

// Seal creation evidence only after rewalking the complete staged tree.
// The store is launcher-owned, and a sealed name is never replaced.
stage_seal_metadata :: proc(workspace: ^Workspace, parent: posix.FD, leaf: cstring, pin: dd.Bundle_Pin, creation: Stage_Creation, cleanup: ^dd.Error) -> dd.Error {
	if workspace == nil || cleanup == nil || pin.generation == {} || pin.digest == {} ||
	   !directory_current(&workspace.directory) {
		return .Identity
	}
	device := workspace.directory.id.device
	evidence := creation
	if err := verify_stage_tree(parent, leaf, device, &evidence, cleanup); err != .None do return err
	store := workspace.metadata_store
	if store == nil do return .None
	if !directory_current(store) do return .Identity
	bytes: [STAGE_METADATA_SIZE]u8
	copy(bytes[:], STAGE_METADATA_MAGIC)
	payload_end :: STAGE_METADATA_SIZE - len(dd.Digest{})
	wire := Record_Wire{data = bytes[len(STAGE_METADATA_MAGIC):payload_end], ok = true}
	id, pinned := workspace.directory.id, pin
	wire_stage_metadata(&wire, &id, &pinned, &evidence)
	if !wire.ok || wire.offset != len(wire.data) do return .Record
	sum := record_digest(bytes[:payload_end])
	copy(bytes[payload_end:], sum[:])
	buffer: [64]u8
	name := pin_name("stage-metadata-", pin.generation, &buffer)
	// The evidence file carries no authority outside the private launcher
	// directory. Open exclusively, write once and seal its mode.
	fd, node, err := fresh_file(store.fd, name, device, cleanup)
	if err != .None do return err
	if !write_install(fd, bytes[:]) {
		err = .IO
	} else {
		written, ok := verify_install_node(store.fd, name, fd, FILE_MODE | 0o600, device)
		if !ok || !node_changed_as_expected(node, written, false, true) || written.stat.st_size != len(bytes) {
			err = .Identity
		} else {
			sealed, changed := chmod_install_node(store.fd, name, fd, written, FILE_MODE | 0o400)
			err = changed
			if err == .None && (!install_sync(fd) || !install_sync(store.fd)) do err = .IO
			if err == .None {
				err = readback(fd, bytes[:])
				last, named := verify_install_node(store.fd, name, fd, FILE_MODE | 0o400, device)
				if !named || !same_node(sealed, last) || !directory_current(store) do err = .Identity
			}
		}
	}
	if posix.close(fd) != .OK {
		cleanup^ = .IO
		if err == .None do err = .IO
	}
	return err
}

@(private)
load_stage_metadata :: proc(workspace: ^Workspace, pin: dd.Bundle_Pin, cleanup: ^dd.Error) -> (Stage_Creation, dd.Error) {
	store := workspace.metadata_store
	if store == nil do return {}, .None
	if !directory_current(store) do return {}, .Identity
	buffer: [64]u8
	name := pin_name("stage-metadata-", pin.generation, &buffer)
	_, exists, err := named_install(store.fd, name)
	if err != .None || !exists do return {}, err
	fd, node, opened := open_install_node(store.fd, name, FILE_MODE | 0o400, store.id.device, cleanup)
	if opened != .None do return {}, opened
	bytes: [STAGE_METADATA_SIZE]u8
	ok := node.stat.st_size == len(bytes) && read_install(fd, bytes[:], 0)
	last, named := verify_install_node(store.fd, name, fd, FILE_MODE | 0o400, store.id.device)
	if posix.close(fd) != .OK {
		cleanup^ = .IO
		return {}, .IO
	}
	if !ok || !named || !same_node(node, last) || !directory_current(store) do return {}, .Identity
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
	if !wire.ok || wire.offset != len(wire.data) || id != workspace.directory.id || pinned != pin do return {}, .Identity
	return creation, .None
}

@(private)
verify_stage_tree :: proc(parent: posix.FD, leaf: cstring, device: u64, creation: ^Stage_Creation, cleanup: ^dd.Error) -> dd.Error {
	if leaf == nil || !valid_leaf(string(leaf)) do return .Invalid
	return verify_stage_node(parent, leaf, DIR_MODE | 0o755, device, creation, cleanup, -1)
}

@(private)
verify_stage_node :: proc(parent: posix.FD, leaf: cstring, mode: u16, device: u64, creation: ^Stage_Creation, cleanup: ^dd.Error, member: int) -> dd.Error {
	fd, node, err := open_install_node(parent, leaf, mode, device, cleanup)
	if err != .None do return err
	if !stage_metadata_matches(node, creation.nodes[member+1]) {
		err = .Identity
	} else if mode & TYPE_MASK == DIR_MODE {
		names: [dd.BUNDLE_MEMBER_COUNT]cstring
		expected: u16
		for part, i in install_layout {
			if part.parent != member do continue
			names[i] = part.name
			expected |= member_bit(i)
		}
		listed, status := list_install(fd, names[:], cleanup)
		err = status
		if err == .None && listed != expected do err = .Membership
		if err == .None {
			for part, i in install_layout {
				if part.parent != member do continue
				err = verify_stage_node(fd, part.name, part.mode, device, creation, cleanup, i)
				if err != .None do break
			}
		}
	}
	last, named := verify_install_node(parent, leaf, fd, mode, device)
	if !named || !same_node(node, last) do err = .Identity
	if posix.close(fd) != .OK {
		cleanup^ = .IO
		if err == .None do err = .IO
	}
	return err
}
