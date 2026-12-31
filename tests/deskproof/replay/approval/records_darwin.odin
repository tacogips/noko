#+build darwin
package approval

import "core:bytes"
import "core:fmt"
import "core:mem"
import "core:sys/posix"
import link "../../transport/link"
import dd "../../../../odin/desktopdelivery"
import local "../../../../odin/desktopdelivery/local"

@(private)
check_record :: proc(s: Site, field: string, value: $T,
                     encode: proc(T, mem.Allocator) -> ([]u8, dd.Error),
                     decode: proc([]u8) -> (T, dd.Error)) -> bool {
	allocator := context.allocator
	raw, err := encode(value, allocator)
	if !same(s, field, dd.Error.None, err) {return false}
	defer delete(raw, allocator)
	if len(raw) == 0 || len(raw) > dd.MAX_RECORD_BYTES {
		return fail(s, field, "nonempty bounded record", len(raw))
	}
	decoded, decoded_err := decode(raw)
	if !same(s, fmt.tprintf("%s.decode", field), dd.Error.None, decoded_err) ||
	   !same(s, fmt.tprintf("%s.roundTrip", field), value, decoded) {return false}
	canonical, canonical_err := encode(decoded, allocator)
	if !same(s, fmt.tprintf("%s.reencode", field), dd.Error.None, canonical_err) {return false}
	defer delete(canonical, allocator)
	if !bytes.equal(raw, canonical) {return fail(s, fmt.tprintf("%s.canonical", field), raw, canonical)}
	_, short_err := decode(raw[:len(raw)-1])
	padded, alloc_err := make([]u8, dd.MAX_RECORD_BYTES + 1, allocator)
	if alloc_err != nil {return fail(s, fmt.tprintf("%s.allocate", field), "oversize buffer", alloc_err)}
	defer delete(padded, allocator)
	copy(padded, raw)
	_, trailing_err := decode(padded[:len(raw)+1])
	_, bounds_err := decode(padded)
	return same(s, fmt.tprintf("%s.truncated", field), dd.Error.Record, short_err) &&
		same(s, fmt.tprintf("%s.trailing", field), dd.Error.Record, trailing_err) &&
		same(s, fmt.tprintf("%s.oversize", field), dd.Error.Bounds, bounds_err)
}

@(private)
check_records :: proc(s: Site, snapshot: dd.Snapshot) -> bool {
	receipt := dd.Receipt{
		state = snapshot.state, current = snapshot.receipt_current, previous = snapshot.receipt_previous,
		transaction = snapshot.receipt_transaction, review = snapshot.receipt_review, resolution = snapshot.resolution,
	}
	return check_record(s, "receipt.state", snapshot.state, dd.encode_state, dd.decode_state) &&
		check_record(s, "receipt", receipt, dd.encode_receipt, dd.decode_receipt) &&
		(snapshot.journal == {} || check_record(s, "journal", snapshot.journal, dd.encode_journal, dd.decode_journal))
}

@(private)
Node_Image :: struct {
	id: dd.Root_ID,
	mode: u16,
	uid: posix.uid_t,
	size: posix.off_t,
	provenance_size: u16,
	provenance: dd.Digest,
}

@(private)
Raw_Record :: struct {
	node: Node_Image,
	bytes: [4096]u8,
}

@(private)
Install_Image :: struct {
	root, control: Node_Image,
	state, pending: Raw_Record,
	slots: [dd.Slot]Node_Image,
	members: [dd.Slot][dd.BUNDLE_MEMBER_COUNT]Node_Image,
}

@(private)
node_image :: proc(s: Site, dir: posix.FD, leaf: cstring) -> (Node_Image, bool) {
	st: posix.stat_t
	err := posix.fstatat(dir, leaf, &st, {.SYMLINK_NOFOLLOW})
	if err != .OK && posix.errno() == .ENOENT {return {}, true}
	if err != .OK {return {}, fail(s, string(leaf), POSIX_OK, err)}
	image := Node_Image{
		id = {u64(u32(st.st_dev)), u64(st.st_ino)},
		mode = transmute(u16)st.st_mode, uid = st.st_uid, size = st.st_size,
	}
	kind := image.mode & 0o170000
	if kind != 0o040000 && kind != 0o100000 {return image, true}
	flags := posix.O_Flags{.NOFOLLOW, .CLOEXEC, .NONBLOCK}
	if kind == 0o040000 do flags += {.DIRECTORY}
	fd := posix.openat(dir, leaf, flags)
	if fd < 0 {return {}, fail(s, string(leaf), "open pinned metadata descriptor", posix.errno())}
	opened, last: posix.stat_t
	id_ok := posix.fstat(fd, &opened) == .OK && pinned_stat(st, opened)
	metadata_ok := id_ok && approval_metadata(fd, &image)
	stable := posix.fstatat(dir, leaf, &last, {.SYMLINK_NOFOLLOW}) == .OK && pinned_stat(st, last)
	closed := same(s, "metadata.close", POSIX_OK, posix.close(fd))
	if !closed || !stable || !metadata_ok {return {}, fail(s, string(leaf), "stable pinned metadata observation", false)}
	return image, true
}

@(private)
pinned_stat :: proc(a, b: posix.stat_t) -> bool {
	return a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_mode == b.st_mode &&
		a.st_uid == b.st_uid && a.st_gid == b.st_gid && a.st_nlink == b.st_nlink &&
		a.st_size == b.st_size && a.st_ctim == b.st_ctim && a.st_mtim == b.st_mtim
}

foreign import approval_metadata_libc "system:c"
@(default_calling_convention = "c")
foreign approval_metadata_libc {
	@(private, link_name = "flistxattr")
	approval_xattr_names :: proc(fd: i32, out: rawptr, capacity: uint, flags: i32) -> int ---
	@(private, link_name = "fgetxattr")
	approval_xattr_value :: proc(fd: i32, name: cstring, out: rawptr, capacity: uint, offset: u32, flags: i32) -> int ---
	@(private, link_name = "acl_get_fd_np")
	approval_acl :: proc(fd, kind: i32) -> rawptr ---
	@(private, link_name = "acl_get_entry")
	approval_acl_entry :: proc(acl: rawptr, entry: i32, out: ^rawptr) -> i32 ---
	@(private, link_name = "acl_free")
	approval_acl_free :: proc(acl: rawptr) -> i32 ---
}

@(private)
approval_acl_absent :: proc(fd: posix.FD) -> bool {
	acl := approval_acl(i32(fd), 0x100)
	if acl == nil do return posix.errno() == .ENOENT
	entry: rawptr
	status := approval_acl_entry(acl, 0, &entry)
	reason := posix.errno()
	released := approval_acl_free(acl)
	return status == -1 && reason == .EINVAL && entry == nil && released == 0
}

@(private)
approval_provenance :: proc(fd: posix.FD, out: []u8) -> int {
	attr :: "com.apple.provenance"
	names: [len(attr)+1]u8
	n := approval_xattr_names(i32(fd), nil, 0, 0)
	if n != 0 && n != len(names) do return -1
	if approval_xattr_names(i32(fd), &names[0], len(names), 0) != n do return -1
	if n == 0 {
		missing := approval_xattr_value(i32(fd), attr, nil, 0, 0, 0)
		return 0 if missing == -1 && posix.errno() == posix.Errno(93) else -1 // Darwin ENOATTR.
	}
	if string(names[:]) != attr+"\x00" do return -1
	size := approval_xattr_value(i32(fd), attr, nil, 0, 0, 0)
	if size <= 0 || size > len(out) do return -1
	if approval_xattr_value(i32(fd), attr, raw_data(out), uint(size), 0, 0) != size do return -1
	return size
}

@(private)
approval_metadata :: proc(fd: posix.FD, image: ^Node_Image) -> bool {
	if !approval_acl_absent(fd) do return false
	first, second: [4096]u8
	n := approval_provenance(fd, first[:])
	if n < 0 || approval_provenance(fd, second[:]) != n || !bytes.equal(first[:n], second[:n]) do return false
	if n > 0 {
		image.provenance_size = u16(n)
		image.provenance = link.digest(first[:n])
	}
	return true
}

@(private)
raw_record :: proc(s: Site, dir: posix.FD, leaf: cstring) -> (image: Raw_Record, success: bool) {
	before := node_image(s, dir, leaf) or_return
	if before == {} {return {}, true}
	result := Raw_Record{node = before}
	if before.size <= 0 || before.size > len(result.bytes) || before.mode & 0o170000 != 0o100000 {
		return {}, fail(s, string(leaf), "bounded regular record", before)
	}
	fd := posix.openat(dir, leaf, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return {}, fail(s, string(leaf), "pinned record descriptor", posix.errno())}
	ok := same(s, "record.open.identity", before.id, file_id(fd))
	for at := 0; ok && at < int(before.size); {
		n := posix.pread(fd, &result.bytes[at], uint(int(before.size)-at), posix.off_t(at))
		if n < 0 && posix.errno() == .EINTR do continue
		if n <= 0 {
			ok = fail(s, string(leaf), "complete record bytes", n)
			break
		}
		at += int(n)
	}
	ok = same(s, "record.close", POSIX_OK, posix.close(fd)) && ok
	after, observed := node_image(s, dir, leaf)
	if !ok || !observed || !same(s, "record.name", before, after) {return {}, false}
	return result, true
}

@(private)
read_members :: proc(s: Site, root: posix.FD, leaf: cstring, pin: Node_Image) -> (image: [dd.BUNDLE_MEMBER_COUNT]Node_Image, success: bool) {
	top := posix.openat(root, leaf, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if top < 0 {return {}, fail(s, string(leaf), "pinned slot descriptor", posix.errno())}
	leaves := [?]cstring{
		"Contents", "Info.plist", "MacOS", "noko", "noko-app", "noko-storage", "Resources", "NokoAppIcon.icns",
	}
	parents := [?]int{-1, 0, 0, 2, 2, 2, 0, 6}
	fds: [dd.BUNDLE_MEMBER_COUNT]posix.FD
	for &fd in fds do fd = -1
	ok := same(s, "slot.open.identity", pin.id, file_id(top))
	for name, index in leaves {
		if !ok do break
		fd := top
		parent := parents[index]
		if parent >= 0 {
			fd = fds[parent]
			if fd < 0 do continue // A missing directory has no reachable children.
		}
		node: Node_Image
		node, ok = node_image(s, fd, name)
		if !ok do break
		image[index] = node
		if node.mode & 0o170000 == 0o040000 {
			fds[index] = posix.openat(fd, name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
			ok = fds[index] >= 0 && file_id(fds[index]) == node.id
			if !ok do _ = fail(s, string(name), "pinned member directory", node.id)
		}
	}
	for fd in fds {
		if fd >= 0 do ok = same(s, "member.close", POSIX_OK, posix.close(fd)) && ok
	}
	ok = same(s, "slot.close", POSIX_OK, posix.close(top)) && ok
	after, named := node_image(s, root, leaf)
	if !ok || !named || !same(s, "slot.name", pin, after) {return {}, false}
	return image, true
}

@(private)
install_image :: proc(s: Site, f: ^Fixture) -> (image: Install_Image, success: bool) {
	image.root = node_image(s, f.root_fd, ".") or_return
	image.control = node_image(s, f.root_fd, ".delivery-control") or_return
	if image.control != {} {
		control := posix.openat(f.root_fd, ".delivery-control", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if control < 0 {return {}, fail(s, "control.open", "pinned control descriptor", posix.errno())}
		same_pin := same(s, "control.open.identity", image.control.id, file_id(control))
		state, state_ok := raw_record(s, control, "state")
		pending, pending_ok := raw_record(s, control, ".pending")
		closed := same(s, "control.close", POSIX_OK, posix.close(control))
		if !same_pin || !state_ok || !pending_ok || !closed {return {}, false}
		after := node_image(s, f.root_fd, ".delivery-control") or_return
		if !same(s, "control.name", image.control, after) {return {}, false}
		image.state, image.pending = state, pending
	}
	for slot in dd.Slot {
		if slot == .None do continue
		leaf := local.slot_leaf(slot)
		node := node_image(s, f.root_fd, leaf) or_return
		image.slots[slot] = node
		if node.mode & 0o170000 == 0o040000 {
			image.members[slot] = read_members(s, f.root_fd, leaf, node) or_return
		}
	}
	return image, true
}

@(private)
occupied :: proc(image: ^Install_Image) -> (slots: bit_set[dd.Slot]) {
	for slot in dd.Slot {
		if slot != .None && image.slots[slot] != {} do slots += {slot}
	}
	return
}

@(private)
Durable_Receipt :: struct {
	state: dd.State,
	receipt_transaction, resolution_transaction, journal_transaction: dd.ID,
	receipt_review, resolution_review: dd.Digest,
	current, previous: dd.Tree,
}

@(private)
record_id :: proc(cur: ^link.Cursor) -> dd.Root_ID {
	return {link.get_be(cur, u64), link.get_be(cur, u64)}
}

@(private)
record_pin :: proc(cur: ^link.Cursor) -> (pin: dd.Bundle_Pin) {
	copy(pin.generation[:], link.take(cur, len(pin.generation)))
	copy(pin.digest[:], link.take(cur, len(pin.digest)))
	return
}

@(private)
record_tree :: proc(cur: ^link.Cursor) -> dd.Tree {
	return {record_id(cur), record_pin(cur)}
}

// Read the receipt and the journal transaction from the observed v3 bytes.
// The fixture never replaces its own receipt with a policy Snapshot.
@(private)
receipt_from_image :: proc(s: Site, image: ^Install_Image) -> (Durable_Receipt, bool) {
	magic :: "NOKO-INSTALL\x00\x03"
	size := image.state.node.size
	if size <= len(magic)+4+32 || size > len(image.state.bytes) {
		return {}, fail(s, "state.fileLength", "bounded v3 install record", size)
	}
	raw := image.state.bytes[:int(size)]
	trailer := len(raw)-32
	hash := link.digest(raw[:trailer])
	if string(raw[:len(magic)]) != magic || !bytes.equal(hash[:], raw[trailer:]) {
		return {}, fail(s, "state.header", "v3 record with matching digest", string(raw[:len(magic)]))
	}
	cur := &link.Cursor{data = raw[:trailer], offset = len(magic)}
	payload := link.get_be(cur, u32)
	if int(payload) != trailer-cur.offset || record_id(cur) != image.control.id {
		return {}, fail(s, "state.controlPin", "bounded payload and named control pin", false)
	}
	r := Durable_Receipt{}
	r.state.root = record_id(cur)
	r.state.sequence = link.get_be(cur, u64)
	r.state.current, r.state.previous = record_pin(cur), record_pin(cur)
	copy(r.receipt_transaction[:], link.take(cur, len(r.receipt_transaction)))
	copy(r.receipt_review[:], link.take(cur, len(r.receipt_review)))
	copy(r.resolution_transaction[:], link.take(cur, len(r.resolution_transaction)))
	copy(r.resolution_review[:], link.take(cur, len(r.resolution_review)))
	r.current, r.previous = record_tree(cur), record_tree(cur)
	copy(r.journal_transaction[:], link.take(cur, len(r.journal_transaction)))
	ok := !cur.bad && r.state.root == image.root.id && r.current.pin == r.state.current && r.previous.pin == r.state.previous
	if !ok {return {}, fail(s, "state.receiptPins", "named install root and consistent receipt", r.state)}
	return r, true
}
