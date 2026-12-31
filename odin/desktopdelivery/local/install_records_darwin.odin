#+build darwin
package deliverylocal

import "core:crypto/sha2"
import "core:sys/posix"
import dd ".."
import "../../renameexcl"

@(private)
INSTALL_CONTROL :: ".delivery-control"
@(private)
INSTALL_RECORD :: "state"
@(private)
INSTALL_PENDING :: ".pending"
@(private)
INSTALL_RECORD_MAGIC :: "NOKO-INSTALL\x00\x03"
@(private)
INSTALL_RECORD_V2 :: "NOKO-INSTALL\x00\x02"
@(private)
INSTALL_RECORD_V1 :: "NOKO-INSTALL\x00\x01"
@(private)
INSTALL_RECORD_CAP :: 4096

@(private)
Install_Member :: struct {
	id: dd.Root_ID,
	stamp: Metadata_Stamp,
	length: u64,
	digest: dd.Digest,
}

@(private)
Install_Inventory :: struct {
	tree: dd.Tree,
	stamp: Metadata_Stamp,
	members: [dd.BUNDLE_MEMBER_COUNT]Install_Member,
	// A created member is recorded before bytes are written. Ready members
	// must still match their original size, mode and hash during retirement.
	ready: u16,
	removed: u16,
}

@(private)
Install_Record :: struct {
	control_id, self_id: dd.Root_ID,
	control_stamp, self_stamp: Metadata_Stamp,
	state: dd.State,
	receipt_transaction: dd.ID,
	receipt_review: dd.Digest,
	recovered_transaction: dd.ID,
	recovered_review: dd.Digest,
	current, previous: dd.Tree,
	journal: dd.Journal,
	inventory: [3]Install_Inventory,
	// 1..member count is an authorized unlink; member count + 1 is rmdir
	// of the enclosing slot. Zero means there is no outstanding unlink.
	removing: u8,
	remove_slot: dd.Slot,
	remove_tree: dd.Tree,
}

@(private)
Record_Wire :: struct {
	data: []u8,
	offset: int,
	reading: bool,
	ok: bool,
}

@(private)
wire_bytes :: proc(w: ^Record_Wire, data: []u8) {
	if !w.ok || len(data) > len(w.data) - w.offset {
		w.ok = false
		return
	}
	part := w.data[w.offset:][:len(data)]
	if w.reading {copy(data, part)} else {copy(part, data)}
	w.offset += len(data)
}

@(private)
wire_int :: proc(w: ^Record_Wire, item: ^$T) {
	bytes: [size_of(T)]u8
	if !w.reading {
		for i in 0..<len(bytes) do bytes[len(bytes)-1-i] = u8(item^ >> uint(8*i))
	}
	wire_bytes(w, bytes[:])
	if w.reading {
		item^ = 0
		for b in bytes do item^ = (item^ << 8) | T(b)
	}
}

@(private)
wire_id :: proc(w: ^Record_Wire, id: ^dd.Root_ID) {
	wire_int(w, &id.device)
	wire_int(w, &id.inode)
}

@(private)
wire_pin :: proc(w: ^Record_Wire, p: ^dd.Bundle_Pin) {
	wire_bytes(w, p.generation[:])
	wire_bytes(w, p.digest[:])
}

@(private)
wire_tree :: proc(w: ^Record_Wire, t: ^dd.Tree) {
	wire_id(w, &t.id)
	wire_pin(w, &t.pin)
}

@(private)
wire_state :: proc(w: ^Record_Wire, s: ^dd.State) {
	wire_id(w, &s.root)
	wire_int(w, &s.sequence)
	wire_pin(w, &s.current)
	wire_pin(w, &s.previous)
}

@(private)
wire_journal :: proc(w: ^Record_Wire, j: ^dd.Journal) {
	wire_bytes(w, j.transaction[:])
	verb := u8(j.verb)
	wire_int(w, &verb)
	wire_state(w, &j.before)
	wire_tree(w, &j.old_current)
	wire_tree(w, &j.old_previous)
	wire_tree(w, &j.candidate)
	wire_bytes(w, j.review[:])
	flags := transmute(u8)j.cleanup_started
	wire_int(w, &flags)
	compatible := u8(j.profile_compatible)
	wire_int(w, &compatible)
	if verb > u8(dd.Verb.Recover) || (flags & ~u8(0x3e)) != 0 || compatible > 1 {
		w.ok = false
	} else if w.reading {
		j.verb = dd.Verb(verb)
		j.cleanup_started = transmute(bit_set[dd.Slot])flags
		j.profile_compatible = compatible == 1
	}
}

@(private)
wire_payload :: proc(w: ^Record_Wire, r: ^Install_Record, legacy := false) {
	wire_id(w, &r.control_id)
	wire_state(w, &r.state)
	wire_bytes(w, r.receipt_transaction[:])
	wire_bytes(w, r.receipt_review[:])
	wire_bytes(w, r.recovered_transaction[:])
	wire_bytes(w, r.recovered_review[:])
	wire_tree(w, &r.current)
	wire_tree(w, &r.previous)
	wire_journal(w, &r.journal)
	if legacy {
		preparing: dd.Journal
		wire_journal(w, &preparing)
		// A copy-first intent has no production review and cannot authorize recovery.
		if preparing != {} || r.journal != {} do w.ok = false
	} else {
		wire_bytes(w, r.journal.prior_transaction[:])
		wire_bytes(w, r.journal.prior_review[:])
	}
	for &inv in r.inventory {
		wire_tree(w, &inv.tree)
		for &m in inv.members {
			wire_id(w, &m.id)
			wire_int(w, &m.length)
			wire_bytes(w, m.digest[:])
		}
		wire_int(w, &inv.ready)
		wire_int(w, &inv.removed)
	}
	wire_int(w, &r.removing)
	wire_tree(w, &r.remove_tree)
	slot := u8(r.remove_slot)
	wire_int(w, &slot)
	if slot > u8(dd.Slot.Retired_Previous) {
		w.ok = false
	} else if w.reading {
		r.remove_slot = dd.Slot(slot)
	}
}

@(private)
wire_stamp :: proc(w: ^Record_Wire, stamp: ^Metadata_Stamp) {
	wire_int(w, &stamp.tag)
	wire_bytes(w, stamp.digest[:])
}

@(private)
wire_metadata :: proc(w: ^Record_Wire, r: ^Install_Record) {
	wire_id(w, &r.self_id)
	wire_stamp(w, &r.control_stamp)
	wire_stamp(w, &r.self_stamp)
	for &inv in r.inventory {
		wire_stamp(w, &inv.stamp)
		for &member in inv.members do wire_stamp(w, &member.stamp)
	}
}

@(private)
legacy_absence :: proc(r: ^Install_Record) {
	r.control_stamp = METADATA_ABSENT
	r.self_stamp = METADATA_ABSENT
	for &inv in r.inventory {
		if inv.tree.id != {} do inv.stamp = METADATA_ABSENT
		for &member in inv.members {
			if member.id != {} do member.stamp = METADATA_ABSENT
		}
	}
}

@(private)
record_digest :: proc(data: []u8) -> dd.Digest {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	out: dd.Digest
	sha2.final(&ctx, out[:])
	return out
}

@(private)
encode_install_record :: proc(value: Install_Record, bytes: []u8, magic := INSTALL_RECORD_MAGIC) -> (int, dd.Error) {
	header :: len(INSTALL_RECORD_MAGIC) + 4
	if len(bytes) < header + len(dd.Digest{}) do return 0, .Bounds
	r := value
	copy(bytes, magic)
	w := Record_Wire{data = bytes[header:len(bytes)-len(dd.Digest{})], ok = true}
	wire_payload(&w, &r, magic == INSTALL_RECORD_V1)
	if magic == INSTALL_RECORD_MAGIC do wire_metadata(&w, &r)
	if !w.ok do return 0, .Bounds
	size := u32(w.offset)
	h := Record_Wire{data = bytes[len(INSTALL_RECORD_MAGIC):header], ok = true}
	wire_int(&h, &size)
	end := header + w.offset
	digest := record_digest(bytes[:end])
	copy(bytes[end:], digest[:])
	return end + len(digest), .None
}

@(private)
decode_install_record :: proc(bytes: []u8) -> (Install_Record, dd.Error) {
	header :: len(INSTALL_RECORD_MAGIC) + 4
	digest_size :: len(dd.Digest{})
	if len(bytes) < header + digest_size || len(bytes) > INSTALL_RECORD_CAP do return {}, .Record
	magic := string(bytes[:len(INSTALL_RECORD_MAGIC)])
	if magic != INSTALL_RECORD_MAGIC && magic != INSTALL_RECORD_V2 && magic != INSTALL_RECORD_V1 do return {}, .Record
	end := len(bytes) - digest_size
	expected := record_digest(bytes[:end])
	if string(expected[:]) != string(bytes[end:]) do return {}, .Record
	h := Record_Wire{data = bytes[len(INSTALL_RECORD_MAGIC):header], reading = true, ok = true}
	size: u32
	wire_int(&h, &size)
	if !h.ok || size != u32(end - header) do return {}, .Record
	r: Install_Record
	w := Record_Wire{data = bytes[header:end], reading = true, ok = true}
	wire_payload(&w, &r, magic == INSTALL_RECORD_V1)
	if magic == INSTALL_RECORD_MAGIC {
		wire_metadata(&w, &r)
		if !valid_record_self(&r) do return {}, .Record
	} else {
		legacy_absence(&r)
	}
	if !w.ok || w.offset != len(w.data) || !valid_install_record(&r, false) do return {}, .Record
	canonical: [INSTALL_RECORD_CAP]u8
	n, err := encode_install_record(r, canonical[:], magic)
	if err != .None || n != len(bytes) || string(canonical[:n]) != string(bytes) do return {}, .Record
	return r, .None
}

@(private)
valid_record_self :: proc(r: ^Install_Record) -> bool {
	return r.self_id.inode != 0 && r.self_id.device == r.state.root.device &&
		r.self_id != r.control_id && r.self_id != r.state.root && valid_stamp(r.self_stamp, true)
}

@(private)
valid_install_record :: proc(r: ^Install_Record, first: bool) -> bool {
	if (!first && (r.control_id.inode == 0 || r.control_id.device != r.state.root.device)) ||
	   (first && r.control_id != {}) || !valid_stamp(r.control_stamp, !first) || r.state.root.inode == 0 ||
	   r.state.current != r.current.pin || r.state.previous != r.previous.pin ||
	   (r.state.sequence == 0) != (r.receipt_transaction == {}) ||
	   (r.receipt_review == {}) != (r.receipt_transaction == {}) ||
	   (r.recovered_review == {}) != (r.recovered_transaction == {}) ||
	   r.removing > dd.BUNDLE_MEMBER_COUNT + 1 || (r.removing == 0) != (r.remove_slot == .None) ||
	   (r.removing == 0) != (r.remove_tree == {}) {
		return false
	}
	j := &r.journal
	if j^ != {} {
		if j.transaction == {} || j.review == {} || j.before.root != r.state.root ||
		   j.before.current != j.old_current.pin || j.before.previous != j.old_previous.pin ||
		   (j.verb != .Install && j.verb != .Rollback && j.verb != .Uninstall) ||
		   (j.verb != .Install && j.candidate != {}) || j.before.sequence == max(u64) {
			return false
		}
		if r.state.sequence == j.before.sequence {
			if j.prior_transaction != r.receipt_transaction || j.prior_review != r.receipt_review ||
			   j.old_current != r.current || j.old_previous != r.previous {
				return false
			}
		} else if r.state.sequence != j.before.sequence + 1 || r.receipt_transaction != j.transaction ||
		          r.receipt_review != j.review {
			return false
		}
		if j.verb == .Install && (j.candidate.pin.generation == {} || j.candidate.pin.digest == {}) do return false
		if j.candidate.id != {} && find_inventory(r, j.candidate) == nil do return false
	}
	for &inv, i in r.inventory {
		if inv.tree == {} {
			if inv != {} do return false
			continue
		}
		if inv.tree.id.device != r.state.root.device || inv.tree.id.inode == 0 ||
		   inv.tree.pin.generation == {} || inv.tree.pin.digest == {} ||
		   ((inv.ready | inv.removed) & ~INSTALL_ALL_MEMBERS) != 0 || !valid_stamp(inv.stamp, true) {
			return false
		}
		for other in r.inventory[:i] {
			if other.tree.id == inv.tree.id do return false
		}
		for member, k in inv.members {
			if !valid_stamp(member.stamp, member.id != {}) || member.length > member_limit(k) || (member.id == {} && (inv.ready & member_bit(k)) != 0) ||
			   (member.id != {} && (member.id.device != r.state.root.device || member.id.inode == 0)) {
				return false
			}
		}
	}
	for tree in ([4]dd.Tree{r.current, r.previous, r.journal.old_current, r.journal.old_previous}) {
		if tree != {} && (tree.id == {} || find_inventory(r, tree) == nil) do return false
	}
	if r.remove_tree != {} && find_inventory(r, r.remove_tree) == nil do return false
	return true
}

@(private)
control_current :: proc(run: ^Install_Run) -> bool {
	if run.control < 0 do return install_missing(run.fd, INSTALL_CONTROL)
	node, ok := verify_install_node(run.fd, INSTALL_CONTROL, run.control, DIR_MODE | 0o700, run.root.directory.id.device)
	return ok && identity(node.stat) == run.record.control_id && node.stamp == run.record.control_stamp
}

@(private)
control_listing :: proc(run: ^Install_Run, pending: bool, has_state: bool) -> bool {
	leaves := [2]cstring{INSTALL_RECORD, INSTALL_PENDING}
	mask, err := list_install(run.control, leaves[:], &run.cleanup_error)
	return err == .None && mask == u16(has_state) | (u16(pending) << 1)
}

@(private)
install_record_current :: proc(run: ^Install_Run) -> bool {
	if run.control < 0 do return control_current(run)
	device := run.root.directory.id.device
	before, pinned := verify_install_node(run.fd, INSTALL_CONTROL, run.control, DIR_MODE | 0o700, device)
	if !pinned || metadata_pin(before) != (Metadata_Pin{run.record.control_id, run.record.control_stamp}) ||
	   !control_listing(run, false, run.record_node != {}) || !install_missing(run.control, INSTALL_PENDING) ||
	   !old_state_current(run) {
		return false
	}
	after, named := verify_install_node(run.fd, INSTALL_CONTROL, run.control, DIR_MODE | 0o700, device)
	return named && same_node(before, after)
}

@(private)
record_bytes :: proc(parent: posix.FD, name: cstring, fd: posix.FD, node: Install_Node, bytes: []u8) -> (int, dd.Error) {
	size := node.stat.st_size
	if size <= 0 || size > posix.off_t(len(bytes)) do return 0, .Bounds
	ok := read_install(fd, bytes[:int(size)], 0)
	last, named := verify_install_node(parent, name, fd, FILE_MODE | 0o600, identity(node.stat).device)
	if !named || !same_node(node, last) do return 0, .Identity
	return int(size), .None if ok else .IO
}

@(private)
load_install_record :: proc(run: ^Install_Run) -> dd.Error {
	_, found, err := named_install(run.fd, INSTALL_CONTROL)
	if err != .None || !found do return err
	device := run.root.directory.id.device
	fd, control, why := open_install_node(run.fd, INSTALL_CONTROL, DIR_MODE | 0o700, device, &run.cleanup_error)
	if why != .None do return why
	run.control = fd
	// A lone control directory or stray pending file conveys no authority.
	if !control_listing(run, false, true) || !install_missing(fd, INSTALL_PENDING) do return .Recovery_Required
	record, node, e := open_install_node(fd, INSTALL_RECORD, FILE_MODE | 0o600, device, &run.cleanup_error)
	if e != .None do return e
	bytes: [INSTALL_RECORD_CAP]u8
	n, read_error := record_bytes(fd, INSTALL_RECORD, record, node, bytes[:])
	decoded: Install_Record
	e = read_error
	if e == .None do decoded, e = decode_install_record(bytes[:n])
	last, current := verify_install_node(fd, INSTALL_RECORD, record, FILE_MODE | 0o600, device)
	if !current || !same_node(node, last) do e = .Identity
	e = close_install(run, record, e)
	if e != .None do return e
	final_control, control_named := verify_install_node(run.fd, INSTALL_CONTROL, fd, DIR_MODE | 0o700, device)
	if !control_named || !same_node(control, final_control) ||
	   decoded.control_id != identity(control.stat) || decoded.control_stamp != control.stamp ||
	   decoded.state.root != run.record.state.root || decoded.self_stamp != node.stamp ||
	   (decoded.self_id != {} && decoded.self_id != identity(node.stat)) ||
	   !control_listing(run, false, true) || !install_missing(fd, INSTALL_PENDING) {
		return .Identity
	}
	decoded.self_id = identity(node.stat)
	run.record = decoded
	run.record_node = node
	run.record_hash = record_digest(bytes[:n])
	return .None
}

@(private)
check_record_file :: proc(run: ^Install_Run, name: cstring, pin: Install_Node, hash: dd.Digest, renamed := false) -> (Install_Node, dd.Error) {
	fd, node, err := open_install_node(run.control, name, FILE_MODE | 0o600, run.root.directory.id.device, &run.cleanup_error)
	if err != .None do return {}, err
	matches := renamed_node_matches(pin, node) if renamed else same_node(pin, node)
	if !matches {
		err = .Identity
	} else {
		bytes: [INSTALL_RECORD_CAP]u8
		n, why := record_bytes(run.control, name, fd, node, bytes[:])
		err = why
		if err == .None && record_digest(bytes[:n]) != hash do err = .Identity
	}
	err = close_install(run, fd, err)
	return node, err
}

@(private)
old_state_current :: proc(run: ^Install_Run) -> bool {
	if run.record_node == {} do return install_missing(run.control, INSTALL_RECORD)
	_, err := check_record_file(run, INSTALL_RECORD, run.record_node, run.record_hash)
	return err == .None
}

@(private)
write_pending :: proc(run: ^Install_Run, fd: posix.FD, initial: Install_Node, bytes: []u8) -> (Install_Node, dd.Error) {
	if !control_current(run) || !old_state_current(run) do return {}, .Identity
	device := identity(initial.stat).device
	before, named := verify_install_node(run.control, INSTALL_PENDING, fd, FILE_MODE | 0o600, device)
	if !named || !same_node(initial, before) do return {}, .Identity
	if !write_install(fd, bytes) do return {}, .IO
	written, ok := verify_install_node(run.control, INSTALL_PENDING, fd, FILE_MODE | 0o600, device)
	if !ok || !node_changed_as_expected(before, written, false, true) ||
	   written.stat.st_size != posix.off_t(len(bytes)) {
		return {}, .Identity
	}
	if !install_sync(fd) do return {}, .IO
	actual: [INSTALL_RECORD_CAP]u8
	n, err := record_bytes(run.control, INSTALL_PENDING, fd, written, actual[:])
	if err != .None do return {}, err
	if n != len(bytes) || string(bytes) != string(actual[:n]) do return {}, .Identity
	return written, .None
}

@(private)
Save_Scope :: [dd.Slot]Inventory_Nodes

// A save can announce a newly created candidate/member or record a completed
// unlink. Pin the proposed surviving tree shapes across pending publication.
@(private)
pin_save_scope :: proc(run: ^Install_Run, next: ^Install_Record, scope: ^Save_Scope) -> bool {
	for slot in dd.Slot {
		if slot == .None do continue
		tree := run.snapshot.slots[slot]
		if slot == .Candidate && tree == {} && run.snapshot.journal.candidate.id == {} &&
		   next.journal.candidate.id != {} {
			tree = next.journal.candidate
		}
		if tree == {} {
			if !install_missing(run.fd, slot_leaf(slot)) do return false
			continue
		}
		if run.record.remove_slot == slot && run.record.removing == dd.BUNDLE_MEMBER_COUNT + 1 &&
		   recorded_removal_tree(run, slot) == tree && install_missing(run.fd, slot_leaf(slot)) {
			continue
		}
		inv := inventory_by_id(next, tree.id)
		if inv == nil || inv.tree != tree || verify_inventory(run, slot, inv, &scope[slot], false) != .None {
			return false
		}
	}
	return true
}

@(private)
save_scope_current :: proc(run: ^Install_Run, next: ^Install_Record, before: ^Save_Scope) -> bool {
	current: Save_Scope
	if !install_roots(run) || !pin_save_scope(run, next, &current) do return false
	for slot in dd.Slot {
		for node, i in current[slot] {
			if !same_node(node, before[slot][i]) do return false
		}
	}
	return true
}

@(private)
save_next :: proc(run: ^Install_Run, proposed: Install_Record, copying: ^Copy_Custody = nil) -> dd.Error {
	next := proposed
	if !install_roots(run) || !install_record_current(run) do return .Identity
	if !valid_install_record(&next, run.control < 0) do return .Record
	scope: Save_Scope
	if !pin_save_scope(run, &next, &scope) do return .Identity
	device := run.root.directory.id.device
	run.attempted = true
	if run.control < 0 {
		fd, control, err := fresh_directory(run.fd, INSTALL_CONTROL, device, &run.cleanup_error)
		if err != .None do return err
		run.control = fd
		run.record.control_id = identity(control.stat)
		run.record.control_stamp = control.stamp
		if !created_current(run, .Control, run.fd, INSTALL_CONTROL, fd, control) do return .Identity
		next.control_id, next.control_stamp = run.record.control_id, control.stamp
		if !install_sync(run.fd) do return .IO
		if !install_record_current(run) do return .Identity
	}
	fd, initial, err := fresh_file(run.control, INSTALL_PENDING, device, &run.cleanup_error)
	if err != .None do return err
	if !created_current(run, .Pending, run.control, INSTALL_PENDING, fd, initial) ||
	   !save_scope_current(run, &next, &scope) || (copying != nil && !copy_source_current(copying)) {
		return close_install(run, fd, .Identity)
	}
	next.self_id, next.self_stamp = identity(initial.stat), initial.stamp
	if !valid_record_self(&next) do return close_install(run, fd, .Record)
	bytes: [INSTALL_RECORD_CAP]u8
	n, encoded := encode_install_record(next, bytes[:])
	if encoded != .None do return close_install(run, fd, encoded)
	written, write_error := write_pending(run, fd, initial, bytes[:n])
	err = close_install(run, fd, write_error)
	if err != .None do return err
	hash := record_digest(bytes[:n])
	if !save_scope_current(run, &next, &scope) || (copying != nil && !copy_source_current(copying)) ||
	   !control_current(run) || !control_listing(run, true, run.record_node != {}) || !old_state_current(run) {
		return .Identity
	}
	if _, checked := check_record_file(run, INSTALL_PENDING, written, hash); checked != .None do return checked
	if run.record_node == {} {
		if !renameexcl.rename(run.control, INSTALL_PENDING, run.control, INSTALL_RECORD) do return .IO
	} else {
		// Only the already pinned state file may be atomically replaced.
		if posix.renameat(run.control, INSTALL_PENDING, run.control, INSTALL_RECORD) != .OK do return .IO
	}
	published, publish_error := check_record_file(run, INSTALL_RECORD, written, hash, true)
	if publish_error != .None do return publish_error
	if !install_missing(run.control, INSTALL_PENDING) || !control_current(run) do return .Identity
	if !install_sync(run.control) do return .IO
	if _, checked := check_record_file(run, INSTALL_RECORD, published, hash); checked != .None do return checked
	if !save_scope_current(run, &next, &scope) || (copying != nil && !copy_source_current(copying)) ||
	   !control_current(run) || !control_listing(run, false, true) || !install_missing(run.control, INSTALL_PENDING) {
		return .Identity
	}
	run.record = next
	run.record_node = published
	run.record_hash = hash
	return .None
}
