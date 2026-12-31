#+build darwin
package custody

import "core:fmt"
import "core:sys/posix"
import dd "../../../../odin/desktopdelivery"
import local "../../../../odin/desktopdelivery/local"

@(private)
RECORD_HEADER :: 18
@(private)
RECORD_VERSION :: 13
@(private)
RECORD_CAP :: 4096
@(private)
V3_SIZE :: 3408
@(private)
V2_SIZE :: 2435
@(private)
STATE_RECORD :: ".delivery-control/state"

@(private)
Record_Bytes :: struct {data: [RECORD_CAP + 1]u8, length: int}

@(private)
read_record :: proc(f: ^Fixture, wire: ^Record_Bytes) -> bool {
	wire^ = {}
	fd := root_file(f, STATE_RECORD) or_return
	st: posix.stat_t
	ok := same(f.site, "record.stat", posix.result.OK, posix.fstat(fd, &st))
	if ok && (st.st_size < RECORD_HEADER || st.st_size > RECORD_CAP) {
		ok = fail(f.site, "record.length", "bounded installer record", st.st_size)
	}
	if ok {
		wire.length = int(st.st_size)
		for offset := 0; offset < wire.length; {
			n := posix.pread(fd, raw_data(wire.data[offset:]), uint(wire.length - offset), posix.off_t(offset))
			if n < 0 && posix.errno() == .EINTR do continue
			if n <= 0 {
				ok = fail(f.site, "record.read", wire.length, offset)
				break
			}
			offset += int(n)
		}
	}
	closed := same(f.site, "record.close", posix.result.OK, posix.close(fd))
	if !ok || !closed do return false
	return same(f.site, "record.magic", "NOKO-INSTALL\x00", string(wire.data[:RECORD_VERSION])) && closed
}

// Change the bytes on the existing inode so the production reader reaches the
// codec. The fixture never claims that a mutated image is valid.
@(private)
replace_record :: proc(f: ^Fixture, bytes: []u8) -> bool {
	fd := posix.openat(f.install_fd, STATE_RECORD, {.RDWR, .NOFOLLOW, .NONBLOCK, .CLOEXEC})
	if fd < 0 do return fail(f.site, "record.edit.open", "owned state inode", posix.errno())
	ok := true
	for offset := 0; offset < len(bytes); {
		n := posix.pwrite(fd, raw_data(bytes[offset:]), uint(len(bytes)) - uint(offset), posix.off_t(offset))
		if n < 0 && posix.errno() == .EINTR do continue
		if n <= 0 {
			ok = fail(f.site, "record.edit.write", len(bytes), offset)
			break
		}
		offset += int(n)
	}
	if ok do ok = same(f.site, "record.edit.truncate", posix.result.OK, posix.ftruncate(fd, posix.off_t(len(bytes))))
	if ok do ok = same(f.site, "record.edit.sync", posix.result.OK, posix.fsync(fd))
	return same(f.site, "record.edit.close", posix.result.OK, posix.close(fd)) && ok
}

// Form a legacy test image from a state file the production installer just
// wrote. Use the layout of the existing Darwin installer test vectors.
@(private)
legacy_image :: proc(f: ^Fixture, version: int) -> bool {
	original, old: Record_Bytes
	read_record(f, &original) or_return
	if !same(f.site, "legacy.fixture.length", V3_SIZE, original.length) ||
	   !same(f.site, "legacy.fixture.version", u8(3), original.data[RECORD_VERSION]) {return false}
	checksum :: len(dd.Digest{})
	v2_payload_end :: V2_SIZE - checksum
	end := v2_payload_end
	if version == 2 {
		copy(old.data[:end], original.data[:end])
	} else {
		prior_transaction :: RECORD_HEADER + 16 + 120 + 96 + 128 + 363
		preparing_end :: prior_transaction + 363
		copy(old.data[:prior_transaction], original.data[:prior_transaction])
		end = preparing_end + copy(old.data[preparing_end:], original.data[prior_transaction + 48:v2_payload_end])
	}
	old.data[RECORD_VERSION] = u8(version)
	length := u32(end - RECORD_HEADER)
	for i in 0..<4 do old.data[RECORD_HEADER - 1 - i] = u8(length >> uint(8*i))
	hash := dd.digest_bytes(old.data[:end])
	copy(old.data[end:], hash[:])
	return replace_record(f, old.data[:end + checksum])
}

@(private)
malformed_reopen :: proc(d: ^Driver, codec: string) -> (index: int, result: Result, success: bool) {
	f := &d.fs
	s := f.site
	wire: Record_Bytes
	read_record(f, &wire) or_return
	bad := wire
	switch codec {
	case "truncated": bad.length -= 1
	case "trailing": bad.length += 1
	case "oversized": bad.length = RECORD_CAP + 1
	case: return 0, .None, fail(s, "reopen.codec", "malformed input class", codec)
	}
	consumed := f.consumes
	written := replace_record(f, bad.data[:bad.length])
	out: dd.Outcome
	if written {out = local.apply(&f.root, &f.workspace, {verb = .Status}, nil)}
	restored := replace_record(f, wire.data[:wire.length])
	if !written || !restored do return 0, .None, false
	after: Record_Bytes
	read_record(f, &after) or_return
	if !same(s, "reopen.fixture.restored", wire, after) ||
	   !check_outcome(s, out, out.primary, .Recovery_Required, .Recovery_Required) ||
	   !same(s, "reopen.refusal.consumes", consumed, f.consumes) ||
	   !same(s, "reopen.refusal.remaining", bit_set[dd.Slot]{}, out.remaining) ||
	   !check_lease(f) {return 0, .None, false}
	if !same(s, "reopen.refusal.close", dd.Error.None, local.root_close(&f.root)) {return 0, .None, false}
	d.event.primary, d.event.cleanup = out.primary, out.cleanup
	d.event.codec = .Record
	if codec == "oversized" {
		d.event.bytes = bad.length
		if out.primary == .Bounds do d.event.codec = .NotRead
	}
	d.state.blocked = true
	#partial switch out.primary {
	case .Record: return 0, .Record, true
	case .Bounds: return 0, .Bounds, true
	case: return 0, .None, fail(s, "reopen.primary", "Record or Bounds", out.primary)
	}
}

// Offsets from deliverylocal.wire_payload and wire_metadata. Validate the
// committed image against independent descriptor observations before using
// its model classes.
@(private)
RECORD_CONTROL :: RECORD_HEADER
@(private)
RECORD_STATE :: RECORD_CONTROL + 16
@(private)
RECORD_RECEIPT :: RECORD_STATE + 120
@(private)
RECORD_CURRENT :: RECORD_RECEIPT + 96
@(private)
RECORD_JOURNAL :: RECORD_CURRENT + 128
@(private)
RECORD_INVENTORY :: RECORD_JOURNAL + 363 + 48
@(private)
INVENTORY_SIZE :: 64 + len(MEMBERS) * 56 + 4
@(private)
RECORD_REMOVING :: RECORD_INVENTORY + 3 * INVENTORY_SIZE
@(private)
RECORD_SELF :: V2_SIZE - len(dd.Digest{})
@(private)
RECORD_CONTROL_STAMP :: RECORD_SELF + 16
@(private)
RECORD_SELF_STAMP :: RECORD_CONTROL_STAMP + 33
@(private)
RECORD_TREE_STAMPS :: RECORD_SELF_STAMP + 33

@(private)
record_number :: proc(bytes: []u8) -> (value: u64) {
	// Installation records store each fixed-width integer most significant byte first.
	for byte in bytes do value = (value << 8) | u64(byte)
	return
}

@(private)
record_id :: proc(bytes: []u8) -> dd.Root_ID {
	return {record_number(bytes[:8]), record_number(bytes[8:16])}
}

@(private)
record_stamp :: proc(bytes: []u8) -> (stamp: Disk_Stamp) {
	stamp.tag = bytes[0]
	copy(stamp.digest[:], bytes[1:33])
	return
}

@(private)
record_pin :: proc(bytes: []u8) -> (pin: dd.Bundle_Pin) {
	copy(pin.generation[:], bytes[:16])
	copy(pin.digest[:], bytes[16:48])
	return
}

@(private)
check_record_pin :: proc(s: Site, label: string, bytes: []u8, id_at, stamp_at: int, pin: Disk_Pin) -> bool {
	return same(s, fmt.tprintf("v3.record.%s.id", label), pin.id, record_id(bytes[id_at:])) &&
		same(s, fmt.tprintf("v3.record.%s.stamp", label), pin.stamp, record_stamp(bytes[stamp_at:]))
}

@(private)
committed_record :: proc(d: ^Driver, wire: ^Record_Bytes, inv: Disk_Inventory) -> (ready: u16, ok: bool) {
	s := d.fs.site
	if !same(s, "v3.record.length", V3_SIZE, wire.length) ||
	   !same(s, "v3.record.version", u8(3), wire.data[RECORD_VERSION]) {return 0, false}
	b := wire.data[:wire.length]
	end := len(b) - len(dd.Digest{})
	receipt := dd.ID{0 = 1}
	review_at :: RECORD_RECEIPT + len(dd.ID{})
	recovery_at :: review_at + len(dd.Digest{})
	empty_resolution: [48]u8
	empty_previous: [64]u8
	empty_journal: [RECORD_INVENTORY - RECORD_JOURNAL]u8
	empty_removal: [RECORD_SELF - RECORD_REMOVING]u8
	if !same(s, "v3.record.payloadLength", u64(end - RECORD_HEADER), record_number(b[14:18])) ||
	   !same(s, "v3.record.receipt", string(receipt[:]), string(b[RECORD_RECEIPT:review_at])) ||
	   !same(s, "v3.record.review", string(d.fs.install_review[:]), string(b[review_at:recovery_at])) ||
	   !same(s, "v3.record.recovery", string(empty_resolution[:]), string(b[recovery_at:RECORD_CURRENT])) ||
	   !same(s, "v3.record.previous", string(empty_previous[:]), string(b[RECORD_CURRENT + 64:RECORD_JOURNAL])) ||
	   !same(s, "v3.record.journal", string(empty_journal[:]), string(b[RECORD_JOURNAL:RECORD_INVENTORY])) ||
	   !same(s, "v3.record.removal", string(empty_removal[:]), string(b[RECORD_REMOVING:RECORD_SELF])) {
		return 0, false
	}
	checksum := dd.digest_bytes(b[:end])
	if !same(s, "v3.record.checksum", string(checksum[:]), string(b[end:])) ||
	   !check_record_pin(s, "control", b, RECORD_CONTROL, RECORD_CONTROL_STAMP, inv.control) ||
	   !check_record_pin(s, "state", b, RECORD_SELF, RECORD_SELF_STAMP, inv.state) ||
	   !same(s, "v3.record.root", d.committed.root, record_id(b[RECORD_STATE:])) ||
	   !same(s, "v3.record.sequence", d.committed.sequence, record_number(b[RECORD_STATE + 16:RECORD_STATE + 24])) ||
	   !same(s, "v3.record.state.current", d.committed.current, record_pin(b[RECORD_STATE + 24:])) ||
	   !same(s, "v3.record.state.previous", d.committed.previous, record_pin(b[RECORD_STATE + 72:])) ||
	   !same(s, "v3.record.current.id", inv.root.id, record_id(b[RECORD_CURRENT:])) ||
	   !same(s, "v3.record.current.pin", d.committed.current, record_pin(b[RECORD_CURRENT + 16:])) ||
	   !same(s, "v3.record.removing", u8(0), b[RECORD_REMOVING]) {return 0, false}

	index := -1
	empty_inventory: [INVENTORY_SIZE]u8
	empty_stamps: [33 * (1 + len(MEMBERS))]u8
	for i in 0..<3 {
		at := RECORD_INVENTORY + i * INVENTORY_SIZE
		stamps := RECORD_TREE_STAMPS + i * len(empty_stamps)
		if record_id(b[at:]) == inv.root.id && index < 0 {
			index = i
		} else if !same(s, fmt.tprintf("v3.record.inventory[%d].unused", i),
			string(empty_inventory[:]), string(b[at:at + INVENTORY_SIZE])) ||
		   !same(s, fmt.tprintf("v3.record.inventory[%d].unusedStamps", i),
			string(empty_stamps[:]), string(b[stamps:stamps + len(empty_stamps)])) {
			return 0, false
		}
	}
	if index < 0 do return 0, fail(s, "v3.record.inventory", inv.root.id, "no matching entry")
	at := RECORD_INVENTORY + index * INVENTORY_SIZE
	stamps := RECORD_TREE_STAMPS + index * 33 * (1 + len(MEMBERS))
	if !same(s, "v3.record.inventory.bundle", BUNDLE, record_pin(b[at + 16:])) ||
	   !check_record_pin(s, "root", b, at, stamps, inv.root) {return 0, false}
	catalog := bundle()
	for member, i in inv.members {
		entry := at + 64 + i * 56
		expected := catalog.members[i]
		digest := expected.digest
		if !check_record_pin(s, expected.name, b, entry, stamps + 33 * (i + 1), member) ||
		   !same(s, "v3.record.member.length", expected.length, record_number(b[entry + 16:entry + 24])) {
			return 0, false
		}
		// Directory inventory carries no content digest.
		if expected.kind == .Directory do digest = {}
		if !same(s, "v3.record.member.digest", string(digest[:]), string(b[entry + 24:entry + 56])) {return 0, false}
	}
	masks := at + INVENTORY_SIZE - 4
	return u16(record_number(b[masks:masks + 2])),
		same(s, "v3.record.removed", u64(0), record_number(b[masks + 2:masks + 4]))
}

@(private)
validate_stamp :: proc(d: ^Driver, input: Input) -> (index: int, result: Result, success: bool) {
	s := d.fs.site
	buffer: [1024]u8
	path := scratch_path(s, &buffer) or_return
	f := Fixture{site = s, scratch = -1, workspace_fd = -1, store_fd = -1, install_fd = -1, stage_fd = -1}
	ok := init_fixture(&f, path) && stage_tree(&f) && bind_and_seal(&f)
	if ok {result, ok = probe_record_stamp(&f, input.index, input.first.digest)}
	clean := close_fixture(&f, path)
	return input.index, result, ok && clean
}

@(private)
probe_record_stamp :: proc(f: ^Fixture, tag, digest_class: int) -> (result: Result, ok: bool) {
	s := f.site
	installed := install(f) or_return
	control := disk_pin(s, f.install_fd, ".delivery-control") or_return
	state := disk_pin(s, f.install_fd, STATE_RECORD) or_return
	original: Record_Bytes
	read_record(f, &original) or_return
	if !same(s, "validateStamp.before.length", V3_SIZE, original.length) ||
	   !same(s, "validateStamp.before.version", u8(3), original.data[RECORD_VERSION]) {return .None, false}
	bad := original
	stamp := Disk_Stamp{tag = u8(tag)}
	if digest_class == 1 {
		stamp.digest = control.stamp.digest
		if stamp.digest == {} {
			// A nonzero digest is a valid codec field even on an absent host.
			// The public reread must still reject the live pin mismatch.
			stamp.digest = dd.digest_bytes({0x31})
		}
	}
	bad.data[RECORD_CONTROL_STAMP] = stamp.tag
	copy(bad.data[RECORD_CONTROL_STAMP + 1:], stamp.digest[:])
	end := bad.length - len(dd.Digest{})
	hash := dd.digest_bytes(bad.data[:end])
	copy(bad.data[end:], hash[:])
	replace_record(f, bad.data[:bad.length]) or_return
	spent := f.consumes
	out := local.apply(&f.root, &f.workspace, {verb = .Status}, nil)
	after: Record_Bytes
	read_record(f, &after) or_return
	live_control := disk_pin(s, f.install_fd, ".delivery-control") or_return
	live_state := disk_pin(s, f.install_fd, STATE_RECORD) or_return
	if !same(s, "validateStamp.refusal.bytes", bad, after) ||
	   !same(s, "validateStamp.refusal.control", control, live_control) ||
	   !same(s, "validateStamp.refusal.state", state, live_state) ||
	   !same(s, "validateStamp.consumes", spent, f.consumes) || !check_lease(f) {return .None, false}
	#partial switch out.primary {
	case .Record:
		return .Record, check_outcome(s, out, .Record, .Recovery_Required, .Recovery_Required, "validateStamp.codec")
	case .Identity:
		return .Valid, check_outcome(s, out, .Identity, .Recovery_Required, .Recovery_Required, "validateStamp.live") &&
			same(s, "validateStamp.liveMismatch", true, stamp != live_control.stamp)
	case .None:
		return .Valid, check_outcome(s, out, .None, .Allow, .Committed, "validateStamp.live") &&
			same(s, "validateStamp.committed", installed, out.state) &&
			same(s, "validateStamp.liveMatch", live_control.stamp, stamp)
	case:
		return .None, fail(s, "validateStamp.primary", "Record, Identity or None", out.primary)
	}
}
