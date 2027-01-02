#+build darwin
package imagenative

import "core:sys/posix"
import dd "../../desktopdelivery"

@(private)
read_tree_progress :: #force_inline proc($checked: bool, c: ^Read_Checks, units: u64) -> bool {
	when checked {
		return read_file_progress(c, units)
	} else {
		return true
	}
}

// These adapters are passive. lifetime: c borrows the same operation latch
// as its caller. The walk, pins, descriptors and immutable expected bytes
// are synchronous borrows. Invalid is a veto placeholder only if c.stopped.
// Discard a failed walk, retain its first cleanup, and consume the full latch
// before mapping a placeholder. A local failure leaves the latch to the caller.
@(private)
read_tree_failure :: proc(c: ^Read_Checks, primary, cleanup: dd.Error) -> Held_Tree_Failure {
	if c != nil && c.stopped && cleanup != .None {
		_ = read_stop(c, {.Unknown, .IO, cleanup})
	}
	return {primary, cleanup}
}

@(private)
read_tree_fd_stat :: proc(c: ^Read_Checks, fd: posix.FD) -> (posix.stat_t, dd.Error) {
	st: posix.stat_t
	if err := held_tree_fd_stat_impl(fd, &st, true, c); err != .None do return {}, err
	if !read_file_progress(c, 0) do return {}, .Invalid
	return st, .None
}

@(private)
read_tree_named :: proc(c: ^Read_Checks, fd: posix.FD, leaf: cstring) -> (posix.stat_t, dd.Error) {
	st: posix.stat_t
	if err := held_tree_named_impl(fd, leaf, &st, true, c); err != .None do return {}, err
	if !read_file_progress(c, 0) do return {}, .Invalid
	return st, .None
}

// Success transfers the descriptor. Veto after acquisition closes it here.
@(private)
read_tree_open :: proc(c: ^Read_Checks, parent: posix.FD, leaf: cstring, directory: bool) -> (posix.FD, Held_Tree_Failure) {
	fd, err := held_tree_open_impl(parent, leaf, directory, true, c)
	if err != .None do return -1, {primary = err}
	if !read_file_progress(c, 0) {
		cleanup := dd.Error.IO if posix.close(fd) != .OK else dd.Error.None
		return -1, read_tree_failure(c, .Invalid, cleanup)
	}
	return fd, {}
}

// Success transfers the node descriptor. Build in scratch and release any
// partial acquisition before returning failure.
@(private)
read_tree_open_node :: proc(
	c: ^Read_Checks, parent: posix.FD, leaf: cstring, directory: bool,
	mode: u16, id: dd.Root_ID, owner: posix.uid_t, max_bytes: u64,
) -> (Held_Tree_Node, Held_Tree_Failure) {
	node: Held_Tree_Node
	err := held_tree_open_node_impl(&node, parent, leaf, directory, mode, id, owner, max_bytes, true, c)
	if err == .None do return node, {}
	cleanup := dd.Error.IO if node.open && posix.close(node.fd) != .OK else dd.Error.None
	return {}, read_tree_failure(c, err, cleanup)
}

@(private)
read_tree_list :: proc(
	c: ^Read_Checks, walk: ^Held_Tree_Walk, fd: posix.FD, slot: Held_Tree_Slot, enclosing := false, outer := false,
) -> ([Held_Tree_Slot]u64, Held_Tree_Failure) {
	if walk.cleanup != .None do return {}, read_tree_failure(c, .None, walk.cleanup)
	inodes, err := held_tree_list_impl(walk, fd, slot, enclosing, outer, true, c, posix.readdir, posix.closedir)
	return inodes, read_tree_failure(c, err, walk.cleanup)
}

@(private)
read_tree_match_bytes :: proc(c: ^Read_Checks, fd: posix.FD, expected: []u8) -> dd.Error {
	return held_tree_match_bytes_impl(fd, expected, true, c, held_file_system_pread)
}

@(private)
read_tree_readonly :: proc(c: ^Read_Checks, fd: posix.FD) -> dd.Error {
	return held_tree_readonly_impl(fd, true, c, posix.fstatvfs)
}

@(private)
read_tree_parent_edge :: proc(c: ^Read_Checks, walk: ^Held_Tree_Walk) -> Held_Tree_Failure {
	if walk.cleanup != .None do return read_tree_failure(c, .None, walk.cleanup)
	err := held_tree_parent_edge_impl(walk, true, c)
	return read_tree_failure(c, err, walk.cleanup)
}

@(private)
read_tree_node_edge :: proc(c: ^Read_Checks, walk: ^Held_Tree_Walk, slot: Held_Tree_Slot) -> Held_Tree_Failure {
	if walk.cleanup != .None do return read_tree_failure(c, .None, walk.cleanup)
	err := held_tree_node_edge_impl(walk, slot, true, c)
	return read_tree_failure(c, err, walk.cleanup)
}

@(private)
read_tree_check_metadata :: proc(
	c: ^Read_Checks, walk: ^Held_Tree_Walk, fd: posix.FD, identity: Held_Metadata_Identity,
	scope: Held_Metadata_Scope, pin: Held_Tree_Node_Pin, ticket: Held_Metadata_Ticket, check: Held_Metadata_Ticket_Check,
) -> (Held_Metadata_Ticket_Value, Held_Tree_Failure) {
	if walk.cleanup != .None do return {}, read_tree_failure(c, .None, walk.cleanup)
	value, err := held_tree_check_metadata_impl(walk, fd, identity, scope, pin, ticket, check, true, c)
	return value, read_tree_failure(c, err, walk.cleanup)
}

@(private)
read_tree_check_node_metadata :: proc(c: ^Read_Checks, walk: ^Held_Tree_Walk, slot: Held_Tree_Slot) -> Held_Tree_Failure {
	if walk.cleanup != .None do return read_tree_failure(c, .None, walk.cleanup)
	err := held_tree_check_node_metadata_impl(walk, slot, true, c)
	return read_tree_failure(c, err, walk.cleanup)
}

@(private)
read_tree_check_parent :: proc(c: ^Read_Checks, walk: ^Held_Tree_Walk) -> Held_Tree_Failure {
	if walk.cleanup != .None do return read_tree_failure(c, .None, walk.cleanup)
	err := held_tree_check_parent_impl(walk, true, c)
	return read_tree_failure(c, err, walk.cleanup)
}

@(private)
read_tree_begin :: proc(c: ^Read_Checks, walk: ^Held_Tree_Walk) -> Held_Tree_Failure {
	if walk.cleanup != .None do return read_tree_failure(c, .None, walk.cleanup)
	err := held_tree_begin_impl(walk, true, c)
	return read_tree_failure(c, err, walk.cleanup)
}

@(private)
read_tree_recheck :: proc(c: ^Read_Checks, walk: ^Held_Tree_Walk) -> Held_Tree_Failure {
	if walk.cleanup != .None do return read_tree_failure(c, .None, walk.cleanup)
	err := held_tree_recheck_impl(walk, true, c)
	return read_tree_failure(c, err, walk.cleanup)
}
