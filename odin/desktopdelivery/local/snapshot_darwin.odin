#+build darwin
package deliverylocal

import "core:crypto/sha2"
import "core:strings"
import "core:sys/posix"
import "core:time"
import dd ".."

@(private)
MAX_INPUT_ENTRIES :: 250_000
@(private)
MAX_INPUT_BYTES :: 64 * 1024 * 1024 * 1024
@(private)
MAX_INPUT_FILE :: 2 * 1024 * 1024 * 1024
@(private)
MAX_INPUT_DEPTH :: 64
@(private)
INPUT_SCAN_TIME :: 180 * time.Second

@(private)
Snapshot_Walk :: struct {
	hash: sha2.Context_256,
	entries, total: u64,
	workspace: ^Workspace,
	start: time.Tick,
}

@(private)
hash_u64 :: proc(h: ^sha2.Context_256, value: u64) {
	encoded := u64be(value)
	sha2.update(h, (^[8]u8)(&encoded)^[:])
}

@(private)
hash_text :: proc(h: ^sha2.Context_256, text: string) {
	hash_u64(h, u64(len(text)))
	sha2.update(h, transmute([]u8)text)
}

@(private)
scan_stop :: proc(walk: ^Snapshot_Walk) -> dd.Error {
	if cancelled(walk.workspace) do return .Cancelled
	return .Timeout if time.tick_since(walk.start) >= INPUT_SCAN_TIME else .None
}

@(private)
hash_open_file :: proc(walk: ^Snapshot_Walk, node: Node) -> dd.Error {
	size := node.stat.st_size
	if size < 0 || u64(size) > MAX_INPUT_FILE || u64(size) > MAX_INPUT_BYTES - walk.total do return .Bounds
	walk.total += u64(size)
	hash_u64(&walk.hash, u64(size))
	buffer: [64 * 1024]u8
	for at := 0; at < int(size); {
		if stopped := scan_stop(walk); stopped != .None do return stopped
		count := min(len(buffer), int(size) - at)
		err := read_exact(node.fd, buffer[:count], at)
		if err != .None do return err
		sha2.update(&walk.hash, buffer[:count])
		at += count
	}
	return .None
}

@(private)
snapshot_entry :: proc(walk: ^Snapshot_Walk, dir: posix.FD, name: string, depth, path_length: int) -> dd.Error {
	if err := scan_stop(walk); err != .None do return err
	if walk.entries >= MAX_INPUT_ENTRIES || name == ".git" || path_length + len(name) + 1 >= PATH_CAP do return .Bounds
	walk.entries += 1
	buffer: [256]u8
	leaf := leaf_c(name, &buffer)
	s, observed := named_stat(dir, leaf)
	if observed != .None do return observed
	kind := mode_of(s) & TYPE_MASK
	if kind != FILE_MODE && kind != DIR_MODE do return .Identity
	node, err := open_node(dir, leaf, kind, 0)
	if err != .None do return err
	hash_text(&walk.hash, name)
	hash_u64(&walk.hash, u64(mode_of(node.stat)))
	if kind == DIR_MODE {
		err = snapshot_dir(walk, node.fd, depth+1, path_length+len(name)+1)
	} else {
		err = hash_open_file(walk, node)
	}
	return finish_node(dir, leaf, node, true, err)
}

@(private)
snapshot_dir :: proc(walk: ^Snapshot_Walk, dir: posix.FD, depth, path_length: int) -> dd.Error {
	if depth > MAX_INPUT_DEPTH do return .Bounds
	names, listed := list_names(dir, MAX_INPUT_ENTRIES - int(walk.entries), context.allocator)
	if listed != .None do return listed
	defer free_names(&names)
	hash_u64(&walk.hash, u64(len(names)))
	for name in names {
		if err := snapshot_entry(walk, dir, name, depth, path_length); err != .None do return err
	}
	return .None
}

@(private)
snapshot_tree :: proc(workspace: ^Workspace, fd: posix.FD, path_length: int) -> (dd.Digest, dd.Error) {
	walk := Snapshot_Walk{workspace = workspace, start = time.tick_now()}
	before, after: posix.stat_t
	if posix.fstat(fd, &before) != .OK do return {}, .IO
	sha2.init_256(&walk.hash)
	hash_text(&walk.hash, "noko-desktop-input-tree/v1")
	err := snapshot_dir(&walk, fd, 0, path_length)
	if err != .None do return {}, err
	if posix.fstat(fd, &after) != .OK || !stable(before, after) do return {}, .Stale
	digest: dd.Digest
	sha2.final(&walk.hash, digest[:])
	return digest, .None
}

// Observe a complete, private exported input tree. A trusted launcher uses this
// only after comparing the export and prepared dependencies to reviewed
// sources. An operation must receive its expected digest independently.
snapshot_digest :: proc(fd: posix.FD, expected: dd.Root_ID) -> (dd.Digest, dd.Error) {
	d, err := directory_open(fd, expected)
	if err != .None do return {}, err
	digest, observed := snapshot_tree(nil, d.fd, d.length)
	if !directory_current(&d) do observed = .Stale
	err = first_error(directory_close(&d), observed)
	if err != .None do return {}, err
	return digest, .None
}

@(private)
open_input_path :: proc(root: ^Directory, relative: string, kind: u16) -> (Node, dd.Error) {
	if root == nil || !root.held || relative == "" || relative[len(relative)-1] == '/' do return {}, .Invalid
	parent := root.fd
	rest := relative
	node: Node
	for rest != "" {
		end := strings.index_byte(rest, '/')
		part := rest if end < 0 else rest[:end]
		buffer: [256]u8
		leaf := leaf_c(part, &buffer)
		expected_kind := kind if end < 0 else DIR_MODE
		child, opened := open_node(parent, leaf, expected_kind, 0)
		closed := close_fd(parent) if parent != root.fd else dd.Error.None
		if opened != .None do return {}, first_error(closed, opened)
		if closed != .None do return {}, first_error(close_fd(child.fd), closed)
		node = child
		parent = child.fd
		if end < 0 do break
		rest = rest[end+1:]
	}
	return node, .None
}

@(private)
input_component :: proc(workspace: ^Workspace, root: ^Directory, path: string, kind: u16) -> (dd.Digest, dd.Error) {
	node, opened := open_input_path(root, path, kind)
	if opened != .None do return {}, opened
	digest: dd.Digest
	err: dd.Error
	if kind == DIR_MODE {
		digest, err = snapshot_tree(workspace, node.fd, root.length+1+len(path))
	} else {
		walk := Snapshot_Walk{workspace = workspace, start = time.tick_now()}
		sha2.init_256(&walk.hash)
		err = hash_open_file(&walk, node)
		sha2.final(&walk.hash, digest[:])
		if node.stat.st_size == 0 do err = .Bounds
	}
	after: posix.stat_t
	if posix.fstat(node.fd, &after) != .OK || !stable(node.stat, after) do err = .Stale
	err = first_error(close_fd(node.fd), err)
	if err != .None do return {}, err
	return digest, .None
}
