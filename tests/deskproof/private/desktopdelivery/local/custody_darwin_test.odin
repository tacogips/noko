#+build darwin
package deliverylocal

import "core:fmt"
import "core:mem"
import "core:os"
import "core:sys/posix"
import "core:testing"
import dd ".."

CUSTODY_WITNESS :: "tests/deskproof/private/desktopdelivery/local/custody_darwin_test.odin"
CUSTODY_PIN :: dd.Bundle_Pin{generation = {0 = 1}, digest = {0 = 2}}
CUSTODY_PREVIOUS_PIN :: dd.Bundle_Pin{generation = {0 = 23}, digest = {0 = 2}}
CUSTODY_TX :: dd.ID{0 = 3}
CUSTODY_REVIEW :: dd.Digest{0 = 4}
CUSTODY_CALLER :: dd.ID{0 = 5}
CUSTODY_RUN :: dd.ID{0 = 6}
CUSTODY_MEMBERS :: 8
CUSTODY_ALL :: u16(0xff)
CUSTODY_BYTES :: [1]u8{0x37}
CUSTODY_DIR :: posix.O_Flags{.DIRECTORY, .NOFOLLOW, .CLOEXEC}

Custody_Case :: struct {
	t: ^testing.T,
	name: string,
	step: int,
	failed: bool,
	root: Root,
	workspace, store: Workspace,
	acquires, releases, attempts, consumes, inspections: int,
	leased: bool,
	busy, fail_release, corrupt_pending, drift_inspect: bool,
	created: [Install_Creation]int,
	seen_nonce: dd.ID,
}

custody_eq :: proc(c: ^Custody_Case, field: string, actual, expected: $T) -> bool {
	if c.failed {return false}
	ok := testing.expectf(c.t, actual == expected, "%s/%s step=%d field=%s expected=%v actual=%v",
		CUSTODY_WITNESS, c.name, c.step, field, expected, actual)
	c.failed = !ok
	return ok
}

custody_close_fd :: proc(c: ^Custody_Case, fd: posix.FD) {
	status := posix.close(fd)
	custody_eq(c, "descriptor.close", status, .OK)
}

custody_id :: proc(c: ^Custody_Case, fd: posix.FD) -> dd.Root_ID {
	st: posix.stat_t
	if !custody_eq(c, "descriptor.stat", posix.fstat(fd, &st), .OK) {return {}}
	return {u64(u32(st.st_dev)), u64(st.st_ino)}
}

custody_named_id :: proc(c: ^Custody_Case, fd: posix.FD, name: cstring, want: dd.Root_ID) {
	st: posix.stat_t
	status := posix.fstatat(fd, name, &st, {.SYMLINK_NOFOLLOW})
	if want == {} {
		if custody_eq(c, "name.absent", status != .OK, true) do custody_eq(c, "name.errno", posix.errno(), posix.Errno.ENOENT)
	} else if custody_eq(c, "name.stat", status, .OK) {
		custody_eq(c, string(name), dd.Root_ID{u64(u32(st.st_dev)), u64(st.st_ino)}, want)
	}
}

custody_subdir :: proc(c: ^Custody_Case, parent: posix.FD, leaf: cstring) -> posix.FD {
	if !custody_eq(c, "mkdir", posix.mkdirat(parent, leaf, file_mode(0o700)), .OK) {return -1}
	fd := posix.openat(parent, leaf, CUSTODY_DIR)
	if !custody_eq(c, "directory.open", fd >= 0, true) {return -1}
	return fd
}

custody_bundle :: proc() -> dd.Bundle {
	b := dd.Bundle{version = "1.0.0", build_number = 1}
	b.members = {
		{name = "Contents", kind = .Directory, mode = 0o755},
		{name = "Contents/Info.plist", kind = .Plist, mode = 0o644, length = 1},
		{name = "Contents/MacOS", kind = .Directory, mode = 0o755},
		{name = "Contents/MacOS/noko", kind = .Executable, role = .CLI, mode = 0o755, length = 1},
		{name = "Contents/MacOS/noko-app", kind = .Executable, role = .App, mode = 0o755, length = 1},
		{name = "Contents/MacOS/noko-storage", kind = .Executable, role = .Storage, mode = 0o755, length = 1},
		{name = "Contents/Resources", kind = .Directory, mode = 0o755},
		{name = "Contents/Resources/NokoAppIcon.icns", kind = .Icon, mode = 0o644, length = 1},
	}
	for &m in b.members {
		data := CUSTODY_BYTES
		if m.length != 0 do m.digest = dd.digest_bytes(data[:])
	}
	return b
}

custody_acquire :: proc(user: rawptr, root: dd.Root_ID) -> dd.Error {
	c := (^Custody_Case)(user)
	c.attempts += 1
	if !custody_eq(c, "lease.root", root, c.root.directory.id) ||
	   !custody_eq(c, "lease.already_held", c.leased, false) {return .Authority}
	if c.busy {return .Busy}
	c.acquires += 1
	c.leased = true
	return .None
}

custody_release :: proc(user: rawptr) -> dd.Error {
	c := (^Custody_Case)(user)
	if !custody_eq(c, "release.held", c.leased, true) && !c.leased {return .Authority}
	c.leased = false
	c.releases += 1
	return .IO if c.fail_release else .None
}

custody_consume :: proc(user: rawptr, grant: dd.Grant) -> dd.Error {
	c := (^Custody_Case)(user)
	if !custody_eq(c, "consume.held", c.leased, true) ||
	   !custody_eq(c, "consume.fresh", grant.nonce != {} && c.seen_nonce != grant.nonce, true) {return .Authority}
	c.seen_nonce = grant.nonce
	c.consumes += 1
	return .None
}

custody_source :: proc(w: ^Workspace, pin: dd.Bundle_Pin, _: mem.Allocator) -> (posix.FD, dd.Bundle, dd.Error) {
	if pin != CUSTODY_PIN {return -1, {}, .Pin}
	f, _, err := workspace_descriptor(w)
	if err != .None {return -1, {}, err}
	fd := posix.openat(f, "generation/Noko.app", CUSTODY_DIR)
	if fd < 0 {return -1, {}, .IO}
	return fd, custody_bundle(), .None
}

custody_compatible :: proc(_: rawptr, _, _: dd.Bundle_Pin) -> bool {return true}
custody_cancelled :: proc(_: rawptr) -> bool {return false}

custody_inspect :: proc(root: ^Root, slot: dd.Slot, pin: dd.Bundle_Pin, _: mem.Allocator) -> (dd.Bundle, dd.Outcome) {
	c := (^Custody_Case)(root.installer.user)
	c.inspections += 1
	if pin != CUSTODY_PIN && pin != CUSTODY_PREVIOUS_PIN {return {}, {primary = .Pin}}
	if c.drift_inspect {
		if posix.renameat(root.directory.fd, slot_leaf(slot), root.directory.fd, "drifted") != .OK {return {}, {primary = .IO}}
	}
	return custody_bundle(), {decision = .Allow, publication = .Unchanged}
}

foreign import custody_libc "system:c"
foreign custody_libc {
	@(link_name = "fsetxattr")
	custody_setattr :: proc "c"(fd: i32, name: cstring, value: rawptr, length: uint, offset: u32, flags: i32) -> i32 ---
}

custody_created :: proc(user: rawptr, kind: Install_Creation, fd: posix.FD) {
	c := (^Custody_Case)(user)
	c.created[kind] += 1
	if kind == .Pending && c.corrupt_pending {
		b := byte(1)
		custody_eq(c, "pending.inject_foreign_attribute",
			custody_setattr(i32(fd), "org.noko.deskproof", &b, 1, 0, 0), i32(0))
	}
}

custody_new_run :: proc(c: ^Custody_Case) -> Install_Run {
	return {root = &c.root, workspace = &c.workspace, fd = c.root.directory.fd, control = -1,
		record = {state = {root = c.root.directory.id}}}
}

custody_reopen :: proc(c: ^Custody_Case, run: ^Install_Run, want: dd.Error = .None) -> bool {
	if run.control >= 0 do custody_close_fd(c, run.control)
	run^ = custody_new_run(c)
	return custody_eq(c, "load_install_record", load_install_record(run), want)
}

// Normalize only kernel-assigned identity/stamp when a new file was created.
// Those values are sampled independently from the published name.
custody_save :: proc(c: ^Custody_Case, run: ^Install_Run, want: ^Install_Record) -> bool {
	old := run.record.self_id
	if !custody_eq(c, "save_next", save_next(run, want^), dd.Error.None) ||
	   !custody_eq(c, "save.attempted", run.attempted, true) ||
	   !custody_eq(c, "save.cleanup", run.cleanup_error, dd.Error.None) {return false}
	for name, i in ([2]cstring{INSTALL_CONTROL, INSTALL_RECORD}) {
		parent := run.fd if i == 0 else run.control
		flags := CUSTODY_DIR if i == 0 else posix.O_Flags{.NOFOLLOW, .CLOEXEC}
		fd := posix.openat(parent, name, flags)
		if !custody_eq(c, "published.open", fd >= 0, true) {return false}
		id, stamp := custody_id(c, fd), observe_metadata(fd)
		custody_close_fd(c, fd)
		if !custody_eq(c, "published.stamp_valid", valid_stamp(stamp, true), true) {return false}
		if i == 0 {
			want.control_id, want.control_stamp = id, stamp
		} else {
			want.self_id, want.self_stamp = id, stamp
		}
	}
	custody_named_id(c, run.control, INSTALL_PENDING, {})
	return custody_eq(c, "published.new_inode", want.self_id != old, true) &&
	       custody_eq(c, "published.record", run.record, want^) &&
	       custody_reopen(c, run) &&
	       custody_eq(c, "reopened.record", run.record, want^) &&
	       custody_version(c, run.control, "NOKO-INSTALL\x00\x03")
}

custody_magic :: proc(control: posix.FD) -> [len(INSTALL_RECORD_MAGIC)]u8 {
	bytes: [len(INSTALL_RECORD_MAGIC)]u8
	fd := posix.openat(control, INSTALL_RECORD, {.NOFOLLOW, .CLOEXEC})
	if fd < 0 {return {}}
	ok := read_install(fd, bytes[:], 0)
	closed := posix.close(fd)
	return bytes if ok && closed == .OK else {}
}

custody_version :: proc(c: ^Custody_Case, control: posix.FD, expected: string) -> bool {
	magic := custody_magic(control)
	return custody_eq(c, "state.version", string(magic[:]), expected)
}

custody_observe :: proc(c: ^Custody_Case, run: ^Install_Run, expected: dd.Snapshot,
                       recovery: bool, error := dd.Error.None, inspect := false) -> bool {
	if !custody_eq(c, "observe_install", observe_install(run, recovery, inspect), error) ||
	   !custody_eq(c, "observe.cleanup", run.cleanup_error, dd.Error.None) {return false}
	actual := &run.snapshot
	if !custody_eq(c, "snapshot.state", actual.state, expected.state) ||
	   !custody_eq(c, "snapshot.receipt_current", actual.receipt_current, expected.receipt_current) ||
	   !custody_eq(c, "snapshot.receipt_previous", actual.receipt_previous, expected.receipt_previous) ||
	   !custody_eq(c, "snapshot.receipt_transaction", actual.receipt_transaction, expected.receipt_transaction) ||
	   !custody_eq(c, "snapshot.receipt_review", actual.receipt_review, expected.receipt_review) ||
	   !custody_eq(c, "snapshot.journal", actual.journal, expected.journal) ||
	   !custody_eq(c, "snapshot.resolution", actual.resolution, expected.resolution) ||
	   !custody_eq(c, "snapshot.partial_cleanup", actual.partial_cleanup, expected.partial_cleanup) ||
	   !custody_eq(c, "snapshot.incomplete_candidate", actual.incomplete_candidate, expected.incomplete_candidate) {return false}
	for slot in dd.Slot {
		if !custody_eq(c, fmt.tprintf("slots.%v", slot), actual.slots[slot], expected.slots[slot]) {return false}
	}
	return custody_eq(c, "snapshot.ephemeral", actual^, expected)
}

custody_snapshot :: proc(state: dd.State, tx: dd.ID = {}, review: dd.Digest = {}, journal: dd.Journal = {}) -> dd.Snapshot {
	return {state = state, receipt_transaction = tx, receipt_review = review, journal = journal}
}

// Walk fixed input names. FDs belong to the caller until custody_close_tree.
custody_parents := [9]int{-1, 0, 1, 1, 3, 3, 3, 1, 7}
custody_leaves := [9]cstring{"Noko.app", "Contents", "Info.plist", "MacOS", "noko", "noko-app",
	"noko-storage", "Resources", "NokoAppIcon.icns"}
Custody_FDs :: [9]posix.FD

custody_close_tree :: proc(c: ^Custody_Case, fds: ^Custody_FDs) {
	for &fd in fds {
		if fd >= 0 do custody_close_fd(c, fd)
		fd = -1
	}
}

custody_member :: proc(c: ^Custody_Case, top: posix.FD, top_leaf: cstring, fds: ^Custody_FDs,
                       i: int, write_bytes: bool) -> Metadata_Pin {
	leaf := top_leaf
	b := custody_bundle()
	parent, mode, flags := top, u16(0o755), CUSTODY_DIR
	if i > 0 {
		parent = fds[custody_parents[i]]
		leaf = custody_leaves[i]
		mode = b.members[i-1].mode
		if b.members[i-1].kind != .Directory do flags = {.RDWR, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}
	}
	if .DIRECTORY in flags {
		if !custody_eq(c, "tree.mkdir", posix.mkdirat(parent, leaf, file_mode(0o700)), .OK) {return {}}
	}
	fd := posix.openat(parent, leaf, flags, file_mode(0o600))
	if !custody_eq(c, "tree.open", fd >= 0, true) {return {}}
	fds[i] = fd
	if !custody_eq(c, "tree.mode", posix.fchmod(fd, file_mode(mode)), .OK) {return {}}
	if .DIRECTORY not_in flags && write_bytes {
		data := CUSTODY_BYTES
		if !custody_eq(c, "tree.write", write_install(fd, data[:]), true) {return {}}
	}
	stamp := observe_metadata(fd)
	custody_eq(c, "tree.stamp_valid", valid_stamp(stamp, true), true)
	return {custody_id(c, fd), stamp}
}

custody_inventory :: proc() -> Install_Inventory {
	i := Install_Inventory{tree = {pin = CUSTODY_PIN}}
	for m, k in custody_bundle().members {
		i.members[k].length = m.length
		i.members[k].digest = m.digest
	}
	return i
}

custody_tree :: proc(c: ^Custody_Case, parent: posix.FD, leaf: cstring, fds: ^Custody_FDs) -> Install_Inventory {
	inv := custody_inventory()
	pin := custody_member(c, parent, leaf, fds, 0, false)
	inv.tree.id, inv.stamp = pin.id, pin.stamp
	for i in 1..=CUSTODY_MEMBERS {
		pin = custody_member(c, parent, leaf, fds, i, true)
		if c.failed {return {}}
		inv.members[i-1].id, inv.members[i-1].stamp = pin.id, pin.stamp
	}
	inv.ready = CUSTODY_ALL
	return inv
}

custody_presence :: proc(c: ^Custody_Case, run: ^Install_Run, fds: ^Custody_FDs, inv: Install_Inventory,
                         slot: dd.Slot, removed: u16, top: bool) {
	custody_named_id(c, run.fd, slot_leaf(slot), inv.tree.id if top else dd.Root_ID{})
	for i in 1..=CUSTODY_MEMBERS {
		parent := fds[custody_parents[i]]
		if parent >= 0 && (custody_parents[i] == 0 || removed & (u16(1) << uint(custody_parents[i]-1)) == 0) {
			want := inv.members[i-1].id if removed & (u16(1) << uint(i-1)) == 0 else dd.Root_ID{}
			custody_named_id(c, parent, custody_leaves[i], want)
		}
	}
}

custody_grant :: proc(request: dd.Request, transaction: dd.ID) -> dd.Grant {
	return {caller = CUSTODY_CALLER, run = CUSTODY_RUN, nonce = {0 = 11}, verified = true, deadline = max(u64),
		root = request.expect.root, verb = request.verb, sequence = request.expect.sequence,
		source = request.expect.current,
		desired = request.expect.current if request.verb == .Recover else request.bundle,
		transaction = transaction, review = request.review}
}

custody_codec :: proc(c: ^Custody_Case, value: Install_Record, magic := INSTALL_RECORD_MAGIC) -> bool {
	wire, again: [4097]u8
	n, err := encode_install_record(value, wire[:4096], magic)
	if !custody_eq(c, "codec.encode", err, dd.Error.None) ||
	   !custody_eq(c, "codec.size_within_cap", n > 0 && n <= 4096, true) {return false}
	decoded, status := decode_install_record(wire[:n])
	if !custody_eq(c, "codec.decode", status, dd.Error.None) ||
	   !custody_eq(c, "codec.record", decoded, value) {return false}
	m, encoded := encode_install_record(decoded, again[:4096], magic)
	if !custody_eq(c, "codec.canonical_size", m, n) ||
	   !custody_eq(c, "codec.reencode", encoded, dd.Error.None) ||
	   !custody_eq(c, "codec.canonical_bytes", string(again[:m]), string(wire[:n])) {return false}
	_, small := encode_install_record(value, again[:n-1], magic)
	if !custody_eq(c, "codec.writer_short", small, dd.Error.Bounds) {return false}
	for length in ([4]int{n-1, n+1, 4096, 4097}) {
		bad, read_error := decode_install_record(wire[:length])
		if !custody_eq(c, fmt.tprintf("codec.reject_length_%d", length), read_error, dd.Error.Record) ||
		   !custody_eq(c, "codec.rejected_record", bad, Install_Record{}) {return false}
	}
	if magic == INSTALL_RECORD_MAGIC {
		bad := value
		bad.self_stamp = {tag = 2}
		length, written := encode_install_record(bad, again[:4096])
		if !custody_eq(c, "codec.invalid_stamp_encoded", written, dd.Error.None) {return false}
		invalid, rejected := decode_install_record(again[:length])
		if !custody_eq(c, "codec.invalid_stamp_refused", rejected, dd.Error.Record) ||
		   !custody_eq(c, "codec.invalid_stamp_empty", invalid, Install_Record{}) {return false}
	}
	return true
}

custody_candidate :: proc(c: ^Custody_Case) {
	run := custody_new_run(c)
	defer if run.control >= 0 do custody_close_fd(c, run.control)
	fds: Custody_FDs = -1
	defer custody_close_tree(c, &fds)
	state := dd.State{root = c.root.directory.id}
	snapshot := custody_snapshot(state)
	if !custody_observe(c, &run, snapshot, false) {return}
	c.step += 1
	preview, out := install_preview(&c.root, &c.workspace, {verb = .Install, expect = state, bundle = CUSTODY_PIN})
	if !custody_eq(c, "candidate.intent.preview", out, dd.Outcome{decision = .Allow, publication = .Unchanged, state = state}) ||
	   !custody_eq(c, "candidate.intent.review", preview.review != {}, true) {return}
	next := Install_Record{state = state, journal = {transaction = CUSTODY_TX, verb = .Install,
		before = state, candidate = {pin = CUSTODY_PIN}, review = preview.review}}
	if !custody_save(c, &run, &next) || !custody_codec(c, next) {return}
	snapshot.journal = next.journal
	if !custody_observe(c, &run, snapshot, true) {return}

	c.step += 1
	pin := custody_member(c, run.fd, slot_leaf(.Candidate), &fds, 0, false)
	if c.failed {return}
	next.inventory[0] = custody_inventory()
	next.inventory[0].tree.id, next.inventory[0].stamp = pin.id, pin.stamp
	tree := next.inventory[0].tree
	next.journal.candidate = tree
	if !custody_save(c, &run, &next) || !custody_codec(c, next) {return}
	snapshot.journal = next.journal
	snapshot.slots[.Candidate] = tree
	snapshot.incomplete_candidate = true
	if !custody_observe(c, &run, snapshot, true) {return}
	denied := snapshot
	denied.incomplete_candidate = false
	if !custody_observe(c, &run, denied, false, .Recovery_Required) ||
	   !custody_observe(c, &run, snapshot, true) {return}

	// Creation is preorder. Directories become ready only after their descendants.
	for event in ([16]int{1, 2, -2, 3, 4, -4, 5, -5, 6, -6, -3, 7, 8, -8, -7, -1}) {
		c.step += 1
		i := abs(event)
		member := &next.inventory[0].members[i-1]
		if event > 0 {
			m := custody_member(c, run.fd, slot_leaf(.Candidate), &fds, i, false)
			if c.failed {return}
			member.id, member.stamp = m.id, m.stamp
		} else {
			if member.length != 0 {
				bytes := CUSTODY_BYTES
				if !custody_eq(c, "candidate.content.write", write_install(fds[i], bytes[:]), true) ||
				   !custody_eq(c, "candidate.content.sync", install_sync(fds[i]), true) {return}
			}
			next.inventory[0].ready |= u16(1) << uint(i-1)
		}
		if !custody_save(c, &run, &next) || !custody_codec(c, next) {return}
		snapshot.incomplete_candidate = event != -1
		if !custody_observe(c, &run, snapshot, true) {return}
		custody_presence(c, &run, &fds, next.inventory[0], .Candidate, 0, true)
	}
	// Production rejects a malformed proposed inventory before creating a pending file.
	c.step += 1
	bad := next
	bad.inventory[0].ready |= 0x100
	count := c.created[.Pending]
	custody_eq(c, "save.invalid_inventory", save_next(&run, bad), dd.Error.Record)
	custody_eq(c, "save.no_pending_creation", c.created[.Pending], count)
	custody_eq(c, "save.unchanged_record", run.record, next)
	custody_named_id(c, run.control, INSTALL_PENDING, {})
	if c.failed {return}
	c.step += 1
	effects := [3]dd.Change{
		{effect = .Start_Cleanup, source = .Candidate, before_source = tree},
		{effect = .Remove_Tree, source = .Candidate, before_source = tree},
		{effect = .Clear_Intent},
	}
	custody_recover(c, &run, snapshot, .Unchanged, {.Candidate}, effects[:])
}

// Seed a post-receipt uninstall with a real retired tree. No current/previous
// tree can be removed by finish_unlink. The journal owns this precise inode.
custody_retired :: proc(c: ^Custody_Case, run: ^Install_Run, fds: ^Custody_FDs,
                        next: ^Install_Record, snap: ^dd.Snapshot) -> bool {
	inv := custody_tree(c, run.fd, slot_leaf(.Current), fds)
	if c.failed {return false}
	tree := inv.tree
	initial := dd.State{root = c.root.directory.id, sequence = 1, current = CUSTODY_PIN}
	state := dd.State{root = initial.root, sequence = 2}
	before := Install_Record{state = initial, current = tree, inventory = {0 = inv},
		receipt_transaction = {0 = 9}, receipt_review = {0 = 10}}
	run.snapshot.slots[.Current] = tree
	if !custody_save(c, run, &before) {return false}
	snap^ = custody_snapshot(initial, before.receipt_transaction, before.receipt_review)
	snap.slots[.Current], snap.receipt_current = tree, tree.id
	if !custody_observe(c, run, snap^, false) {return false}
	c.step += 1
	preview, out := install_preview(&c.root, &c.workspace, {verb = .Uninstall, expect = initial})
	if !custody_eq(c, "retire.intent.preview", out, dd.Outcome{decision = .Allow, publication = .Unchanged,
	   transaction = {}, state = initial, remaining = {.Current}}) ||
	   !custody_eq(c, "retire.intent.review", preview.review != {}, true) {return false}
	intent := dd.Journal{before = initial, prior_transaction = before.receipt_transaction,
		prior_review = before.receipt_review, verb = .Uninstall, old_current = tree,
		transaction = CUSTODY_TX, review = preview.review}
	before.journal = intent
	if !custody_save(c, run, &before) {return false}
	snap.journal = intent
	if !custody_observe(c, run, snap^, true) {return false}
	c.step += 1
	move := dd.Change{effect = .Move_Exclusive, source = .Current, destination = .Retired_Current, before_source = tree}
	if !custody_eq(c, "retire.move", move_installed(run, move), dd.Error.None) {return false}
	snap.slots[.Current], snap.slots[.Retired_Current] = {}, tree
	if !custody_observe(c, run, snap^, true) {return false}
	c.step += 1
	next^ = before
	next.state, next.current = state, {}
	next.receipt_transaction, next.receipt_review = CUSTODY_TX, intent.review
	if !custody_save(c, run, next) {return false}
	snap.state, snap.receipt_current = state, {}
	snap.receipt_transaction, snap.receipt_review = CUSTODY_TX, intent.review
	if !custody_observe(c, run, snap^, true) {return false}
	c.step += 1
	next.journal.cleanup_started = {.Retired_Current}
	snap.journal = next.journal
	return custody_save(c, run, next) && custody_codec(c, next^) && custody_observe(c, run, snap^, true)
}

custody_remove_pending :: proc(next: ^Install_Record, index: int) {
	next.removing = u8(index)
	next.remove_slot = .Retired_Current
	next.remove_tree = next.inventory[0].tree
}

custody_retirement :: proc(c: ^Custody_Case, already_unlinked: bool) {
	run := custody_new_run(c)
	defer if run.control >= 0 do custody_close_fd(c, run.control)
	fds: Custody_FDs = -1
	defer custody_close_tree(c, &fds)
	next: Install_Record
	snap: dd.Snapshot
	if !custody_retired(c, &run, &fds, &next, &snap) {return}
	slot := dd.Slot.Retired_Current
	tree := next.inventory[0].tree
	removed: u16
	for index in ([9]int{8, 7, 6, 5, 4, 3, 2, 1, 9}) {
		c.step += 1
		custody_remove_pending(&next, index)
		snap.partial_cleanup = {slot}
		if !custody_save(c, &run, &next) || !custody_codec(c, next) ||
		   !custody_observe(c, &run, snap, true) {return}
		custody_presence(c, &run, &fds, next.inventory[0], slot, removed, true)
		if c.failed {return}
		if already_unlinked {
			// Only the physical unlink is injected. No completion state is
			// written, and the parent sync remains owed to finish_unlink.
			c.step += 1
			parent, leaf := run.fd, slot_leaf(slot)
			flags := posix.AT_Flags{.REMOVEDIR}
			if index <= CUSTODY_MEMBERS {
				parent, leaf = fds[custody_parents[index]], custody_leaves[index]
				if custody_bundle().members[index-1].kind != .Directory do flags = {}
			}
			if !custody_eq(c, "crash.unlink_only", posix.unlinkat(parent, leaf, flags), .OK) ||
			   !custody_reopen(c, &run) ||
			   !custody_eq(c, "crash.pending_record", run.record, next) ||
			   !custody_observe(c, &run, snap, true) {return}
			custody_eq(c, "crash.node_unobserved", run.slot_nodes[slot][0 if index == 9 else index], Install_Node{})
			custody_named_id(c, parent, leaf, {})
			if c.failed {return}
		}
		c.step += 1
		if !custody_eq(c, "finish_unlink", finish_unlink(&run, slot, tree), dd.Error.None) ||
		   !custody_eq(c, "unlink.cleanup", run.cleanup_error, dd.Error.None) {return}
		if index <= CUSTODY_MEMBERS do removed |= u16(1) << uint(index-1)
		next.removing, next.remove_slot, next.remove_tree = 0, .None, {}
		next.inventory[0].removed = removed
		old := next.self_id
		next.self_id, next.self_stamp = run.record.self_id, run.record.self_stamp
		custody_named_id(c, run.control, INSTALL_RECORD, next.self_id)
		custody_named_id(c, run.control, INSTALL_PENDING, {})
		if !custody_eq(c, "unlink.fresh_publication", next.self_id != old, true) ||
		   !custody_eq(c, "unlink.completed_record", run.record, next) ||
		   !custody_reopen(c, &run) || !custody_eq(c, "unlink.reopened_record", run.record, next) ||
		   !custody_codec(c, next) {return}
		if index == 9 {
			snap.slots[slot], snap.partial_cleanup = {}, {}
		}
		if !custody_observe(c, &run, snap, true) {return}
		custody_presence(c, &run, &fds, next.inventory[0], slot, removed, index != 9)
		if c.failed {return}
	}

	c.step += 1
	effects := [1]dd.Change{{effect = .Clear_Intent}}
	custody_recover(c, &run, snap, .Committed, {}, effects[:])
}

custody_recover :: proc(c: ^Custody_Case, run: ^Install_Run, snapshot: dd.Snapshot, publication: dd.Publication,
                        remaining: bit_set[dd.Slot], effects: []dd.Change) {
	state := snapshot.state
	request := dd.Request{verb = .Recover, expect = state, transaction = CUSTODY_TX}
	preview, out := install_preview(&c.root, &c.workspace, request)
	expected := dd.Outcome{decision = .Allow, publication = .Recovery_Required, transaction = CUSTODY_TX,
		state = state, remaining = remaining}
	plan := dd.Step{change = {effect = .Preview}, preview_count = len(effects), transaction = CUSTODY_TX, review = preview.review}
	copy(plan.preview[:], effects)
	if !custody_eq(c, "recover.preview.outcome", out, expected) ||
	   !custody_eq(c, "recover.preview.plan", preview, plan) ||
	   !custody_eq(c, "recover.preview.review", preview.review != {}, true) {return}
	request.review = preview.review
	grant := custody_grant(request, CUSTODY_TX)
	out = apply(&c.root, &c.workspace, request, &grant)
	expected.publication, expected.remaining = publication, {}
	if !custody_eq(c, "recover.apply", out, expected) || !custody_reopen(c, run) {return}
	resolution := dd.Resolution{CUSTODY_TX, request.review, state.sequence, publication == .Committed}
	snap := snapshot
	snap.journal, snap.resolution, snap.slots = {}, resolution, {}
	if !custody_observe(c, run, snap, true) ||
	   !custody_eq(c, "recover.retired_inventory_cleared", run.record.inventory, [3]Install_Inventory{}) {return}
	request.review = {}
	repeat, repeated := install_preview(&c.root, &c.workspace, request)
	custody_eq(c, "recover.complete", repeat, dd.Step{change = {effect = .Complete}, transaction = CUSTODY_TX,
		next_state = state, resolution = resolution})
	if !custody_eq(c, "recover.complete.outcome", repeated, expected) {return}
	request.review = resolution.review
	grant.nonce[0] += 1
	repeated = apply(&c.root, &c.workspace, request, &grant)
	custody_eq(c, "recover.complete.affirmative_outcome", repeated, expected)
	custody_eq(c, "recover.consume", c.consumes, 1)
	custody_eq(c, "recover.leases", [3]int{c.attempts, c.acquires, c.releases}, [3]int{5, 5, 5})
}

custody_publication_cut :: proc(c: ^Custody_Case, phase: int) {
	run := custody_new_run(c)
	defer if run.control >= 0 do custody_close_fd(c, run.control)
	fds: Custody_FDs = -1
	defer custody_close_tree(c, &fds)
	next: Install_Record
	snap: dd.Snapshot
	if !custody_retired(c, &run, &fds, &next, &snap) {return}
	c.step += 1
	original := next
	custody_remove_pending(&next, 8)
	pending_id: dd.Root_ID
	{
		// Materialize the crash's persisted input without running the later
		// parts of save_next. Use the production writer at its file-sync cut.
		fd, node, err := fresh_file(run.control, INSTALL_PENDING, next.state.root.device, &run.cleanup_error)
		if !custody_eq(c, "cut.pending.create", err, dd.Error.None) {return}
		defer custody_close_fd(c, fd)
		pending_id = custody_id(c, fd)
		next.self_id, next.self_stamp = pending_id, observe_metadata(fd)
		if phase == 3 {
			read_only := posix.openat(run.control, INSTALL_PENDING, {.NOFOLLOW, .CLOEXEC})
			if !custody_eq(c, "cut.read_only.open", read_only >= 0, true) {return}
			defer custody_close_fd(c, read_only)
			data := CUSTODY_BYTES
			_, failure := write_pending(&run, read_only, node, data[:])
			if !custody_eq(c, "cut.write_io", failure, dd.Error.IO) {return}
		} else if phase >= 1 {
			bytes: [4096]u8
			n, encoded := encode_install_record(next, bytes[:])
			if !custody_eq(c, "cut.encode", encoded, dd.Error.None) {return}
			_, synced := write_pending(&run, fd, node, bytes[:n])
			if !custody_eq(c, "cut.file_sync", synced, dd.Error.None) {return}
		}
	}
	custody_named_id(c, run.control, INSTALL_PENDING, pending_id)
	custody_named_id(c, run.control, INSTALL_RECORD, original.self_id)
	if phase == 2 {
		if !custody_eq(c, "cut.rename", posix.renameat(run.control, INSTALL_PENDING, run.control, INSTALL_RECORD),
			.OK) {return}
		custody_named_id(c, run.control, INSTALL_RECORD, pending_id)
		custody_named_id(c, run.control, INSTALL_PENDING, {})
	}
	c.step += 1
	if phase != 2 {
		if !custody_reopen(c, &run, .Recovery_Required) {return}
		custody_eq(c, "cut.no_loaded_receipt", run.record, Install_Record{state = {root = original.state.root}})
		_, out := install_preview(&c.root, &c.workspace, {verb = .Recover, expect = original.state, transaction = CUSTODY_TX})
		custody_eq(c, "cut.public_refusal", out, dd.Outcome{decision = .Recovery_Required,
			primary = .Recovery_Required, publication = .Recovery_Required, state = {root = original.state.root}})
		custody_named_id(c, run.control, INSTALL_RECORD, original.self_id)
		custody_named_id(c, run.control, INSTALL_PENDING, pending_id)
		custody_eq(c, "cut.no_consume", c.consumes, 0)
		custody_eq(c, "cut.lease_balance", [3]int{c.attempts, c.acquires, c.releases}, [3]int{2, 2, 2})
	} else {
		if !custody_reopen(c, &run) || !custody_eq(c, "cut.renamed_record", run.record, next) {return}
		snap.partial_cleanup = {.Retired_Current}
		if !custody_observe(c, &run, snap, true) {return}
	}
	custody_presence(c, &run, &fds, next.inventory[0], .Retired_Current, 0, true)
}

custody_substitution :: proc(c: ^Custody_Case, kind: string) {
	run := custody_new_run(c)
	defer if run.control >= 0 do custody_close_fd(c, run.control)
	fds: Custody_FDs = -1
	defer custody_close_tree(c, &fds)
	next: Install_Record
	snap: dd.Snapshot
	if !custody_retired(c, &run, &fds, &next, &snap) {return}
	c.step += 1
	custody_remove_pending(&next, 8)
	snap.partial_cleanup = {.Retired_Current}
	if !custody_save(c, &run, &next) || !custody_observe(c, &run, snap, true) {return}
	old := next
	victim := old.inventory[0].members[7].id
	sibling := old.inventory[0].members[1].id
	c.step += 1
	switch kind {
	case "inode":
		leaf := custody_leaves[8]
		if !custody_eq(c, "substitute.stash_inode", posix.renameat(fds[7], leaf, run.fd, "original"), .OK) {return}
		custody_close_fd(c, fds[8])
		fds[8] = -1
		victim = custody_member(c, run.fd, nil, &fds, 8, true).id
		if !custody_eq(c, "substitute.fresh_inode", victim != old.inventory[0].members[7].id, true) {return}
	case "sibling":
		leaf := custody_leaves[2]
		if !custody_eq(c, "substitute.stash_sibling", posix.renameat(fds[1], leaf, run.fd, "original"), .OK) {return}
		custody_close_fd(c, fds[2])
		fds[2] = -1
		sibling = custody_member(c, run.fd, nil, &fds, 2, true).id
		if !custody_eq(c, "substitute.fresh_sibling", sibling != old.inventory[0].members[1].id, true) {return}
	case "saved_stamp":
		// The disk image represents the earlier accepted metadata. Its
		// valid stamp differs from the independently observed live stamp.
		live := old.inventory[0].members[7].stamp
		saved := Metadata_Stamp{tag = 2, digest = {0 = live.digest[0] ~ 0xff, 1 = 1}}
		old.inventory[0].members[7].stamp = saved
		fd, node, made := fresh_file(run.control, INSTALL_PENDING, old.state.root.device, &run.cleanup_error)
		if !custody_eq(c, "stamp.pending", made, dd.Error.None) {return}
		old.self_id, old.self_stamp = custody_id(c, fd), node.stamp
		data: [4096]u8
		n, encoded := encode_install_record(old, data[:])
		written := encoded
		if encoded == .None {
			_, written = write_pending(&run, fd, node, data[:n])
		}
		custody_close_fd(c, fd)
		if !custody_eq(c, "stamp.persisted_earlier_observation", written, dd.Error.None) ||
		   !custody_eq(c, "stamp.publish_input", posix.renameat(run.control, INSTALL_PENDING, run.control, INSTALL_RECORD),
			.OK) ||
		   !custody_reopen(c, &run) ||
		   !custody_eq(c, "stamp.loaded_exactly", run.record, old) {return}
	case "completion_save":
		c.corrupt_pending = true
		if !custody_eq(c, "unlink.completion_save_failure", finish_unlink(&run, .Retired_Current, old.remove_tree),
			dd.Error.Identity) ||
		   !custody_eq(c, "unlink.attempted_save", run.attempted, true) ||
		   !custody_eq(c, "unlink.old_record_retained", run.record, old) {return}
		custody_named_id(c, fds[7], custody_leaves[8], {})
		custody_named_id(c, run.control, INSTALL_RECORD, old.self_id)
		if !custody_reopen(c, &run, .Recovery_Required) {return}
		_, out := install_preview(&c.root, &c.workspace, {verb = .Recover, expect = old.state, transaction = CUSTODY_TX})
		custody_eq(c, "unlink.completion_reopen_fenced", out, dd.Outcome{decision = .Recovery_Required,
			primary = .Recovery_Required, publication = .Recovery_Required, state = {root = old.state.root}})
		custody_eq(c, "unlink.completion_no_consume", c.consumes, 0)
		custody_eq(c, "unlink.completion_balanced", [3]int{c.attempts, c.acquires, c.releases}, [3]int{2, 2, 2})
		return
	case "metadata":
		value := byte(1)
		if !custody_eq(c, "substitute.xattr", custody_setattr(i32(fds[8]), "org.noko.deskproof", &value, 1, 0, 0), i32(0)) ||
		   !custody_eq(c, "substitute.refused_stamp", observe_metadata(fds[8]), Metadata_Stamp{}) {return}
	case:
		return
	}
	tree := old.inventory[0].tree
	if !custody_eq(c, "finish_unlink.refused", finish_unlink(&run, .Retired_Current, tree), dd.Error.Identity) ||
	   !custody_eq(c, "finish_unlink.no_attempt", run.attempted, false) ||
	   !custody_eq(c, "finish_unlink.cleanup", run.cleanup_error, dd.Error.None) ||
	   !custody_reopen(c, &run) ||
	   !custody_eq(c, "finish_unlink.record_survives", run.record, old) ||
	   !custody_observe(c, &run, snap, true, .Identity) {return}
	custody_named_id(c, fds[7], custody_leaves[8], victim)
	custody_named_id(c, fds[1], custody_leaves[2], sibling)
	custody_named_id(c, run.control, INSTALL_PENDING, {})
	_, out := install_preview(&c.root, &c.workspace, {verb = .Recover, transaction = CUSTODY_TX, expect = old.state})
	custody_eq(c, "substitute.public_refusal", out, dd.Outcome{decision = .Recovery_Required, primary = .Identity,
		publication = .Recovery_Required, transaction = CUSTODY_TX, state = old.state, remaining = {.Retired_Current}})
	custody_eq(c, "substitute.no_consume", c.consumes, 0)
	custody_eq(c, "substitute.lease_balance", [3]int{c.attempts, c.acquires, c.releases}, [3]int{2, 2, 2})
}

custody_seed_wire :: proc(c: ^Custody_Case, control, file: posix.FD, bytes: []u8) -> bool {
	return custody_eq(c, "seed.rewind", posix.lseek(file, 0, .SET), posix.off_t(0)) &&
	       custody_eq(c, "seed.write", write_install(file, bytes), true) &&
	       custody_eq(c, "seed.length", posix.ftruncate(file, posix.off_t(len(bytes))), .OK) &&
	       custody_eq(c, "seed.sync", install_sync(file) && install_sync(control), true)
}

custody_check_wire :: proc(c: ^Custody_Case, control, file: posix.FD, id: dd.Root_ID, bytes: []u8) -> bool {
	readback: [4097]u8
	st: posix.stat_t
	custody_named_id(c, control, INSTALL_RECORD, id)
	custody_named_id(c, control, INSTALL_PENDING, {})
	return custody_eq(c, "state.readback.stat", posix.fstat(file, &st), .OK) &&
	       custody_eq(c, "state.readback.length", st.st_size, posix.off_t(len(bytes))) &&
	       custody_eq(c, "state.readback.read", read_install(file, readback[:len(bytes)], 0), true) &&
	       custody_eq(c, "state.readback.bytes", string(readback[:len(bytes)]), string(bytes))
}

custody_legacy_vector :: proc(next: Install_Record) -> Install_Record {
	// Specify what the legacy codec reconstructs without touching live metadata.
	legacy := next
	legacy.self_id = {}
	legacy.control_stamp, legacy.self_stamp = METADATA_ABSENT, METADATA_ABSENT
	legacy.inventory[0].stamp = METADATA_ABSENT
	for &member in legacy.inventory[0].members do member.stamp = METADATA_ABSENT
	return legacy
}

custody_legacy :: proc(c: ^Custody_Case, magic: string, adjustment: int, drift: bool) {
	run := custody_new_run(c)
	defer if run.control >= 0 do custody_close_fd(c, run.control)
	fds: Custody_FDs = -1
	defer custody_close_tree(c, &fds)
	inv := custody_tree(c, run.fd, slot_leaf(.Current), &fds)
	if c.failed {return}
	state := dd.State{root = c.root.directory.id, sequence = 1, current = CUSTODY_PIN}
	next := Install_Record{state = state, current = inv.tree, inventory = {0 = inv},
		receipt_transaction = CUSTODY_TX, receipt_review = CUSTODY_REVIEW}
	control, control_node, err := fresh_directory(run.fd, INSTALL_CONTROL, state.root.device, &run.cleanup_error)
	if !custody_eq(c, "seed.control", err, dd.Error.None) {return}
	run.control = control
	next.control_id, next.control_stamp = identity(control_node.stat), control_node.stamp
	file, file_node, created := fresh_file(control, INSTALL_RECORD, state.root.device, &run.cleanup_error)
	if !custody_eq(c, "seed.state", created, dd.Error.None) {return}
	defer custody_close_fd(c, file)
	next.self_id, next.self_stamp = identity(file_node.stat), file_node.stamp
	legacy := custody_legacy_vector(next)
	if !custody_codec(c, legacy, magic) {return}
	bytes: [4097]u8
	n, encoded := encode_install_record(next, bytes[:4096], magic)
	if !custody_eq(c, "seed.encode", encoded, dd.Error.None) {return}
	decoded, decode_error := decode_install_record(bytes[:n])
	if !custody_eq(c, "legacy.canonical.decode", decode_error, dd.Error.None) ||
	   !custody_eq(c, "legacy.canonical.absent_fields", decoded, legacy) {return}

	control_absent := next.control_stamp == METADATA_ABSENT && next.self_stamp == METADATA_ABSENT
	tree_absent := inv.stamp == METADATA_ABSENT
	for member in inv.members do tree_absent = tree_absent && member.stamp == METADATA_ABSENT
	absent := control_absent && tree_absent
	status := dd.Request{verb = .Status}
	if adjustment == 0 && !absent {
		// With live provenance, use a v3 record as a positive control on
		// the very same inodes before writing the legacy bytes.
		current_wire: [4096]u8
		current_size, current_error := encode_install_record(next, current_wire[:])
		if !custody_eq(c, "present.v3.encode", current_error, dd.Error.None) ||
		   !custody_eq(c, "present.v3.canonical_size", current_size, 3408) ||
		   !custody_seed_wire(c, run.control, file, current_wire[:current_size]) ||
		   !custody_reopen(c, &run) ||
		   !custody_eq(c, "present.v3.reopened_record", run.record, next) {return}
		_, out := install_preview(&c.root, &c.workspace, status)
		if !custody_eq(c, "present.v3.status", out, dd.Outcome{decision = .Allow, publication = .Committed,
			transaction = CUSTODY_TX, state = state, remaining = {.Current}}) ||
		   !custody_check_wire(c, run.control, file, next.self_id, current_wire[:current_size]) {return}
	}

	if adjustment == 4097 {n = adjustment} else {n += adjustment}
	wire := bytes[:n]
	if !custody_seed_wire(c, run.control, file, wire) {return}
	c.step += 1
	if adjustment != 0 {
		expected := dd.Error.Bounds if adjustment == 4097 else dd.Error.Record
		if !custody_reopen(c, &run, expected) {return}
		_, out := install_preview(&c.root, &c.workspace, status)
		custody_eq(c, "codec.public_refusal", out, dd.Outcome{decision = .Recovery_Required,
			primary = expected, publication = .Recovery_Required, state = {root = state.root}})
		custody_presence(c, &run, &fds, inv, .Current, 0, true)
		custody_check_wire(c, run.control, file, next.self_id, wire)
		custody_eq(c, "codec.no_consume", c.consumes, 0)
		custody_eq(c, "codec.lease_balance", [3]int{c.attempts, c.acquires, c.releases}, [3]int{1, 1, 1})
		return
	}
	if !absent {
		load_error := dd.Error.None if control_absent else dd.Error.Identity
		if !custody_reopen(c, &run, load_error) {return}
		expected := dd.Outcome{decision = .Recovery_Required, primary = .Identity,
			publication = .Recovery_Required, state = {root = state.root}}
		if control_absent {
			expected.state = state
			expected.remaining = {.Current}
		}
		_, out := install_preview(&c.root, &c.workspace, status)
		if !custody_eq(c, "present.legacy.status", out, expected) ||
		   !custody_check_wire(c, run.control, file, next.self_id, wire) ||
		   !custody_eq(c, "present.no_consume", c.consumes, 0) ||
		   !custody_eq(c, "present.lease_balance", [3]int{c.attempts, c.acquires, c.releases}, [3]int{2, 2, 2}) {return}
		custody_presence(c, &run, &fds, inv, .Current, 0, true)
	}

	// The occupied legacy acceptance and drift histories require a real
	// absent fixture. A successful refusal above cannot close those cases.
	if !custody_eq(c, "legacy.root.absent", inv.stamp, METADATA_ABSENT) {return}
	for member, i in inv.members {
		if !custody_eq(c, fmt.tprintf("legacy.member_%d.absent", i), member.stamp, METADATA_ABSENT) {return}
	}
	if !custody_eq(c, "legacy.control.absent", next.control_stamp, METADATA_ABSENT) ||
	   !custody_eq(c, "legacy.state.absent", next.self_stamp, METADATA_ABSENT) {return}
	if !custody_reopen(c, &run) || !custody_eq(c, "legacy.reopened_record", run.record, next) {return}
	snap := custody_snapshot(state, CUSTODY_TX, CUSTODY_REVIEW)
	snap.slots[.Current], snap.receipt_current = inv.tree, inv.tree.id
	if drift {
		value := byte(1)
		if !custody_eq(c, "legacy.foreign_metadata", custody_setattr(i32(fds[0]), "org.noko.deskproof", &value, 1, 0, 0),
			i32(0)) {return}
		if !custody_observe(c, &run, snap, true, .Identity) {return}
		want := dd.Outcome{
			decision = .Recovery_Required, primary = .Identity, publication = .Recovery_Required,
			state = state, remaining = {.Current}}
		_, out := install_preview(&c.root, &c.workspace, status)
		custody_eq(c, "legacy.observe.refusal", install_fail(&run, .Identity), want)
		custody_eq(c, "legacy.drift.public_refusal", out, want)
		custody_version(c, run.control, magic)
		custody_check_wire(c, run.control, file, next.self_id, wire)
		custody_eq(c, "legacy.drift.no_consume", c.consumes, 0)
		custody_eq(c, "legacy.drift.lease_balance", [3]int{c.attempts, c.acquires, c.releases}, [3]int{1, 1, 1})
		return
	}
	if !custody_observe(c, &run, snap, false) {return}
	request := dd.Request{verb = .Uninstall, expect = state}
	preview, out := install_preview(&c.root, &c.workspace, request)
	if !custody_eq(c, "legacy.preview", out, dd.Outcome{decision = .Allow, publication = .Unchanged,
	    state = state, remaining = {.Current}}) ||
	   !custody_eq(c, "legacy.preview.effect", preview.change.effect, dd.Effect.Preview) ||
	   !custody_eq(c, "legacy.preview.review", preview.review != {}, true) ||
	   !custody_check_wire(c, run.control, file, next.self_id, wire) {return}
	request.review = preview.review
	grant := custody_grant(request, dd.ID{0 = 17})
	grant.verified = false
	out = apply(&c.root, &c.workspace, request, &grant)
	if !custody_eq(c, "legacy.denied_save", out, dd.Outcome{decision = .Unauthorized, primary = .Authority,
	    publication = .Unchanged, state = state, remaining = {.Current}}) ||
	   !custody_version(c, run.control, magic) ||
	   !custody_eq(c, "legacy.denied_consume", c.consumes, 0) {return}
	if !custody_check_wire(c, run.control, file, next.self_id, wire) {return}
	c.step += 1
	grant.verified = true
	out = apply(&c.root, &c.workspace, request, &grant)
	if !custody_eq(c, "legacy.authorized_save", out, dd.Outcome{decision = .Allow,
	    publication = .Committed, transaction = grant.transaction, state = {root = state.root, sequence = 2}}) ||
	   !custody_reopen(c, &run) || !custody_version(c, run.control, INSTALL_RECORD_MAGIC) {return}
	custody_eq(c, "legacy.final_inventory", run.record.inventory, [3]Install_Inventory{})
	custody_eq(c, "legacy.final_journal", run.record.journal, dd.Journal{})
	custody_eq(c, "legacy.consume", c.consumes, 1)
	custody_eq(c, "legacy.lease_balance", [3]int{c.attempts, c.acquires, c.releases}, [3]int{3, 3, 3})
}

custody_copy :: proc(c: ^Custody_Case, variant: string) {
	w := &c.workspace
	parent := custody_subdir(c, w.directory.fd, "generation")
	if parent < 0 {return}
	defer custody_close_fd(c, parent)
	fds: Custody_FDs = -1
	defer custody_close_tree(c, &fds)
	inv := custody_tree(c, parent, "Noko.app", &fds)
	if c.failed {return}
	creation := Stage_Creation{nodes = {0 = {inv.tree.id, inv.stamp}}}
	for m, i in inv.members do creation.nodes[i+1] = {m.id, m.stamp}
	cleanup: dd.Error
	unsealed, absent := load_stage_metadata(w, CUSTODY_PIN, &cleanup)
	if !custody_eq(c, "stage.missing_record", absent, dd.Error.None) ||
	   !custody_eq(c, "stage.missing_evidence", unsealed, Stage_Creation{}) ||
	   !custody_eq(c, "stage.seal", stage_seal_metadata(w, parent, "Noko.app", CUSTODY_PIN, creation, &cleanup),
			dd.Error.None) {return}
	sealed, err := load_stage_metadata(w, CUSTODY_PIN, &cleanup)
	if !custody_eq(c, "stage.load", err, dd.Error.None) ||
	   !custody_eq(c, "stage.bound_evidence", sealed, creation) ||
	   !custody_eq(c, "stage.cleanup", cleanup, dd.Error.None) {return}
	wrong := CUSTODY_PIN
	wrong.digest[0] += 1
	_, err = load_stage_metadata(w, wrong, &cleanup)
	if !custody_eq(c, "stage.wrong_bundle", err, dd.Error.Identity) {return}
	// Borrow the same store from a different pinned workspace.
	foreign_fd := custody_subdir(c, c.store.directory.fd, "other-workspace")
	if foreign_fd < 0 {return}
	defer custody_close_fd(c, foreign_fd)
	other, opened := workspace_open(foreign_fd, custody_id(c, foreign_fd))
	if !custody_eq(c, "stage.other_workspace.open", opened, dd.Error.None) {return}
	defer custody_eq(c, "stage.other_workspace.close", workspace_close(&other), dd.Error.None)
	if !custody_eq(c, "stage.other_workspace.bind", workspace_bind_stage_metadata(&other, &c.store), dd.Error.None) {return}
	_, err = load_stage_metadata(&other, CUSTODY_PIN, &cleanup)
	if !custody_eq(c, "stage.wrong_workspace", err, dd.Error.Identity) {return}
	if variant == "exact" && !custody_stage_controls(c, parent, &fds, &creation) {return}

	c.step += 1
	state := dd.State{root = c.root.directory.id}
	request := dd.Request{verb = .Install, expect = state, bundle = CUSTODY_PIN}
	preview, out := install_preview(&c.root, w, request)
	changes := [dd.MAX_CHANGES]dd.Change{
		0 = {effect = .Write_Intent},
		1 = {effect = .Copy_Candidate, destination = .Candidate, before_source = {pin = CUSTODY_PIN}},
		2 = {effect = .Move_Exclusive, source = .Candidate, destination = .Current, before_source = {pin = CUSTODY_PIN}},
		3 = {effect = .Publish_Receipt},
		4 = {effect = .Clear_Intent},
	}
	// Symbolic preview preimages carry the pin before creation, and no inode.
	if !custody_eq(c, "copy.preview.outcome", out, dd.Outcome{decision = .Allow, publication = .Unchanged, state = state}) ||
	   !custody_eq(c, "copy.preview.effect", preview.change.effect, dd.Effect.Preview) ||
	   !custody_eq(c, "copy.preview.count", preview.preview_count, 5) ||
	   !custody_eq(c, "copy.preview.effects", preview.preview, changes) ||
	   !custody_eq(c, "copy.preview.review", preview.review != {}, true) {return}
	request.review = preview.review
	grant := custody_grant(request, CUSTODY_TX)
	c.step += 1
	defer w.metadata_store = &c.store.directory
	switch variant {
	case "busy":
		c.busy = true
		out = apply(&c.root, w, request, &grant)
		custody_eq(c, "copy.busy", out, dd.Outcome{decision = .Busy, primary = .Busy, publication = .Unchanged, state = state})
		custody_named_id(c, c.root.directory.fd, INSTALL_CONTROL, {})
		custody_eq(c, "copy.no_consume", c.consumes, 0)
		custody_eq(c, "copy.busy_leases", [3]int{c.attempts, c.acquires, c.releases}, [3]int{2, 1, 1})
		return
	case "flock":
		fd := posix.openat(c.root.directory.fd, ".", CUSTODY_DIR)
		if !custody_eq(c, "copy.flock.open", fd >= 0, true) {return}
		defer custody_close_fd(c, fd)
		if !custody_eq(c, "copy.flock.hold", delivery_flock(i32(fd), 2 | 4), i32(0)) {return}
		out = apply(&c.root, w, request, &grant)
		custody_eq(c, "copy.flock.busy", out, dd.Outcome{decision = .Busy, primary = .Busy, publication = .Unchanged, state = state})
		custody_named_id(c, c.root.directory.fd, INSTALL_CONTROL, {})
		custody_eq(c, "copy.flock.no_consume", c.consumes, 0)
		custody_eq(c, "copy.flock.no_external_lease", [3]int{c.attempts, c.acquires, c.releases}, [3]int{1, 1, 1})
		return
	case "pending":
		c.corrupt_pending = true
	case "cleanup":
		c.fail_release = true
	case "stale_store":
		if !custody_eq(c, "stage.store.replaced_name", posix.renameat(c.store.directory.fd, "other-workspace",
			c.store.directory.fd, "previous-workspace"), .OK) {return}
		// Point at a separately held directory whose recorded name no longer
		// names it, modeling a stale run-owner binding.
		w.metadata_store = &other.directory
	case "exact":
	}
	out = apply(&c.root, w, request, &grant)
	if !custody_eq(c, "copy.single_consume", c.consumes, 1) ||
	   !custody_eq(c, "copy.leases", [3]int{c.attempts, c.acquires, c.releases}, [3]int{2, 2, 2}) {return}
	if variant == "pending" || variant == "stale_store" {
		transaction := CUSTODY_TX
		remaining: bit_set[dd.Slot]
		if variant == "stale_store" do remaining = {.Candidate}
		if !custody_eq(c, "copy.failed_publication", out, dd.Outcome{decision = .Recovery_Required, primary = .Identity,
			publication = .Recovery_Required, transaction = transaction, state = state, remaining = remaining}) {return}
		run := custody_new_run(c)
		defer if run.control >= 0 do custody_close_fd(c, run.control)
		if variant == "pending" {
			custody_reopen(c, &run, .Recovery_Required)
			custody_named_id(c, run.control, INSTALL_RECORD, {})
		} else {
			if custody_reopen(c, &run) {
				custody_eq(c, "stage.stale_store.no_candidate", run.record.journal.candidate, dd.Tree{pin = CUSTODY_PIN})
			}
		}
		custody_named_id(c, run.fd, slot_leaf(.Candidate), {})
		return
	}

	state = {state.root, 1, CUSTODY_PIN, {}}
	want := dd.Outcome{decision = .Allow, publication = .Committed, transaction = CUSTODY_TX,
		state = state, remaining = {.Current}}
	if c.fail_release do want.cleanup, want.publication = .IO, .Recovery_Required
	if !custody_eq(c, "copy.apply", out, want) ||
	   !custody_eq(c, "copy.apply.inspections", c.inspections, 4) ||
	   !custody_eq(c, "copy.created", c.created, [Install_Creation]int{.Control = 1, .Pending = 20, .Candidate = 1, .Member = 8}) {return}
	run := custody_new_run(c)
	defer if run.control >= 0 do custody_close_fd(c, run.control)
	if !custody_reopen(c, &run) {return}
	app := posix.openat(run.fd, slot_leaf(.Current), CUSTODY_DIR)
	if !custody_eq(c, "copy.open_installed", app >= 0, true) {return}
	defer custody_close_fd(c, app)
	id := custody_id(c, app)
	snap := custody_snapshot(state, CUSTODY_TX, request.review)
	snap.receipt_current, snap.slots[.Current] = id, {id, CUSTODY_PIN}
	if !custody_observe(c, &run, snap, false, .None, true) ||
	   !custody_eq(c, "copy.reopened.inspections", c.inspections, 5) {return}
	for node, i in run.slot_nodes[.Current] {
		if !custody_eq(c, fmt.tprintf("copy.independent_inode_%d", i), identity(node.stat) != creation.nodes[i].id, true) ||
		   !custody_eq(c, fmt.tprintf("copy.persisted_stamp_%d", i), node.stamp,
				run.record.inventory[0].stamp if i == 0 else run.record.inventory[0].members[i-1].stamp) {return}
	}
	if !custody_eq(c, "copy.source_still_exact", verify_stage_tree(parent, "Noko.app", inv.tree.id.device,
		&creation, &cleanup), dd.Error.None) {return}
	custody_eq(c, "copy.ready", run.record.inventory[0].ready, CUSTODY_ALL)
	custody_eq(c, "copy.removed", run.record.inventory[0].removed, u16(0))
	if variant == "exact" {
		c.step += 1
		c.drift_inspect = true
		_, out = install_preview(&c.root, w, {verb = .Status})
		custody_eq(c, "inspect.drift", out, dd.Outcome{decision = .Recovery_Required, primary = .Identity,
			publication = .Recovery_Required, state = state, remaining = {.Current}})
		custody_named_id(c, run.fd, slot_leaf(.Current), {})
		custody_named_id(c, run.fd, "drifted", id)
		custody_eq(c, "inspect.no_extra_consume", c.consumes, 1)
		custody_eq(c, "inspect.single_drift_observation", c.inspections, 6)
		custody_eq(c, "inspect.lease_balance", [3]int{c.attempts, c.acquires, c.releases}, [3]int{3, 3, 3})
	}
}

Custody_Metadata_Input :: struct {
	names: string,
	length: int,
	value: byte,
	absent: bool,
}
Custody_Metadata_Read :: struct {
	inputs: [2]Custody_Metadata_Input,
	lists: int,
}

custody_metadata_list :: proc(user: rawptr, _: posix.FD, bytes: []u8) -> int {
	s := (^Custody_Metadata_Read)(user)
	names := s.inputs[min(s.lists / 2, 1)].names
	s.lists += 1
	copy(bytes, names)
	return len(names)
}

custody_metadata_get :: proc(user: rawptr, _: posix.FD, bytes: []u8) -> (int, i32) {
	s := (^Custody_Metadata_Read)(user)
	input := s.inputs[min((s.lists - 1) / 2, 1)]
	if input.absent {return -1, 93}
	for &b in bytes do b = input.value
	return input.length, 0
}

custody_metadata_cases :: proc(c: ^Custody_Case) {
	absent := Custody_Metadata_Input{absent = true}
	small := Custody_Metadata_Input{"com.apple.provenance\x00", 1, 0x33, false}
	large := small
	large.length = 4096
	one := Metadata_Stamp{tag = 2, digest = {
		0xde, 0x4e, 0x49, 0x56, 0x86, 0x21, 0x5d, 0x37, 0x35, 0x10, 0xf0, 0xa3, 0x23, 0xc7, 0xed, 0xa1,
		0xfc, 0x63, 0xdb, 0x01, 0x22, 0x75, 0x5b, 0xe9, 0x21, 0xb1, 0xf6, 0x13, 0x7b, 0xaf, 0x13, 0x25,
	}}
	zero := small
	zero.length = 0
	oversized := large
	oversized.length += 1
	foreign_name := small
	foreign_name.names = "com.apple.quarantine\x00"
	extra := small
	extra.names = "com.apple.provenance\x00com.apple.quarantine\x00"
	changed := small
	changed.value += 1
	disagree := absent
	disagree.absent = false
	for event in ([11]struct{a, b: Custody_Metadata_Input, acl: bool, tag: u8}{
		{absent, absent, true, 1}, {small, small, true, 2}, {large, large, true, 2},
		{oversized, oversized, true, 0}, {zero, zero, true, 0}, {small, small, false, 0},
		{foreign_name, foreign_name, true, 0}, {extra, extra, true, 0}, {disagree, disagree, true, 0},
		{small, changed, true, 0}, {absent, small, true, 0},
	}) {
		c.step += 1
		script := Custody_Metadata_Read{inputs = {event.a, event.b}}
		actual := observe_provenance({&script, custody_metadata_list, custody_metadata_get}, -1, event.acl)
		if !custody_eq(c, "metadata.tag", actual.tag, event.tag) ||
		   !custody_eq(c, "metadata.digest.use", actual.digest != {}, event.tag == 2) {return}
		if event.a == small && event.b == small && event.acl {
			custody_eq(c, "metadata.digest.exact", actual, one)
		}
	}
	for event in ([3]struct{name: string, recorded, live: Custody_Metadata_Input}{
		{"absent_to_present_run", absent, small},
		{"present_to_absent_run", small, absent},
		{"changed_digest", small, changed},
	}) {
		c.step += 1
		before := Custody_Metadata_Read{inputs = {event.recorded, event.recorded}}
		after := Custody_Metadata_Read{inputs = {event.live, event.live}}
		reader := Metadata_Reader{&before, custody_metadata_list, custody_metadata_get}
		saved := observe_provenance(reader, -1, true)
		reader.user = &after
		live := observe_provenance(reader, -1, true)
		if !custody_eq(c, event.name, valid_stamp(saved, true) && valid_stamp(live, true), true) ||
		   !custody_eq(c, "stamp.positive_control", stage_metadata_matches({stamp = saved}, {stamp = saved}), true) ||
		   !custody_eq(c, "stamp.substitution_refused", stage_metadata_matches({stamp = live}, {stamp = saved}), false) {return}
	}
}

custody_case :: proc(t: ^testing.T, name: string, exercise: proc(^Custody_Case)) {
	c := Custody_Case{t = t, name = name}
	defer if !c.failed do fmt.printf("%s/%s observed through step=%d\n", CUSTODY_WITNESS, name, c.step)
	base := posix.getenv("TMPDIR")
	if !custody_eq(&c, "TMPDIR.present", base != nil, true) {return}
	resolved, path: [posix.PATH_MAX]u8
	if !custody_eq(&c, "TMPDIR.realpath", posix.realpath(base, raw_data(resolved[:])) != nil, true) {return}
	template := fmt.bprintf(path[:len(path)-1], "%s/deskproof-custody.XXXXXX", string(cstring(raw_data(resolved[:]))))
	if !custody_eq(&c, "TMPDIR.template_fits", len(template) < len(path)-1, true) {return}
	made := posix.mkdtemp(raw_data(path[:]))
	if !custody_eq(&c, "scratch.created", made != nil, true) {return}
	defer custody_eq(&c, "scratch.removed", os.remove_all(string(made)), nil)
	scratch := posix.open(made, CUSTODY_DIR)
	if !custody_eq(&c, "scratch.open", scratch >= 0, true) {return}
	defer custody_close_fd(&c, scratch)
	source := custody_subdir(&c, scratch, "workspace")
	if source < 0 {return}
	defer custody_close_fd(&c, source)
	store := custody_subdir(&c, scratch, "store")
	if store < 0 {return}
	defer custody_close_fd(&c, store)
	destination := custody_subdir(&c, scratch, "install")
	if destination < 0 {return}
	defer custody_close_fd(&c, destination)
	status: dd.Error
	c.store, status = workspace_open(store, custody_id(&c, store))
	if !custody_eq(&c, "store.open", status, dd.Error.None) {return}
	defer custody_eq(&c, "store.close", workspace_close(&c.store), dd.Error.None)
	c.workspace, status = workspace_open(source, custody_id(&c, source))
	if !custody_eq(&c, "workspace.open", status, dd.Error.None) {return}
	defer custody_eq(&c, "workspace.close", workspace_close(&c.workspace), dd.Error.None)
	if !custody_eq(&c, "store.bind", workspace_bind_stage_metadata(&c.workspace, &c.store), dd.Error.None) {return}
	c.root, status = root_open(destination, custody_id(&c, destination), &c.workspace)
	if !custody_eq(&c, "root.open", status, dd.Error.None) {return}
	defer custody_eq(&c, "root.close", root_close(&c.root), dd.Error.None)
	// lifetime: c owns the callback context until root_close.
	status = installer_bind(&c.root, {user = &c, caller = CUSTODY_CALLER, run = CUSTODY_RUN,
		decide = dd.decide, acquire = custody_acquire, release = custody_release, consume = custody_consume,
		profile_compatible = custody_compatible, cancelled = custody_cancelled, created = custody_created,
		source = custody_source, inspect = custody_inspect})
	if !custody_eq(&c, "installer.bind", status, dd.Error.None) {return}
	initial := custody_new_run(&c)
	if !custody_eq(&c, "init.record", initial.record, Install_Record{state = {root = custody_id(&c, destination)}}) ||
	   !custody_eq(&c, "init.counters", [4]int{c.attempts, c.acquires, c.releases, c.consumes}, [4]int{}) ||
	   !custody_observe(&c, &initial, custody_snapshot(initial.record.state), false) {return}
	custody_named_id(&c, initial.fd, INSTALL_CONTROL, {})
	if c.failed {return}
	exercise(&c)
	custody_eq(&c, "final.lease_held", c.leased, false)
}

@(test)
deskproof_deliverylocal_custody :: proc(t: ^testing.T) {
	custody_case(t, "metadata_run", custody_metadata_cases)
	custody_case(t, "candidate_inventory", custody_candidate)
	custody_case(t, "resume_unlink_run", proc(c: ^Custody_Case) {custody_retirement(c, false)})
	custody_case(t, "missing_top_run", proc(c: ^Custody_Case) {custody_retirement(c, true)})
	custody_case(t, "pending_file_run", proc(c: ^Custody_Case) {custody_publication_cut(c, 0)})
	custody_case(t, "file_sync_run", proc(c: ^Custody_Case) {custody_publication_cut(c, 1)})
	custody_case(t, "pending_write_failure", proc(c: ^Custody_Case) {custody_publication_cut(c, 3)})
	custody_case(t, "rename_run", proc(c: ^Custody_Case) {custody_publication_cut(c, 2)})
	custody_case(t, "substituted_inode_run", proc(c: ^Custody_Case) {custody_substitution(c, "inode")})
	custody_case(t, "wrong_sibling_run", proc(c: ^Custody_Case) {custody_substitution(c, "sibling")})
	custody_case(t, "unlink_completion_save_failure", proc(c: ^Custody_Case) {custody_substitution(c, "completion_save")})
	custody_case(t, "saved_valid_stamp_drift", proc(c: ^Custody_Case) {custody_substitution(c, "saved_stamp")})
	custody_case(t, "substituted_stamp_run", proc(c: ^Custody_Case) {custody_substitution(c, "metadata")})
	custody_case(t, "legacy_run/v1", proc(c: ^Custody_Case) {custody_legacy(c, INSTALL_RECORD_V1, 0, false)})
	custody_case(t, "legacy_run/v2", proc(c: ^Custody_Case) {custody_legacy(c, INSTALL_RECORD_V2, 0, false)})
	custody_case(t, "legacy_drift_run", proc(c: ^Custody_Case) {custody_legacy(c, INSTALL_RECORD_V2, 0, true)})
	custody_case(t, "codec_run/truncated", proc(c: ^Custody_Case) {custody_legacy(c, INSTALL_RECORD_V2, -1, false)})
	custody_case(t, "codec_run/trailing", proc(c: ^Custody_Case) {custody_legacy(c, INSTALL_RECORD_V2, 1, false)})
	custody_case(t, "codec_run/oversized", proc(c: ^Custody_Case) {custody_legacy(c, INSTALL_RECORD_V2, 4097, false)})
	custody_case(t, "record_inode_substitution", custody_record_inode)
	custody_case(t, "swap_reopen", custody_swap)
	custody_case(t, "copy_run", proc(c: ^Custody_Case) {custody_copy(c, "exact")})
	custody_case(t, "filesystem_contention", proc(c: ^Custody_Case) {custody_copy(c, "flock")})
	custody_case(t, "copy_contention", proc(c: ^Custody_Case) {custody_copy(c, "busy")})
	custody_case(t, "save_pending_drift", proc(c: ^Custody_Case) {custody_copy(c, "pending")})
	custody_case(t, "cleanup_uncertainty", proc(c: ^Custody_Case) {custody_copy(c, "cleanup")})
	custody_case(t, "stage_seal_run", proc(c: ^Custody_Case) {custody_copy(c, "stale_store")})
}

custody_stage_controls :: proc(c: ^Custody_Case, parent: posix.FD, fds: ^Custody_FDs, creation: ^Stage_Creation) -> bool {
	device := creation.nodes[0].id.device
	cleanup: dd.Error
	no_evidence: Stage_Creation
	want := dd.Error.None
	for pin in creation.nodes {
		if pin.stamp != (Metadata_Stamp{tag = 1}) do want = .Identity
	}
	if !custody_eq(c, "stage.missing_only_allows_absence",
		verify_stage_tree(parent, "Noko.app", device, &no_evidence, &cleanup), want) {return false}

	// Mismatch each saved node's metadata without changing other record
	// fields. The real tree is rewalked for each comparison.
	for i in ([2]int{0, 8}) {
		c.step += 1
		old := creation^
		actual := creation.nodes[i].stamp
		old.nodes[i].stamp = {tag = 2, digest = {0 = actual.digest[0] ~ 0xff}}
		if old.nodes[i].stamp.digest == {} do old.nodes[i].stamp.digest[1] = 1
		if !custody_eq(c, fmt.tprintf("stage.changed_stamp_%d", i),
			verify_stage_tree(parent, "Noko.app", device, &old, &cleanup), dd.Error.Identity) {return false}
	}
	c.step += 1
	// Move the sibling out of the enumerated tree while preserving the
	// original inode, then put equal bytes at the old leaf.
	leaf := custody_leaves[2]
	if !custody_eq(c, "stage.sibling.stash", posix.renameat(fds[1], leaf, parent, "sibling"), .OK) {return false}
	fresh := fds^
	fresh[2] = -1
	replacement := custody_member(c, parent, nil, &fresh, 2, true)
	if fresh[2] >= 0 do custody_close_fd(c, fresh[2])
	if !custody_eq(c, "stage.sibling.new_inode", replacement.id != creation.nodes[2].id, true) ||
	   !custody_eq(c, "stage.sibling.refused", verify_stage_tree(parent, "Noko.app", device, creation, &cleanup),
		dd.Error.Identity) ||
	   !custody_eq(c, "stage.sibling.unlink_replacement", posix.unlinkat(fds[1], leaf, {}), .OK) ||
	   !custody_eq(c, "stage.sibling.restore", posix.renameat(parent, "sibling", fds[1], leaf), .OK) {return false}
	return custody_eq(c, "stage.sibling.exact_again", verify_stage_tree(parent, "Noko.app", device, creation, &cleanup),
		dd.Error.None) && custody_eq(c, "stage.controls.cleanup", cleanup, dd.Error.None)
}

custody_record_inode :: proc(c: ^Custody_Case) {
	run := custody_new_run(c)
	defer if run.control >= 0 do custody_close_fd(c, run.control)
	next := run.record
	c.step += 1
	if !custody_save(c, &run, &next) {return}
	c.step += 1
	// Preserve the canonical bytes while replacing the self-pinned inode.
	buf: [4096]u8
	n, err := encode_install_record(next, buf[:])
	if !custody_eq(c, "state.substitute.encode", err, dd.Error.None) ||
	   !custody_eq(c, "state.substitute.stash", posix.renameat(run.control, INSTALL_RECORD, run.fd, "saved-state"), .OK) {return}
	fd := posix.openat(run.control, INSTALL_RECORD, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, file_mode(0o600))
	if !custody_eq(c, "state.substitute.create", fd >= 0, true) {return}
	replacement := custody_id(c, fd)
	written := write_install(fd, buf[:n])
	custody_close_fd(c, fd)
	if !custody_eq(c, "state.substitute.different_inode", replacement != next.self_id, true) ||
	   !custody_eq(c, "state.substitute.write", written, true) ||
	   !custody_reopen(c, &run, .Identity) {return}
	_, out := install_preview(&c.root, &c.workspace, {verb = .Status})
	custody_eq(c, "state.substitute.public_refusal", out, dd.Outcome{decision = .Recovery_Required,
		primary = .Identity, state = next.state, publication = .Recovery_Required})
	custody_named_id(c, run.control, INSTALL_RECORD, replacement)
	custody_named_id(c, run.fd, "saved-state", next.self_id)
	custody_eq(c, "state.substitute.no_consume", c.consumes, 0)
	custody_eq(c, "state.substitute.balanced", [3]int{c.attempts, c.acquires, c.releases}, [3]int{1, 1, 1})
}

custody_swap :: proc(c: ^Custody_Case) {
	run := custody_new_run(c)
	defer if run.control >= 0 do custody_close_fd(c, run.control)
	current_fds, previous_fds: Custody_FDs = -1, -1
	defer custody_close_tree(c, &current_fds)
	defer custody_close_tree(c, &previous_fds)
	c.step += 1
	current := custody_tree(c, run.fd, slot_leaf(.Current), &current_fds)
	previous := custody_tree(c, run.fd, slot_leaf(.Previous), &previous_fds)
	if c.failed {return}
	previous.tree.pin = CUSTODY_PREVIOUS_PIN
	state := dd.State{root = c.root.directory.id, sequence = 2, current = current.tree.pin, previous = previous.tree.pin}
	next := Install_Record{state = state, inventory = {0 = current, 1 = previous}, current = current.tree,
		previous = previous.tree, receipt_transaction = {0 = 25}, receipt_review = CUSTODY_REVIEW}
	run.snapshot.slots[.Current], run.snapshot.slots[.Previous] = current.tree, previous.tree
	if !custody_save(c, &run, &next) {return}
	snap := custody_snapshot(state, next.receipt_transaction, next.receipt_review)
	snap.slots[.Current], snap.slots[.Previous] = current.tree, previous.tree
	snap.receipt_current, snap.receipt_previous = current.tree.id, previous.tree.id
	if !custody_observe(c, &run, snap, true) {return}
	c.step += 1
	preview, out := install_preview(&c.root, &c.workspace, {verb = .Rollback, expect = state, bundle = previous.tree.pin})
	if !custody_eq(c, "swap.preview", out, dd.Outcome{decision = .Allow, publication = .Unchanged,
		state = state, remaining = {.Current, .Previous}}) ||
	   !custody_eq(c, "swap.preview.review", preview.review != {}, true) {return}
	next.journal = {transaction = CUSTODY_TX, verb = .Rollback, before = state, old_current = current.tree,
		old_previous = previous.tree, prior_transaction = next.receipt_transaction, prior_review = next.receipt_review,
		review = preview.review}
	snap.journal = next.journal
	if !custody_save(c, &run, &next) || !custody_observe(c, &run, snap, true) {return}
	c.step += 1
	swap := dd.Change{effect = .Swap, source = .Previous, destination = .Current,
		before_source = previous.tree, before_destination = current.tree}
	if !custody_eq(c, "swap.preimage", preview.preview[1], swap) ||
	   !custody_eq(c, "swap.native", move_installed(&run, swap), dd.Error.None) ||
	   !custody_reopen(c, &run) ||
	   !custody_eq(c, "swap.receipt_and_intent_unchanged", run.record, next) {return}
	snap.slots[.Current], snap.slots[.Previous] = previous.tree, current.tree
	if !custody_observe(c, &run, snap, true) {return}
	for slot in ([2]dd.Slot{.Current, .Previous}) {
		inv := previous if slot == .Current else current
		for node, i in run.slot_nodes[slot] {
			pin := Metadata_Pin{inv.tree.id, inv.stamp}
			if i > 0 do pin = {inv.members[i-1].id, inv.members[i-1].stamp}
			if !custody_eq(c, fmt.tprintf("swap.%v.pin_%d", slot, i), metadata_pin(node), pin) {return}
		}
	}
	custody_eq(c, "swap.preview_only_no_consume", c.consumes, 0)
	custody_eq(c, "swap.lease_balance", [3]int{c.attempts, c.acquires, c.releases}, [3]int{1, 1, 1})
}
