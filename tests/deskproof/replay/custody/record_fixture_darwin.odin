#+build darwin
package custody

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
	d.state.blocked = true
	#partial switch out.primary {
	case .Record: return 0, .Record, true
	case .Bounds: return 0, .Bounds, true
	case: return 0, .None, fail(s, "reopen.primary", "Record or Bounds", out.primary)
	}
}
