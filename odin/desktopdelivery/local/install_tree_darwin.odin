#+build darwin
package deliverylocal

import "core:c"
import "core:crypto/sha2"
import "core:mem/virtual"
import "core:strings"
import "core:sys/posix"
import dd ".."

@(private)
Install_Layout :: struct {
	path: string,
	name: cstring,
	parent: int, // -1 is the slot directory.
	mode: u16,
	kind: dd.Member_Kind,
	role: dd.Role,
}

@(private)
install_layout := [dd.BUNDLE_MEMBER_COUNT]Install_Layout{
	{"Contents", "Contents", -1, DIR_MODE | 0o755, .Directory, .App},
	{"Contents/Info.plist", "Info.plist", 0, FILE_MODE | 0o644, .Plist, .App},
	{"Contents/MacOS", "MacOS", 0, DIR_MODE | 0o755, .Directory, .App},
	{"Contents/MacOS/noko", "noko", 2, FILE_MODE | 0o755, .Executable, .CLI},
	{"Contents/MacOS/noko-app", "noko-app", 2, FILE_MODE | 0o755, .Executable, .App},
	{"Contents/MacOS/noko-storage", "noko-storage", 2, FILE_MODE | 0o755, .Executable, .Storage},
	{"Contents/Resources", "Resources", 0, DIR_MODE | 0o755, .Directory, .App},
	{"Contents/Resources/NokoAppIcon.icns", "NokoAppIcon.icns", 6, FILE_MODE | 0o644, .Icon, .App},
}

@(private)
INSTALL_LONGEST_MEMBER :: len("Contents/Resources/NokoAppIcon.icns")

@(private)
INSTALL_ALL_MEMBERS :: u16((1 << dd.BUNDLE_MEMBER_COUNT) - 1)

@(private)
member_bit :: proc(i: int) -> u16 {return u16(1) << uint(i)}

@(private)
member_limit :: proc(i: int) -> u64 {
	switch install_layout[i].kind {
	case .Executable: return dd.MAX_IMAGE_BYTES
	case .Icon: return dd.MAX_ICON_BYTES
	case .Plist: return dd.MAX_RECORD_BYTES
	case .Directory, .Invalid: return 0
	}
	return 0
}

@(private)
named_install :: proc(dir: posix.FD, name: cstring) -> (posix.stat_t, bool, dd.Error) {
	st: posix.stat_t
	if posix.fstatat(dir, name, &st, {.SYMLINK_NOFOLLOW}) == .OK do return st, true, .None
	if posix.errno() == .ENOENT do return {}, false, .None
	return {}, false, .IO
}

@(private)
install_missing :: proc(dir: posix.FD, name: cstring) -> bool {
	_, found, err := named_install(dir, name)
	return err == .None && !found
}

@(private)
private_install_stat :: proc(st: posix.stat_t, mode: u16, device: u64) -> bool {
	return identity(st).device == device && st.st_uid == posix.geteuid() && mode_of(st) == mode &&
		st.st_flags == 0 && (mode & TYPE_MASK == DIR_MODE || (st.st_nlink == 1 && st.st_size >= 0))
}

@(private)
verify_install_node :: proc(parent: posix.FD, name: cstring, fd: posix.FD, mode: u16, device: u64) -> (Install_Node, bool) {
	held, last: posix.stat_t
	named, found, err := named_install(parent, name)
	if err != .None || !found || posix.fstat(fd, &held) != .OK ||
	   !stable(held, named) || !private_install_stat(held, mode, device) {
		return {}, false
	}
	stamp := observe_metadata(fd)
	if stamp == {} || posix.fstat(fd, &last) != .OK || !stable(held, last) do return {}, false
	after, still_named, checked := named_install(parent, name)
	if checked != .None || !still_named || !stable(last, after) {
		return {}, false
	}
	return {held, stamp}, true
}

@(private)
open_install_node :: proc(parent: posix.FD, name: cstring, mode: u16, device: u64, cleanup: ^dd.Error) -> (posix.FD, Install_Node, dd.Error) {
	before, found, err := named_install(parent, name)
	if err != .None do return -1, {}, err
	if !found || !private_install_stat(before, mode, device) do return -1, {}, .Identity
	flags := posix.O_Flags{.NOFOLLOW, .CLOEXEC, .NONBLOCK}
	if mode & TYPE_MASK == DIR_MODE do flags += {.DIRECTORY}
	fd := posix.openat(parent, name, flags)
	if fd < 0 do return -1, {}, .Identity
	node, ok := verify_install_node(parent, name, fd, mode, device)
	if !ok || !stable(node.stat, before) {
		if posix.close(fd) != .OK do cleanup^ = .IO
		return -1, {}, .Identity
	}
	return fd, node, .None
}

@(private)
fresh_directory :: proc(parent: posix.FD, name: cstring, device: u64, cleanup: ^dd.Error) -> (posix.FD, Install_Node, dd.Error) {
	if posix.mkdirat(parent, name, file_mode(0o700)) != .OK {
		why := posix.errno()
		return -1, {}, .Identity if why == .EEXIST else .IO
	}
	fd, node, err := open_install_node(parent, name, DIR_MODE | 0o700, device, cleanup)
	if err != .None do return -1, {}, err
	_, listed := list_install(fd, nil, cleanup)
	last, ok := verify_install_node(parent, name, fd, DIR_MODE | 0o700, device)
	if listed != .None || !ok || !same_node(node, last) {
		if posix.close(fd) != .OK do cleanup^ = .IO
		return -1, {}, .Identity
	}
	return fd, node, .None
}

@(private)
fresh_file :: proc(parent: posix.FD, name: cstring, device: u64, cleanup: ^dd.Error) -> (posix.FD, Install_Node, dd.Error) {
	fd := posix.openat(parent, name, {.RDWR, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, file_mode(0o600))
	if fd < 0 {
		why := posix.errno()
		return -1, {}, .Identity if why == .EEXIST else .IO
	}
	node, ok := verify_install_node(parent, name, fd, FILE_MODE | 0o600, device)
	if !ok || node.stat.st_size != 0 {
		if posix.close(fd) != .OK do cleanup^ = .IO
		return -1, {}, .Identity
	}
	return fd, node, .None
}

@(private)
created_current :: proc(run: ^Install_Run, kind: Install_Creation, parent: posix.FD, name: cstring, fd: posix.FD, pin: Install_Node) -> bool {
	adapter := &run.root.installer
	if adapter.created != nil do adapter.created(adapter.user, kind, fd)
	node, ok := verify_install_node(parent, name, fd, mode_of(pin.stat), identity(pin.stat).device)
	return ok && same_node(pin, node)
}

@(private)
chmod_install_node :: proc(parent: posix.FD, name: cstring, fd: posix.FD, before: Install_Node, mode: u16) -> (Install_Node, dd.Error) {
	device := identity(before.stat).device
	current, ok := verify_install_node(parent, name, fd, mode_of(before.stat), device)
	if !ok || !same_node(current, before) do return {}, .Identity
	if posix.fchmod(fd, file_mode(mode & 0o777)) != .OK do return {}, .IO
	after, named := verify_install_node(parent, name, fd, mode, device)
	if !named || !node_changed_as_expected(before, after, true, false) do return {}, .Identity
	return after, .None
}

@(private)
close_install :: proc(run: ^Install_Run, fd: posix.FD, primary: dd.Error) -> dd.Error {
	if posix.close(fd) != .OK {
		run.cleanup_error = .IO
		if primary == .None do return .IO
	}
	return primary
}

@(private)
install_sync :: proc(fd: posix.FD) -> bool {
	for _ in 0..<16 {
		if posix.fsync(fd) == .OK do return true
		if posix.errno() != .EINTR do return false
	}
	return false
}

@(private)
read_install :: proc(fd: posix.FD, bytes: []u8, offset: u64) -> bool {
	done, interrupts := 0, 0
	for done < len(bytes) {
		n := posix.pread(fd, raw_data(bytes[done:]), c.size_t(len(bytes)) - c.size_t(done), posix.off_t(offset + u64(done)))
		if n > 0 {
			done += int(n)
			interrupts = 0
		} else {
			if n == 0 || posix.errno() != .EINTR || interrupts == 15 do return false
			interrupts += 1
		}
	}
	return true
}

@(private)
write_install :: proc(fd: posix.FD, bytes: []u8) -> bool {
	done, interrupts := 0, 0
	for done < len(bytes) {
		n := posix.write(fd, raw_data(bytes[done:]), c.size_t(len(bytes)) - c.size_t(done))
		if n > 0 {
			done += int(n)
			interrupts = 0
		} else {
			if n == 0 || posix.errno() != .EINTR || interrupts == 15 do return false
			interrupts += 1
		}
	}
	return true
}

// Names borrow only during this call. A new open description gives each
// enumeration an independent directory offset.
@(private)
list_install :: proc(fd: posix.FD, permitted: []cstring, cleanup: ^dd.Error) -> (u16, dd.Error) {
	list_fd := posix.openat(fd, ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if list_fd < 0 do return 0, .IO
	handle := posix.fdopendir(list_fd)
	if handle == nil {
		if posix.close(list_fd) != .OK do cleanup^ = .IO
		return 0, .IO
	}
	mask: u16
	err: dd.Error
	for {
		install_errno()^ = 0
		entry := posix.readdir(handle)
		if entry == nil {
			if install_errno()^ != 0 do err = .IO
			break
		}
		name := cstring(rawptr(&entry.d_name[0]))
		if string(name) == "." || string(name) == ".." do continue
		i := -1
		for want, j in permitted {
			if want != nil && string(want) == string(name) {
				i = j
				break
			}
		}
		if i < 0 || (mask & member_bit(i)) != 0 {
			err = .Membership
			break
		}
		mask |= member_bit(i)
	}
	if posix.closedir(handle) != .OK {
		cleanup^ = .IO
		if err == .None do err = .IO
	}
	return mask, err
}

@(private)
find_inventory :: proc(r: ^Install_Record, tree: dd.Tree) -> ^Install_Inventory {
	for &inv in r.inventory {
		if inv.tree == tree do return &inv
	}
	return nil
}

@(private)
inventory_by_id :: proc(r: ^Install_Record, id: dd.Root_ID) -> ^Install_Inventory {
	for &inv in r.inventory {
		if inv.tree.id == id && id != {} do return &inv
	}
	return nil
}

@(private)
bundle_inventory :: proc(bundle: ^dd.Bundle, pin: dd.Bundle_Pin) -> (Install_Inventory, dd.Error) {
	inv := Install_Inventory{tree = {pin = pin}}
	for part, i in install_layout {
		m := bundle.members[i]
		if m.name != part.path || m.mode != part.mode & 0o777 || m.kind != part.kind || m.role != part.role ||
		   m.length > member_limit(i) || ((part.kind == .Directory) != (m.length == 0)) {
			return {}, .Membership
		}
		inv.members[i] = {length = m.length, digest = m.digest}
	}
	return inv, .None
}

@(private)
bundle_matches_inventory :: proc(bundle: ^dd.Bundle, inv: ^Install_Inventory) -> bool {
	observed, err := bundle_inventory(bundle, inv.tree.pin)
	if err != .None do return false
	for m, i in observed.members {
		if m.length != inv.members[i].length || m.digest != inv.members[i].digest do return false
	}
	return true
}

@(private)
slot_matches :: proc(run: ^Install_Run, slot: dd.Slot, tree: dd.Tree) -> bool {
	if slot == .None do return false
	if tree == {} do return install_missing(run.fd, slot_leaf(slot))
	if run.record.remove_slot == slot && run.record.removing == dd.BUNDLE_MEMBER_COUNT + 1 &&
	   recorded_removal_tree(run, slot) == tree && install_missing(run.fd, slot_leaf(slot)) {
		return true
	}
	inv := inventory_by_id(&run.record, tree.id)
	return inv != nil && inv.tree == tree && verify_inventory(run, slot, inv) == .None
}

@(private)
install_snapshot_current :: proc(run: ^Install_Run) -> bool {
	if !install_roots(run) || !install_record_current(run) do return false
	for slot in dd.Slot {
		if slot != .None && !slot_snapshot_current(run, slot) do return false
	}
	return true
}

// A callback may invalidate the observations. Rewalk every name and compare
// the stable stats and stamps that bracketed the earlier content verification.
@(private)
slot_snapshot_current :: proc(run: ^Install_Run, slot: dd.Slot) -> bool {
	tree := run.snapshot.slots[slot]
	if tree == {} do return install_missing(run.fd, slot_leaf(slot))
	pins := &run.slot_nodes[slot]
	if pins[0] == {} {
		return run.record.remove_slot == slot && run.record.removing == dd.BUNDLE_MEMBER_COUNT + 1 &&
			recorded_removal_tree(run, slot) == tree && install_missing(run.fd, slot_leaf(slot))
	}
	inv := inventory_by_id(&run.record, tree.id)
	if inv == nil || inv.tree != tree do return false
	current: Inventory_Nodes
	if verify_inventory(run, slot, inv, &current, false) != .None do return false
	for node, i in current {
		if !same_node(node, pins[i]) do return false
	}
	return true
}

@(private)
observe_install :: proc(run: ^Install_Run, recovery: bool, inspect := true) -> dd.Error {
	run.slot_nodes = {}
	run.snapshot = {
		state = run.record.state, receipt_transaction = run.record.receipt_transaction,
		receipt_current = run.record.current.id, receipt_previous = run.record.previous.id,
		active_transaction = run.active_transaction, recovery_start = run.recovery_start,
		receipt_review = run.record.receipt_review, journal = run.record.journal,
	}
	if run.record.recovered_transaction != {} {
		run.snapshot.resolution = {
			transaction = run.record.recovered_transaction, review = run.record.recovered_review,
			sequence = run.record.state.sequence,
			committed = run.record.recovered_transaction == run.record.receipt_transaction,
		}
	}
	for slot in dd.Slot {
		if slot == .None do continue
		named, exists, err := named_install(run.fd, slot_leaf(slot))
		if err != .None do return err
		if !exists {
			// A crash after unlinking the top directory can leave its removal
			// pending. Its identity is reportable only as partial retirement.
			if run.record.remove_slot == slot && run.record.removing == dd.BUNDLE_MEMBER_COUNT + 1 {
				tree := recorded_removal_tree(run, slot)
				if tree == {} do return .Identity
				run.snapshot.slots[slot] = tree
				run.snapshot.partial_cleanup += {slot}
			}
			continue
		}
		inv := inventory_by_id(&run.record, identity(named))
		if inv == nil do return .Identity
		for other in run.snapshot.slots {
			if other != {} && other.id == inv.tree.id do return .Identity
		}
		run.snapshot.slots[slot] = inv.tree
		incomplete := inv.ready != INSTALL_ALL_MEMBERS
		if incomplete && recovery && slot == .Candidate && run.record.journal.candidate == inv.tree {
			run.snapshot.incomplete_candidate = true
		}
		retiring := slot in run.record.journal.cleanup_started
		partial := inv.removed != 0 || run.record.remove_slot == slot
		if partial && !retiring do return .Recovery_Required
		if partial do run.snapshot.partial_cleanup += {slot}
		err = verify_inventory(run, slot, inv, &run.slot_nodes[slot])
		if err != .None do return err
		if incomplete && (!recovery || slot != .Candidate || run.record.journal.candidate != inv.tree) {
			return .Recovery_Required
		}
		if inspect && !partial && !incomplete {
			err = inspect_installed(run, slot, inv)
			if err != .None do return err
		}
	}
	if run.snapshot.journal == {} &&
	   (run.snapshot.slots[.Current] != run.record.current || run.snapshot.slots[.Previous] != run.record.previous ||
	    run.snapshot.slots[.Candidate] != {} || run.snapshot.slots[.Retired_Current] != {} ||
	    run.snapshot.slots[.Retired_Previous] != {}) {
		return .Identity
	}
	return .None
}

@(private)
Inventory_Nodes :: [dd.BUNDLE_MEMBER_COUNT+1]Install_Node

@(private)
verify_inventory :: proc(run: ^Install_Run, slot: dd.Slot, inv: ^Install_Inventory, pins: ^Inventory_Nodes = nil, check_content := true) -> dd.Error {
	fd, st, err := open_install_node(run.fd, slot_leaf(slot), DIR_MODE | 0o755, inv.tree.id.device, &run.cleanup_error)
	if err != .None do return err
	if identity(st.stat) != inv.tree.id || st.stamp != inv.stamp {
		err = .Identity
	} else {
		err = verify_inventory_directory(run, slot, inv, fd, -1, pins, check_content)
		if pins != nil do pins[0] = st
		last, ok := verify_install_node(run.fd, slot_leaf(slot), fd, DIR_MODE | 0o755, inv.tree.id.device)
		if !ok || !same_node(last, st) do err = .Identity
	}
	return close_install(run, fd, err)
}

@(private)
verify_inventory_directory :: proc(run: ^Install_Run, slot: dd.Slot, inv: ^Install_Inventory, fd: posix.FD, parent: int, pins: ^Inventory_Nodes, check_content: bool) -> dd.Error {
	names: [dd.BUNDLE_MEMBER_COUNT]cstring
	for part, i in install_layout {
		if part.parent == parent do names[i] = part.name
	}
	listed, err := list_install(fd, names[:], &run.cleanup_error)
	if err != .None do return err
	for part, i in install_layout {
		if part.parent != parent do continue
		bit := member_bit(i)
		m := inv.members[i]
		expected := m.id != {} && (inv.removed & bit) == 0
		seen := (listed & bit) != 0
		pending := run.record.remove_slot == slot && run.record.removing == u8(i+1)
		if expected && !seen && !pending do return .Identity
		if !expected && seen do return .Identity
		if !seen {
			if !install_missing(fd, part.name) do return .Identity
			continue
		}
		child, st, e := open_install_node(fd, part.name, part.mode, inv.tree.id.device, &run.cleanup_error)
		if e != .None do return e
		if identity(st.stat) != m.id || st.stamp != m.stamp {
			e = .Identity
		} else if part.kind == .Directory {
			e = verify_inventory_directory(run, slot, inv, child, i, pins, check_content)
		} else if (inv.ready & bit) != 0 {
			if u64(st.stat.st_size) != m.length {
				e = .Membership
			} else if check_content {
				e = verify_member_data(child, st.stat, m)
			}
		} else if u64(st.stat.st_size) > m.length {
			e = .Bounds
		}
		last, ok := verify_install_node(fd, part.name, child, part.mode, inv.tree.id.device)
		if !ok || !same_node(last, st) do e = .Identity
		if pins != nil do pins[i+1] = st
		e = close_install(run, child, e)
		if e != .None do return e
	}
	return .None
}

@(private)
verify_member_data :: proc(source: posix.FD, st: posix.stat_t, m: Install_Member) -> dd.Error {
	if st.st_size < 0 || u64(st.st_size) != m.length do return .Membership
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	buffer: [32768]u8
	for offset := u64(0); offset < m.length; {
		n := int(min(u64(len(buffer)), m.length - offset))
		if !read_install(source, buffer[:n], offset) do return .IO
		sha2.update(&ctx, buffer[:n])
		offset += u64(n)
	}
	sum: dd.Digest
	sha2.final(&ctx, sum[:])
	return .None if sum == m.digest else .Pin
}

@(private)
copy_candidate :: proc(run: ^Install_Run, request: dd.Request, transaction: dd.ID) -> dd.Error {
	j := &run.record.journal
	if request.verb != .Install || run.active_transaction != transaction || j.transaction != transaction ||
	   j.candidate.pin != request.bundle || j.candidate.id != {} || !slot_matches(run, .Candidate, {}) {
		return .Identity
	}
	if j.old_current != {} && !j.profile_compatible do return .Authority
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	source, bundle, err := run.root.installer.source(run.workspace, request.bundle, virtual.arena_allocator(&arena))
	if err != .None do return err
	if source < 0 do return .Identity
	err = .Identity
	if install_snapshot_current(run) do err = copy_from_stage(run, request.bundle, source, &bundle)
	return close_install(run, source, err)
}

// The kernel pathname selects an entry to re-open from the pinned workspace.
// Compare the opened and transferred descriptors before using either identity.
@(private)
stage_source_current :: proc(w: ^Directory, relative: string, expected: Install_Node, creation: ^Stage_Creation, cleanup: ^dd.Error) -> bool {
	return directory_current(w) && stage_source_walk(w.fd, relative, expected, creation, cleanup) &&
		directory_current(w)
}

@(private)
stage_source_walk :: proc(parent: posix.FD, relative: string, expected: Install_Node, creation: ^Stage_Creation, cleanup: ^dd.Error) -> bool {
	rest := relative
	part, found := strings.split_iterator(&rest, "/")
	buffer: [256]u8
	name := leaf_c(part, &buffer)
	if !found || name == nil do return false
	device := identity(expected.stat).device
	before, named, err := named_install(parent, name)
	if err != .None || !named || mode_of(before) & TYPE_MASK != DIR_MODE || identity(before).device != device {
		return false
	}
	fd := posix.openat(parent, name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 do return false
	held: posix.stat_t
	after, still_named, checked := named_install(parent, name)
	ok := checked == .None && still_named && posix.fstat(fd, &held) == .OK &&
		stable(held, before) && stable(held, after)
	if ok && rest != "" {
		ok = stage_source_walk(fd, rest, expected, creation, cleanup)
	} else if ok {
		node, current := verify_install_node(parent, name, fd, DIR_MODE | 0o755, device)
		ok = current && same_node(node, expected) &&
			verify_stage_tree(parent, name, device, creation, cleanup) == .None
	}
	after, still_named, checked = named_install(parent, name)
	ok = ok && checked == .None && still_named && posix.fstat(fd, &held) == .OK &&
		stable(held, before) && stable(held, after)
	if posix.close(fd) != .OK {
		cleanup^ = .IO
		return false
	}
	return ok
}

@(private)
copy_from_stage :: proc(run: ^Install_Run, pin: dd.Bundle_Pin, source: posix.FD, bundle: ^dd.Bundle) -> dd.Error {
	source_stat: posix.stat_t
	if posix.fstat(source, &source_stat) != .OK do return .IO
	device := run.workspace.directory.id.device
	path: [PATH_CAP]u8
	length := fd_path(source, &path)
	w := &run.workspace.directory
	if length <= w.length + 1 || length + 1 + INSTALL_LONGEST_MEMBER >= PATH_CAP ||
	   path[w.length] != '/' || string(path[:w.length]) != string(w.path[:w.length]) ||
	   !strings.has_suffix(string(path[:length]), "/Noko.app") ||
	   !private_install_stat(source_stat, DIR_MODE | 0o755, device) {
		return .Identity
	}
	fdf := posix.fcntl(source, .GETFD)
	if fdf < 0 || (fdf & posix.FD_CLOEXEC) == 0 do return .Identity
	creation, observed := load_stage_metadata(run.workspace, pin, &run.cleanup_error)
	if observed != .None do return observed
	relative := string(path[w.length+1:length])
	source_node := Install_Node{source_stat, observe_metadata(source)}
	if !valid_stamp(source_node.stamp, true) || !stage_metadata_matches(source_node, creation.nodes[0]) ||
	   !stage_source_current(w, relative, source_node, &creation, &run.cleanup_error) {
		return .Identity
	}
	inv, err := bundle_inventory(bundle, pin)
	if err != .None do return err
	index := -1
	for known, i in run.record.inventory {
		if known == {} {
			index = i
			break
		}
	}
	if index < 0 do return .Recovery_Required
	name := slot_leaf(.Candidate)
	run.attempted = true
	destination, initial, e := fresh_directory(run.fd, name, run.root.directory.id.device, &run.cleanup_error)
	if e != .None do return e
	if !created_current(run, .Candidate, run.fd, name, destination, initial) || !install_record_current(run) {
		return close_install(run, destination, .Identity)
	}
	node, changed := chmod_install_node(run.fd, name, destination, initial, DIR_MODE | 0o755)
	if changed != .None do return close_install(run, destination, changed)
	if !install_sync(destination) || !install_sync(run.fd) do return close_install(run, destination, .IO)
	last, current := verify_install_node(run.fd, name, destination, DIR_MODE | 0o755, run.root.directory.id.device)
	if !current || !same_node(node, last) do return close_install(run, destination, .Identity)
	inv.tree.id, inv.stamp = identity(node.stat), node.stamp
	next := run.record
	next.journal.candidate = inv.tree
	next.inventory[index] = inv
	custody := Copy_Custody{run = run, creation = &creation, relative = relative, source = source_node,
		source_fd = source, index = index}
	err = save_next(run, next, &custody)
	if err == .None do err = copy_directory(&custody, source, destination, -1)
	if err != .None do return close_install(run, destination, err)
	if !install_sync(run.fd) do return close_install(run, destination, .IO)
	reloaded, checked := load_stage_metadata(run.workspace, pin, &run.cleanup_error)
	if checked != .None || reloaded != creation || !install_roots(run) ||
	   !copy_source_current(&custody) || !slot_matches(run, .Candidate, inv.tree) {
		err = .Identity
	}
	return close_install(run, destination, err)
}

@(private)
Copy_Custody :: struct {
	run: ^Install_Run,
	creation: ^Stage_Creation,
	relative: string,
	source: Install_Node,
	source_fd: posix.FD,
	index: int,
}

@(private)
copy_source_current :: proc(copying: ^Copy_Custody) -> bool {
	run := copying.run
	held: posix.stat_t
	return posix.fstat(copying.source_fd, &held) == .OK && stable(held, copying.source.stat) &&
		stage_source_current(&run.workspace.directory, copying.relative, copying.source, copying.creation, &run.cleanup_error) &&
		posix.fstat(copying.source_fd, &held) == .OK && stable(held, copying.source.stat)
}

@(private)
copy_current :: proc(copying: ^Copy_Custody, check_content := true) -> bool {
	run := copying.run
	if !install_roots(run) || !install_record_current(run) || !copy_source_current(copying) {
		return false
	}
	for slot in dd.Slot {
		if slot == .None do continue
		if slot == .Candidate {
			inv := &run.record.inventory[copying.index]
			if verify_inventory(run, slot, inv, nil, check_content) != .None do return false
		} else if !slot_snapshot_current(run, slot) {
			return false
		}
	}
	return true
}

@(private)
copy_directory :: proc(copying: ^Copy_Custody, source, destination: posix.FD, parent: int) -> dd.Error {
	run := copying.run
	source_device := identity(copying.source.stat).device
	names: [dd.BUNDLE_MEMBER_COUNT]cstring
	expected: u16
	for part, i in install_layout {
		if part.parent == parent {
			names[i] = part.name
			expected |= member_bit(i)
		}
	}
	listed, err := list_install(source, names[:], &run.cleanup_error)
	if err != .None do return err
	if listed != expected do return .Membership
	for part, i in install_layout {
		if part.parent != parent do continue
		cancelled := run.root.installer.cancelled(run.root.installer.user)
		if !copy_current(copying) do return .Identity
		if cancelled do return .Cancelled
		rfd, node, e := open_install_node(source, part.name, part.mode, source_device, &run.cleanup_error)
		if e != .None do return e
		if !stage_metadata_matches(node, copying.creation.nodes[i+1]) {
			e = .Identity
		} else {
			e = install_copy_member(copying, destination, source, rfd, node, i)
		}
		last, ok := verify_install_node(source, part.name, rfd, part.mode, source_device)
		if !ok || !same_node(node, last) do e = .Identity
		e = close_install(run, rfd, e)
		if e != .None do return e
	}
	names_found, e := list_install(destination, names[:], &run.cleanup_error)
	if e != .None do return e
	if names_found != expected do return .Membership
	if !install_sync(destination) do return .IO
	return .None
}

@(private)
install_copy_member :: proc(copying: ^Copy_Custody, parent, source_parent, source: posix.FD, source_node: Install_Node, i: int) -> dd.Error {
	run := copying.run
	part := install_layout[i]
	device := run.root.directory.id.device
	fd: posix.FD
	initial: Install_Node
	err: dd.Error
	if part.kind == .Directory {
		fd, initial, err = fresh_directory(parent, part.name, device, &run.cleanup_error)
	} else {
		fd, initial, err = fresh_file(parent, part.name, device, &run.cleanup_error)
	}
	if err != .None do return err
	if !created_current(run, .Member, parent, part.name, fd, initial) || !install_record_current(run) {
		return close_install(run, fd, .Identity)
	}
	node, status := chmod_install_node(parent, part.name, fd, initial, part.mode)
	if status != .None do return close_install(run, fd, status)
	if !install_sync(parent) do return close_install(run, fd, .IO)
	last, named := verify_install_node(parent, part.name, fd, part.mode, device)
	if !named || !same_node(node, last) do return close_install(run, fd, .Identity)
	next := run.record
	member := &next.inventory[copying.index].members[i]
	member.id, member.stamp = identity(node.stat), node.stamp
	err = save_next(run, next, copying)
	if err == .None {
		if !copy_current(copying) {
			err = .Identity
		} else if part.kind == .Directory {
			err = copy_directory(copying, source, fd, i)
		} else {
			err = copy_file(copying, parent, fd, node, source_parent, source, source_node, i)
		}
	}
	if err != .None do return close_install(run, fd, err)
	if !install_sync(parent) do return close_install(run, fd, .IO)
	last, named = verify_install_node(parent, part.name, fd, part.mode, device)
	if !named || !node_changed_as_expected(node, last, false, true) ||
	   (part.kind != .Directory && u64(last.stat.st_size) != member.length) {
		return close_install(run, fd, .Identity)
	}
	err = close_install(run, fd, .None)
	if err != .None do return err
	if !copy_current(copying) do return .Identity
	next = run.record
	next.inventory[copying.index].ready |= member_bit(i)
	return save_next(run, next, copying)
}

@(private)
copy_file :: proc(copying: ^Copy_Custody, parent, destination: posix.FD, node: Install_Node,
                  source_parent, source: posix.FD, source_node: Install_Node, i: int) -> dd.Error {
	run := copying.run
	part := install_layout[i]
	m := run.record.inventory[copying.index].members[i]
	if source_node.stat.st_size < 0 || u64(source_node.stat.st_size) != m.length do return .Membership
	a, b: [32768]u8
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	current := node
	for offset := u64(0); offset < m.length; {
		cancelled := run.root.installer.cancelled(run.root.installer.user)
		input, source_named := verify_install_node(source_parent, part.name, source, part.mode, identity(source_node.stat).device)
		output, dest_named := verify_install_node(parent, part.name, destination, part.mode, m.id.device)
		if !source_named || !dest_named || !same_node(input, source_node) ||
		   !same_node(current, output) || !copy_current(copying, false) {
			return .Identity
		}
		if cancelled do return .Cancelled
		n := int(min(u64(len(a)), m.length - offset))
		if !read_install(source, a[:n], offset) || !write_install(destination, a[:n]) do return .IO
		sha2.update(&ctx, a[:n])
		offset += u64(n)
		after, named := verify_install_node(parent, part.name, destination, part.mode, m.id.device)
		if !named || !node_changed_as_expected(current, after, false, true) || u64(after.stat.st_size) != offset do return .Identity
		current = after
	}
	sum: dd.Digest
	sha2.final(&ctx, sum[:])
	if sum != m.digest do return .Pin
	if !install_sync(destination) do return .IO
	for offset := u64(0); offset < m.length; {
		n := int(min(u64(len(a)), m.length - offset))
		if !read_install(source, a[:n], offset) || !read_install(destination, b[:n], offset) do return .IO
		if string(a[:n]) != string(b[:n]) do return .Pin
		offset += u64(n)
	}
	last, named := verify_install_node(parent, part.name, destination, part.mode, m.id.device)
	return .None if named && same_node(current, last) else .Identity
}

@(private)
recorded_removal_tree :: proc(run: ^Install_Run, slot: dd.Slot) -> dd.Tree {
	if run.record.remove_slot != slot || slot not_in run.record.journal.cleanup_started do return {}
	return run.record.remove_tree
}

@(private)
cleanup_installed :: proc(run: ^Install_Run, step: dd.Step) -> dd.Error {
	change := step.change
	slot := change.source
	j := &run.record.journal
	if slot != .Candidate && slot != .Retired_Current && slot != .Retired_Previous do return .Identity
	tree := change.before_source
	if j.transaction != step.transaction || tree == {} || run.snapshot.slots[slot] != tree ||
	   tree == run.record.current || tree == run.record.previous {
		return .Identity
	}
	if change.effect == .Start_Cleanup {
		if slot in j.cleanup_started || run.record.removing != 0 do return .Identity
		intent := j^
		intent.cleanup_started += {slot}
		if step.intent != intent do return .Identity
		next := run.record
		next.journal = intent
		return save_next(run, next)
	}
	if slot not_in j.cleanup_started do return .Authority
	if run.record.removing != 0 {
		if recorded_removal_tree(run, slot) != tree do return .Identity
		return finish_unlink(run, slot, tree)
	}
	inv := find_inventory(&run.record, tree)
	if inv == nil do return .Identity
	// Descendants follow ancestors in the fixed sorted member table.
	member := dd.BUNDLE_MEMBER_COUNT
	for i := dd.BUNDLE_MEMBER_COUNT - 1; i >= 0; i -= 1 {
		if inv.members[i].id != {} && (inv.removed & member_bit(i)) == 0 {
			member = i
			break
		}
	}
	next := run.record
	next.removing = u8(member + 1)
	next.remove_slot = slot
	next.remove_tree = tree
	err := save_next(run, next)
	if err != .None do return err
	return finish_unlink(run, slot, tree)
}

@(private)
finish_unlink :: proc(run: ^Install_Run, slot: dd.Slot, tree: dd.Tree) -> dd.Error {
	i := int(run.record.removing) - 1
	if i < 0 || i > dd.BUNDLE_MEMBER_COUNT do return .Record
	inv := find_inventory(&run.record, tree)
	if inv == nil do return .Identity
	if !install_record_current(run) || !slot_matches(run, slot, tree) do return .Identity
	err: dd.Error
	if i == dd.BUNDLE_MEMBER_COUNT {
		err = remove_owned(run.fd, slot_leaf(slot), DIR_MODE | 0o755, {tree.id, inv.stamp}, &run.cleanup_error)
	} else {
		fd, st, e := open_install_node(run.fd, slot_leaf(slot), DIR_MODE | 0o755, tree.id.device, &run.cleanup_error)
		if e != .None do return e
		err = .Identity
		if metadata_pin(st) == (Metadata_Pin{tree.id, inv.stamp}) {
			err = remove_inventory_member(run, fd, inv, i, -1)
			last, named := verify_install_node(run.fd, slot_leaf(slot), fd, DIR_MODE | 0o755, tree.id.device)
			if !named || !node_changed_as_expected(st, last, false, install_layout[i].parent == -1) do err = .Identity
		}
		err = close_install(run, fd, err)
	}
	if err != .None do return err
	if !slot_matches(run, slot, tree) do return .Identity
	next := run.record
	if i != dd.BUNDLE_MEMBER_COUNT do find_inventory(&next, tree).removed |= member_bit(i)
	next.removing = 0
	next.remove_slot = .None
	next.remove_tree = {}
	return save_next(run, next)
}

@(private)
remove_inventory_member :: proc(run: ^Install_Run, fd: posix.FD, inv: ^Install_Inventory, i, ancestor: int) -> dd.Error {
	parent := install_layout[i].parent
	if parent == ancestor {
		part := install_layout[i]
		return remove_owned(fd, part.name, part.mode, {inv.members[i].id, inv.members[i].stamp}, &run.cleanup_error)
	}
	// Walk from the slot through the outermost remaining ancestor.
	next := parent
	for install_layout[next].parent != ancestor {
		next = install_layout[next].parent
	}
	part := install_layout[next]
	child, st, err := open_install_node(fd, part.name, part.mode, inv.tree.id.device, &run.cleanup_error)
	if err != .None do return err
	if metadata_pin(st) == (Metadata_Pin{inv.members[next].id, inv.members[next].stamp}) {
		err = remove_inventory_member(run, child, inv, i, next)
		last, named := verify_install_node(fd, part.name, child, part.mode, inv.tree.id.device)
		if !named || !node_changed_as_expected(st, last, false, install_layout[i].parent == next) do err = .Identity
	} else {
		err = .Identity
	}
	return close_install(run, child, err)
}

@(private)
remove_owned :: proc(parent: posix.FD, name: cstring, mode: u16, pin: Metadata_Pin, cleanup: ^dd.Error) -> dd.Error {
	if pin.id == {} do return .Identity
	_, exists, err := named_install(parent, name)
	if err != .None do return err
	if exists {
		fd, st, why := open_install_node(parent, name, mode, pin.id.device, cleanup)
		if why != .None do return why
		ok := metadata_pin(st) == pin
		flags: posix.AT_Flags
		if mode & TYPE_MASK == DIR_MODE {
			flags = {.REMOVEDIR}
			_, why = list_install(fd, nil, cleanup)
			ok = ok && why == .None
		}
		last, named := verify_install_node(parent, name, fd, mode, pin.id.device)
		ok = ok && named && same_node(st, last)
		closed := posix.close(fd)
		if closed != .OK do cleanup^ = .IO
		if !ok do return .Identity
		if closed != .OK do return .IO
		final, still_named, stat_error := named_install(parent, name)
		if stat_error != .None || !still_named || !stable(last.stat, final) do return .Identity
		if posix.unlinkat(parent, name, flags) != .OK do return .IO
	}
	if !install_sync(parent) do return .IO
	if !install_missing(parent, name) do return .Identity
	return .None
}
