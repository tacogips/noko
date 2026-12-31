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
named_id :: proc(dir: posix.FD, name: cstring, id: dd.Root_ID) -> bool {
	st, found, err := named_install(dir, name)
	return err == .None && ((!found && id == {}) || (found && identity(st) == id))
}

@(private)
private_install_stat :: proc(st: posix.stat_t, mode: u16, device: u64) -> bool {
	return identity(st).device == device && st.st_uid == posix.geteuid() && mode_of(st) == mode &&
		st.st_flags == 0 && (mode & TYPE_MASK == DIR_MODE || (st.st_nlink == 1 && st.st_size >= 0))
}

@(private)
verify_install_node :: proc(parent: posix.FD, name: cstring, fd: posix.FD, mode: u16, device: u64) -> (posix.stat_t, bool) {
	held: posix.stat_t
	named, found, err := named_install(parent, name)
	ok := err == .None && found && posix.fstat(fd, &held) == .OK && stable(held, named) &&
		private_install_stat(held, mode, device) && no_acl(fd) && install_xattrs(i32(fd), nil, 0, 0) == 0
	return held, ok
}

@(private)
open_install_node :: proc(parent: posix.FD, name: cstring, mode: u16, device: u64) -> (posix.FD, posix.stat_t, dd.Error) {
	before, found, err := named_install(parent, name)
	if err != .None do return -1, {}, err
	if !found || !private_install_stat(before, mode, device) do return -1, {}, .Identity
	flags := posix.O_Flags{.NOFOLLOW, .CLOEXEC, .NONBLOCK}
	if mode & TYPE_MASK == DIR_MODE do flags += {.DIRECTORY}
	fd := posix.openat(parent, name, flags)
	if fd < 0 do return -1, {}, .IO
	st, ok := verify_install_node(parent, name, fd, mode, device)
	if !ok || !stable(st, before) {
		if posix.close(fd) != .OK do return -1, {}, .IO
		return -1, {}, .Identity
	}
	return fd, st, .None
}

@(private)
create_tree_directory :: proc(parent: posix.FD, name: cstring, device: u64) -> (posix.FD, posix.stat_t, dd.Error) {
	if posix.mkdirat(parent, name, file_mode(0o700)) != .OK do return -1, {}, .IO
	fd, before, err := open_install_node(parent, name, DIR_MODE | 0o700, device)
	if err != .None do return -1, {}, err
	ok := posix.fchmod(fd, file_mode(0o755)) == .OK
	after, named := verify_install_node(parent, name, fd, DIR_MODE | 0o755, device)
	if !ok || !named || identity(before) != identity(after) {
		if posix.close(fd) != .OK do return -1, {}, .IO
		return -1, {}, .Identity
	}
	return fd, after, .None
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
list_install :: proc(fd: posix.FD, permitted: []cstring) -> (u16, dd.Error) {
	list_fd := posix.openat(fd, ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if list_fd < 0 do return 0, .IO
	handle := posix.fdopendir(list_fd)
	if handle == nil {
		_ = posix.close(list_fd)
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
	if posix.closedir(handle) != .OK do err = .IO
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
	leaf := slot_leaf(slot)
	if tree == {} do return named_id(run.fd, leaf, {})
	fd, st, err := open_install_node(run.fd, leaf, DIR_MODE | 0o755, run.root.directory.id.device)
	if err != .None do return false
	return posix.close(fd) == .OK && identity(st) == tree.id
}

@(private)
observe_install :: proc(run: ^Install_Run, recovery: bool) -> dd.Error {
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
		if incomplete {
			if !recovery || slot != .Candidate || run.record.journal.candidate != inv.tree {
				return .Recovery_Required
			}
			run.snapshot.incomplete_candidate = true
		}
		retiring := slot in run.record.journal.cleanup_started
		partial := inv.removed != 0 || run.record.remove_slot == slot
		if partial && !retiring do return .Recovery_Required
		if partial do run.snapshot.partial_cleanup += {slot}
		err = verify_inventory(run, slot, inv)
		if err != .None do return err
		if !partial && !incomplete {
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
verify_inventory :: proc(run: ^Install_Run, slot: dd.Slot, inv: ^Install_Inventory) -> dd.Error {
	fd, st, err := open_install_node(run.fd, slot_leaf(slot), DIR_MODE | 0o755, inv.tree.id.device)
	if err != .None do return err
	if identity(st) != inv.tree.id {
		err = .Identity
	} else {
		err = verify_inventory_directory(run, slot, inv, fd, -1)
		last, ok := verify_install_node(run.fd, slot_leaf(slot), fd, DIR_MODE | 0o755, inv.tree.id.device)
		if !ok || !stable(last, st) do err = .Identity
	}
	return close_install(run, fd, err)
}

@(private)
verify_inventory_directory :: proc(run: ^Install_Run, slot: dd.Slot, inv: ^Install_Inventory, fd: posix.FD, parent: int) -> dd.Error {
	names: [dd.BUNDLE_MEMBER_COUNT]cstring
	for part, i in install_layout {
		if part.parent == parent do names[i] = part.name
	}
	listed, err := list_install(fd, names[:])
	if err != .None do return err
	for part, i in install_layout {
		if part.parent != parent do continue
		bit := member_bit(i)
		m := inv.members[i]
		expected := m.id != {} && (inv.removed & bit) == 0
		seen := (listed & bit) != 0
		pending := run.record.remove_slot == slot && run.record.removing == u8(i+1)
		if expected != seen && !(expected && pending && !seen) do return .Membership
		if !seen do continue
		child, st, e := open_install_node(fd, part.name, part.mode, inv.tree.id.device)
		if e != .None do return e
		if identity(st) != m.id {
			e = .Identity
		} else if part.kind == .Directory {
			e = verify_inventory_directory(run, slot, inv, child, i)
		} else if (inv.ready & bit) != 0 {
			e = stream_member(run, child, -1, st, m)
		} else if u64(st.st_size) > m.length {
			e = .Bounds
		}
		last, ok := verify_install_node(fd, part.name, child, part.mode, inv.tree.id.device)
		if !ok || !stable(last, st) do e = .Identity
		e = close_install(run, child, e)
		if e != .None do return e
	}
	return .None
}

@(private)
stream_member :: proc(run: ^Install_Run, source, destination: posix.FD, st: posix.stat_t, m: Install_Member) -> dd.Error {
	if st.st_size < 0 || u64(st.st_size) != m.length do return .Membership
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	buffer: [32768]u8
	for offset := u64(0); offset < m.length; {
		if run.root.installer.cancelled(run.root.installer.user) do return .Cancelled
		n := int(min(u64(len(buffer)), m.length - offset))
		if !read_install(source, buffer[:n], offset) do return .IO
		sha2.update(&ctx, buffer[:n])
		if destination >= 0 && !write_install(destination, buffer[:n]) do return .IO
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
	err = copy_from_stage(run, request.bundle, source, &bundle)
	return close_install(run, source, err)
}

// The kernel pathname selects an entry to re-open from the pinned workspace.
// Compare the opened and transferred descriptors before using either identity.
@(private)
stage_source_current :: proc(w: ^Directory, relative: string, expected: posix.stat_t) -> bool {
	current := w.fd
	owned := false
	rest := relative
	ok := true
	for part in strings.split_iterator(&rest, "/") {
		buffer: [256]u8
		name := leaf_c(part, &buffer)
		if name == nil {
			ok = false
			break
		}
		before, found, err := named_install(current, name)
		if err != .None || !found || mode_of(before) & TYPE_MASK != DIR_MODE ||
		   identity(before).device != w.id.device {
			ok = false
			break
		}
		next := posix.openat(current, name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
		if next < 0 {
			ok = false
			break
		}
		held: posix.stat_t
		after, still_named, checked := named_install(current, name)
		ok = checked == .None && still_named && posix.fstat(next, &held) == .OK &&
			stable(held, before) && stable(held, after)
		if owned && posix.close(current) != .OK do ok = false
		current, owned = next, true
		if !ok do break
	}
	last: posix.stat_t
	ok = ok && owned && posix.fstat(current, &last) == .OK && stable(last, expected) &&
		directory_current(w)
	if owned && posix.close(current) != .OK do return false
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
	   !private_install_stat(source_stat, DIR_MODE | 0o755, device) || !no_acl(source) ||
	   install_xattrs(i32(source), nil, 0, 0) != 0 {
		return .Identity
	}
	relative := string(path[w.length+1:length])
	if !stage_source_current(w, relative, source_stat) {
		return .Identity
	}
	fdf := posix.fcntl(source, .GETFD)
	if fdf < 0 || (fdf & posix.FD_CLOEXEC) == 0 do return .Identity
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
	destination, st, e := create_tree_directory(run.fd, name, run.root.directory.id.device)
	if e != .None do return e
	if !install_sync(destination) || !install_sync(run.fd) do return close_install(run, destination, .IO)
	inv.tree.id = identity(st)
	next := run.record
	next.journal.candidate = inv.tree
	next.inventory[index] = inv
	err = save_next(run, next)
	if err == .None {
		err = copy_directory(run, source, destination, device, index, -1)
	}
	if err == .None && (!install_sync(run.fd) || !install_roots(run)) do err = .IO
	last, ok := verify_install_node(run.fd, name, destination, DIR_MODE | 0o755, inv.tree.id.device)
	if !ok || identity(last) != inv.tree.id || posix.fstat(source, &last) != .OK ||
	   !stable(source_stat, last) || !stage_source_current(w, relative, source_stat) {
		err = .Identity
	}
	return close_install(run, destination, err)
}

@(private)
copy_directory :: proc(run: ^Install_Run, source, destination: posix.FD, source_device: u64, index, parent: int) -> dd.Error {
	names: [dd.BUNDLE_MEMBER_COUNT]cstring
	expected: u16
	for part, i in install_layout {
		if part.parent == parent {
			names[i] = part.name
			expected |= member_bit(i)
		}
	}
	listed, err := list_install(source, names[:])
	if err != .None do return err
	if listed != expected do return .Membership
	for part, i in install_layout {
		if part.parent != parent do continue
		if run.root.installer.cancelled(run.root.installer.user) do return .Cancelled
		rfd, st, e := open_install_node(source, part.name, part.mode, source_device)
		if e != .None do return e
		e = install_copy_member(run, destination, rfd, st, source_device, index, i)
		last, ok := verify_install_node(source, part.name, rfd, part.mode, source_device)
		if !ok || !stable(st, last) do e = .Identity
		e = close_install(run, rfd, e)
		if e != .None do return e
	}
	names_found, e := list_install(destination, names[:])
	if e != .None do return e
	if names_found != expected do return .Membership
	if !install_sync(destination) do return .IO
	return .None
}

@(private)
install_copy_member :: proc(run: ^Install_Run, parent, source: posix.FD, source_stat: posix.stat_t, source_device: u64, index, i: int) -> dd.Error {
	part := install_layout[i]
	device := run.root.directory.id.device
	fd: posix.FD
	st: posix.stat_t
	err: dd.Error
	if part.kind == .Directory {
		fd, st, err = create_tree_directory(parent, part.name, device)
		if err != .None do return err
	} else {
		fd = posix.openat(parent, part.name, {.RDWR, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, file_mode(0o600))
		if fd < 0 do return .IO
		ok: bool
		st, ok = verify_install_node(parent, part.name, fd, FILE_MODE | 0o600, device)
		if !ok || posix.fchmod(fd, file_mode(part.mode & 0o777)) != .OK {
			err = .Identity
		} else {
			after, pinned := verify_install_node(parent, part.name, fd, part.mode, device)
			if !pinned || identity(after) != identity(st) do err = .Identity
		}
	}
	if err == .None && !install_sync(parent) do err = .IO
	if err == .None {
		next := run.record
		next.inventory[index].members[i].id = identity(st)
		err = save_next(run, next)
	}
	if err == .None {
		if part.kind == .Directory {
			err = copy_directory(run, source, fd, source_device, index, i)
		} else {
			m := run.record.inventory[index].members[i]
			err = stream_member(run, source, fd, source_stat, m)
			if err == .None && !install_sync(fd) do err = .IO
			if err == .None do err = compare_copy(run, source, fd, m.length)
		}
	}
	last, ok := verify_install_node(parent, part.name, fd, part.mode, device)
	if !ok || identity(st) != identity(last) do err = .Identity
	if part.kind != .Directory && u64(last.st_size) != run.record.inventory[index].members[i].length && err == .None {
		err = .Membership
	}
	err = close_install(run, fd, err)
	if err != .None do return err
	if !install_sync(parent) do return .IO
	next := run.record
	next.inventory[index].ready |= member_bit(i)
	return save_next(run, next)
}

@(private)
compare_copy :: proc(run: ^Install_Run, source, destination: posix.FD, length: u64) -> dd.Error {
	a, b: [32768]u8
	for offset := u64(0); offset < length; {
		if run.root.installer.cancelled(run.root.installer.user) do return .Cancelled
		n := int(min(u64(len(a)), length - offset))
		if !read_install(source, a[:n], offset) || !read_install(destination, b[:n], offset) do return .IO
		if string(a[:n]) != string(b[:n]) do return .Pin
		offset += u64(n)
	}
	return .None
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
	err: dd.Error
	if i == dd.BUNDLE_MEMBER_COUNT {
		err = remove_owned(run.fd, slot_leaf(slot), DIR_MODE | 0o755, tree.id)
	} else {
		fd, st, e := open_install_node(run.fd, slot_leaf(slot), DIR_MODE | 0o755, tree.id.device)
		if e != .None do return e
		err = .Identity
		if identity(st) == tree.id do err = remove_inventory_member(fd, inv, i, -1)
		err = close_install(run, fd, err)
	}
	if err != .None do return err
	next := run.record
	if i != dd.BUNDLE_MEMBER_COUNT do find_inventory(&next, tree).removed |= member_bit(i)
	next.removing = 0
	next.remove_slot = .None
	next.remove_tree = {}
	return save_next(run, next)
}

@(private)
remove_inventory_member :: proc(fd: posix.FD, inv: ^Install_Inventory, i, ancestor: int) -> dd.Error {
	parent := install_layout[i].parent
	if parent == ancestor {
		part := install_layout[i]
		return remove_owned(fd, part.name, part.mode, inv.members[i].id)
	}
	// Walk from the slot through the outermost remaining ancestor.
	next := parent
	for install_layout[next].parent != ancestor {
		next = install_layout[next].parent
	}
	part := install_layout[next]
	child, st, err := open_install_node(fd, part.name, part.mode, inv.tree.id.device)
	if err != .None do return err
	if identity(st) == inv.members[next].id {
		err = remove_inventory_member(child, inv, i, next)
	} else {
		err = .Identity
	}
	if posix.close(child) != .OK do return .IO
	return err
}

@(private)
remove_owned :: proc(parent: posix.FD, name: cstring, mode: u16, id: dd.Root_ID) -> dd.Error {
	if id == {} do return .Identity
	_, exists, err := named_install(parent, name)
	if err != .None do return err
	if exists {
		fd, st, why := open_install_node(parent, name, mode, id.device)
		if why != .None do return why
		ok := identity(st) == id
		flags: posix.AT_Flags
		if mode & TYPE_MASK == DIR_MODE {
			flags = {.REMOVEDIR}
			_, why = list_install(fd, nil)
			ok = ok && why == .None
		}
		last, named := verify_install_node(parent, name, fd, mode, id.device)
		ok = ok && named && stable(st, last)
		if posix.close(fd) != .OK do return .IO
		if !ok || !named_id(parent, name, id) do return .Identity
		if posix.unlinkat(parent, name, flags) != .OK do return .IO
	}
	if !install_sync(parent) || !named_id(parent, name, {}) do return .IO
	return .None
}
