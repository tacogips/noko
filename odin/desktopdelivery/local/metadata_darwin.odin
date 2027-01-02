#+build darwin
package deliverylocal

import "core:crypto/sha2"
import "core:sys/posix"
import dd ".."

@(private)
Metadata_Stamp :: struct #packed {
	tag: u8,
	digest: dd.Digest,
}

@(private)
METADATA_ABSENT :: Metadata_Stamp{tag = 1}
@(private)
PROVENANCE_NAME :: "com.apple.provenance\x00"
@(private)
PROVENANCE_LIMIT :: 4096

foreign import metadata_libc "system:c"
@(default_calling_convention = "c")
foreign metadata_libc {
	@(private, link_name = "flistxattr")
	install_xattrs :: proc(fd: i32, buffer: rawptr, size: uint, flags: i32) -> int ---
	@(private, link_name = "fgetxattr")
	install_getxattr :: proc(fd: i32, name: cstring, buffer: rawptr, size: uint, position: u32, flags: i32) -> int ---
}

@(private)
valid_stamp :: proc(stamp: Metadata_Stamp, used: bool) -> bool {
	if !used do return stamp == {}
	return stamp == METADATA_ABSENT || (stamp.tag == 2 && stamp.digest != {})
}

@(private)
DARWIN_ENOATTR :: i32(93)

@(private)
Metadata_Reader :: struct {
	user: rawptr,
	list: proc(rawptr, posix.FD, []u8) -> int,
	get: proc(rawptr, posix.FD, []u8) -> (int, i32),
}

@(private)
list_provenance :: proc(_: rawptr, fd: posix.FD, bytes: []u8) -> int {
	return install_xattrs(i32(fd), raw_data(bytes), uint(len(bytes)), 0)
}

@(private)
get_provenance :: proc(_: rawptr, fd: posix.FD, bytes: []u8) -> (int, i32) {
	n := install_getxattr(i32(fd), "com.apple.provenance", raw_data(bytes), uint(len(bytes)), 0, 0)
	return n, install_errno()^
}

// The list must agree with an exact-name probe, including when it is empty.
@(private)
read_provenance :: proc(reader: Metadata_Reader, fd: posix.FD, value: ^[PROVENANCE_LIMIT]u8) -> int {
	names: [len(PROVENANCE_NAME)]u8
	n := reader.list(reader.user, fd, nil)
	if n != 0 && n != len(names) do return -1
	if reader.list(reader.user, fd, names[:]) != n do return -1
	if n != 0 && string(names[:]) != PROVENANCE_NAME do return -1
	size, why := reader.get(reader.user, fd, nil)
	if n == 0 do return 0 if size == -1 && why == DARWIN_ENOATTR else -1
	if size <= 0 || size > len(value) do return -1
	read, _ := reader.get(reader.user, fd, value[:size])
	if read != size do return -1
	last, _ := reader.get(reader.user, fd, nil)
	if last != size do return -1
	return size
}

@(private)
observe_metadata :: proc(fd: posix.FD) -> Metadata_Stamp {
	return observe_provenance({list = list_provenance, get = get_provenance}, fd, no_acl(fd))
}

@(private)
observe_provenance :: proc(reader: Metadata_Reader, fd: posix.FD, acl_absent: bool) -> Metadata_Stamp {
	if !acl_absent do return {}
	first, second: [PROVENANCE_LIMIT]u8
	n := read_provenance(reader, fd, &first)
	if n < 0 do return {}
	if read_provenance(reader, fd, &second) != n || string(first[:n]) != string(second[:n]) do return {}
	if n == 0 do return METADATA_ABSENT
	length := [4]u8{u8(n), u8(n >> 8), 0, 0}
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)string("NOKO-PROVENANCE\x00"))
	sha2.update(&ctx, length[:])
	sha2.update(&ctx, first[:n])
	stamp := Metadata_Stamp{tag = 2}
	sha2.final(&ctx, stamp.digest[:])
	return stamp if valid_stamp(stamp, true) else {}
}

@(private)
Install_Node :: struct {
	stat: posix.stat_t,
	stamp: Metadata_Stamp,
}

@(private)
Metadata_Pin :: struct {
	id: dd.Root_ID,
	stamp: Metadata_Stamp,
}

@(private)
metadata_pin :: proc(node: Install_Node) -> Metadata_Pin {
	return {identity(node.stat), node.stamp}
}

@(private)
same_node :: proc(a, b: Install_Node) -> bool {
	return a.stamp == b.stamp && stable(a.stat, b.stat)
}

// Normalize only the fields affected by the operation just performed.
@(private)
node_changed_as_expected :: proc(before, after: Install_Node, mode, contents: bool) -> bool {
	normalized := after
	if mode || contents do normalized.stat.st_ctim = before.stat.st_ctim
	if mode do normalized.stat.st_mode = before.stat.st_mode
	if contents {
		normalized.stat.st_size = before.stat.st_size
		normalized.stat.st_mtim = before.stat.st_mtim
		if mode_of(before.stat) & TYPE_MASK == DIR_MODE do normalized.stat.st_nlink = before.stat.st_nlink
	}
	return same_node(before, normalized)
}

@(private)
renamed_node_matches :: proc(before, after: Install_Node) -> bool {
	normalized := after
	normalized.stat.st_ctim = before.stat.st_ctim
	return same_node(before, normalized)
}
