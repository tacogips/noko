#+build darwin
package custody

import "core:fmt"
import "core:sys/posix"
import dd "../../../../odin/desktopdelivery"
import local "../../../../odin/desktopdelivery/local"

@(private)
Disk_Stamp :: struct {
	tag: u8,
	digest: dd.Digest,
}

@(private)
Disk_Pin :: struct {id: dd.Root_ID, stamp: Disk_Stamp}

@(private)
Disk_Inventory :: struct {
	control, state, root: Disk_Pin,
	members: [dd.BUNDLE_MEMBER_COUNT]Disk_Pin,
}

@(private)
PROVENANCE :: "com.apple.provenance\x00"

// Public Status validates the complete tree, record, ACLs and xattr policy.
// These separate descriptor reads bind that verdict to the bytes and inodes
// used by the replay projection.
@(private)
read_stamp :: proc(s: Site, fd: posix.FD, leaf: string) -> (stamp: Disk_Stamp, ok: bool) {
	names: [len(PROVENANCE)]u8
	listed := list_xattr(i32(fd), raw_data(names[:]), len(names), 0)
	if listed != 0 && (listed != len(names) || string(names[:]) != PROVENANCE) {
		return {}, fail(s, fmt.tprintf("metadata.%s.names", leaf), "empty list or sole provenance", listed)
	}
	value: [len("NOKO-PROVENANCE\x00") + 4 + 4096]u8
	prefix :: "NOKO-PROVENANCE\x00"
	offset :: len(prefix) + 4
	size := get_xattr(i32(fd), "com.apple.provenance", nil, 0, 0, 0)
	why := posix.errno()
	if listed == 0 {
		if size == -1 && i32(why) == 93 do return {tag = 1}, true
		return {}, fail(s, fmt.tprintf("metadata.%s.absence", leaf), "ENOATTR on empty list", [2]int{size, int(why)})
	}
	if size <= 0 || size > len(value) - offset {
		return {}, fail(s, fmt.tprintf("metadata.%s.length", leaf), "1..4096 bytes", size)
	}
	n := get_xattr(i32(fd), "com.apple.provenance", &value[offset], uint(size), 0, 0)
	if !same(s, fmt.tprintf("metadata.%s.read", leaf), size, n) do return {}, false
	copy(value[:], prefix)
	value[len(prefix)], value[len(prefix) + 1] = u8(size), u8(size >> 8)
	digest := dd.digest_bytes(value[:offset + size])
	if digest == {} do return {}, fail(s, fmt.tprintf("metadata.%s.digest", leaf), "nonzero digest", digest)
	return {2, digest}, true
}

@(private)
disk_pin :: proc(s: Site, parent: posix.FD, leaf: cstring) -> (pin: Disk_Pin, ok: bool) {
	fd := posix.openat(parent, leaf, {.NOFOLLOW, .NONBLOCK, .CLOEXEC})
	if fd < 0 do return {}, fail(s, string(leaf), "named inventory inode", posix.errno())
	id := fd_identity(fd)
	first, observed := read_stamp(s, fd, string(leaf))
	if observed {
		second, read := read_stamp(s, fd, string(leaf))
		observed = read && same(s, "metadata.stable", first, second)
	}
	named, err := named_inode(parent, leaf)
	closed := same(s, "inventory.close", posix.result.OK, posix.close(fd))
	return {id, first}, closed && observed && id != {} &&
		same(s, "inventory.lookup", dd.Error.None, err) && same(s, "inventory.named.inode", id.inode, named)
}

@(private)
read_inventory :: proc(f: ^Fixture, slot: dd.Slot) -> (inventory: Disk_Inventory, ok: bool) {
	s := f.site
	inv: Disk_Inventory
	inv.control = disk_pin(s, f.install_fd, ".delivery-control") or_return
	inv.state = disk_pin(s, f.install_fd, STATE_RECORD) or_return
	inv.root = disk_pin(s, f.install_fd, local.slot_leaf(slot)) or_return
	app := posix.openat(f.install_fd, local.slot_leaf(slot), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if app < 0 do return {}, fail(s, "inventory.root.open", "installed tree", posix.errno())
	success := same(s, "inventory.root.descriptor", inv.root.id, fd_identity(app))
	for member, i in MEMBERS {
		if !success do break
		path: [256]u8
		copy(path[:], member.name)
		inv.members[i], success = disk_pin(s, app, cstring(raw_data(path[:])))
	}
	closed := same(s, "inventory.root.close", posix.result.OK, posix.close(app))
	return inv, success && closed
}

@(private)
stamp_class :: proc(d: ^Driver, name: string, stamp: Disk_Stamp) -> (class: Stamp, ok: bool) {
	if stamp.tag != 2 do return {int(stamp.tag), 0}, true
	for &digest, i in d.digests {
		if digest == {} do digest = stamp.digest
		if digest == stamp.digest do return {2, i + 1}, true
	}
	return {}, fail(d.fs.site, name, "one of two provenance digest classes", stamp)
}

@(private)
project_inventory :: proc(d: ^Driver, inv: Disk_Inventory) -> (inventory: Inventory, ok: bool) {
	class := Inventory{count = len(inv.members)}
	class.root = {1, stamp_class(d, "inventory.root.stamp", inv.root.stamp) or_return}
	class.sibling = {2, stamp_class(d, "inventory.sibling.stamp", inv.members[0].stamp) or_return}
	class.control = {20, stamp_class(d, "inventory.control.stamp", inv.control.stamp) or_return}
	class.state = {21, stamp_class(d, "inventory.state.stamp", inv.state.stamp) or_return}
	for member, i in MEMBERS {
		class.members[i] = {31 + i, stamp_class(d, member.name, inv.members[i].stamp) or_return}
	}
	return class, true
}

@(private)
compare_live_inventory :: proc(s: Site, field: string, expected, actual: Disk_Inventory) -> bool {
	if !same(s, fmt.tprintf("%s.control", field), expected.control, actual.control) ||
	   !same(s, fmt.tprintf("%s.state", field), expected.state, actual.state) ||
	   !same(s, fmt.tprintf("%s.root", field), expected.root, actual.root) {return false}
	for member, i in MEMBERS {
		if !same(s, fmt.tprintf("%s.%s", field, member.name), expected.members[i], actual.members[i]) do return false
	}
	return true
}
