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
INSTALL_RECORD_MAGIC :: "NOKO-INSTALL\x00\x02"
@(private)
INSTALL_RECORD_V1 :: "NOKO-INSTALL\x00\x01"
@(private)
INSTALL_RECORD_CAP :: 4096

@(private)
Install_Member :: struct {
	id: dd.Root_ID,
	length: u64,
	digest: dd.Digest,
}

@(private)
Install_Inventory :: struct {
	tree: dd.Tree,
	members: [dd.BUNDLE_MEMBER_COUNT]Install_Member,
	// A created member is recorded before bytes are written. Ready members
	// must still match their original size, mode and hash during retirement.
	ready: u16,
	removed: u16,
}

@(private)
Install_Record :: struct {
	control_id: dd.Root_ID,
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
record_digest :: proc(data: []u8) -> dd.Digest {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	out: dd.Digest
	sha2.final(&ctx, out[:])
	return out
}

@(private)
encode_install_record :: proc(value: Install_Record, bytes: []u8) -> (int, dd.Error) {
	header :: len(INSTALL_RECORD_MAGIC) + 4
	if len(bytes) < header + len(dd.Digest{}) do return 0, .Bounds
	r := value
	copy(bytes, INSTALL_RECORD_MAGIC)
	w := Record_Wire{data = bytes[header:len(bytes)-len(dd.Digest{})], ok = true}
	wire_payload(&w, &r)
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
	if magic != INSTALL_RECORD_MAGIC && magic != INSTALL_RECORD_V1 do return {}, .Record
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
	if !w.ok || w.offset != len(w.data) || !valid_install_record(&r) do return {}, .Record
	return r, .None
}

@(private)
valid_install_record :: proc(r: ^Install_Record) -> bool {
	if r.control_id.inode == 0 || r.control_id.device != r.state.root.device || r.state.root.inode == 0 ||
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
		   ((inv.ready | inv.removed) & ~INSTALL_ALL_MEMBERS) != 0 {
			return false
		}
		for other in r.inventory[:i] {
			if other.tree.id == inv.tree.id do return false
		}
		for member, k in inv.members {
			if member.length > member_limit(k) || (member.id == {} && (inv.ready & member_bit(k)) != 0) ||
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
	if run.control < 0 {
		_, found, err := named_install(run.fd, INSTALL_CONTROL)
		return err == .None && !found
	}
	st, ok := verify_install_node(run.fd, INSTALL_CONTROL, run.control, DIR_MODE | 0o700, run.root.directory.id.device)
	return ok && identity(st) == run.record.control_id
}

@(private)
install_record_current :: proc(run: ^Install_Run) -> bool {
	return control_current(run) && (run.control < 0 ||
		(named_id(run.control, INSTALL_RECORD, run.record_id) && named_id(run.control, INSTALL_PENDING, {})))
}

@(private)
load_install_record :: proc(run: ^Install_Run) -> dd.Error {
	_, found, err := named_install(run.fd, INSTALL_CONTROL)
	if err != .None || !found do return err
	fd, st, why := open_install_node(run.fd, INSTALL_CONTROL, DIR_MODE | 0o700, run.root.directory.id.device)
	if why != .None do return why
	run.control = fd
	run.record.control_id = identity(st)
	// An unfinished, unowned or malformed metadata publication fences this
	// installation. It must never confer authority to erase an object.
	leaves := [1]cstring{INSTALL_RECORD}
	listing, status := list_install(fd, leaves[:])
	if status != .None || listing != 1 do return .Recovery_Required
	record, rst, e := open_install_node(fd, INSTALL_RECORD, FILE_MODE | 0o600, run.root.directory.id.device)
	if e != .None do return e
	bytes: [INSTALL_RECORD_CAP]u8
	decoded: Install_Record
	if rst.st_size <= 0 || rst.st_size > len(bytes) {
		e = .Bounds
	} else {
		n := int(rst.st_size)
		if !read_install(record, bytes[:n], 0) {
			e = .IO
		} else {
			decoded, e = decode_install_record(bytes[:n])
		}
		last, current := verify_install_node(fd, INSTALL_RECORD, record, FILE_MODE | 0o600, run.root.directory.id.device)
		if !current || !stable(rst, last) do e = .Identity
	}
	if posix.close(record) != .OK do return .IO
	if e != .None do return e
	if run.record.control_id != decoded.control_id || run.record.state.root != decoded.state.root do return .Identity
	run.record = decoded
	run.record_id = identity(rst)
	return .None
}

@(private)
save_next :: proc(run: ^Install_Run, proposed: Install_Record) -> dd.Error {
	next := proposed
	if !install_roots(run) || !control_current(run) do return .Identity
	if run.control < 0 {
		run.attempted = true
		if posix.mkdirat(run.fd, INSTALL_CONTROL, file_mode(0o700)) != .OK do return .IO
		fd, st, err := open_install_node(run.fd, INSTALL_CONTROL, DIR_MODE | 0o700, run.root.directory.id.device)
		if err != .None do return err
		run.control = fd
		run.record.control_id = identity(st)
		next.control_id = identity(st)
		if !install_sync(run.fd) do return .IO
	}
	if !valid_install_record(&next) do return .Record
	bytes: [INSTALL_RECORD_CAP]u8
	n, err := encode_install_record(next, bytes[:])
	if err != .None do return err
	run.attempted = true
	fd := posix.openat(run.control, INSTALL_PENDING, {.RDWR, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, file_mode(0o600))
	if fd < 0 do return .IO
	device := run.root.directory.id.device
	st, secure := verify_install_node(run.control, INSTALL_PENDING, fd, FILE_MODE | 0o600, device)
	ok := secure && write_install(fd, bytes[:n]) && install_sync(fd)
	written, still_named := verify_install_node(run.control, INSTALL_PENDING, fd, FILE_MODE | 0o600, device)
	ok = ok && still_named && identity(st) == identity(written) && written.st_size == posix.off_t(n)
	if posix.close(fd) != .OK || !ok do return .IO
	if !control_current(run) || !named_id(run.control, INSTALL_PENDING, identity(written)) ||
	   !named_id(run.control, INSTALL_RECORD, run.record_id) {
		return .Identity
	}
	if run.record_id == {} {
		if !renameexcl.rename(run.control, INSTALL_PENDING, run.control, INSTALL_RECORD) do return .IO
	} else {
		// Replacing only the already pinned private metadata file is atomic.
		// Bundle names never use this primitive.
		if posix.renameat(run.control, INSTALL_PENDING, run.control, INSTALL_RECORD) != .OK do return .IO
	}
	if !install_sync(run.control) || !control_current(run) ||
	   !named_id(run.control, INSTALL_RECORD, identity(written)) {
		return .IO
	}
	run.record = next
	run.record_id = identity(written)
	return .None
}
