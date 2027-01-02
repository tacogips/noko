#+test
#+build darwin
package deliverylocal

import "core:sys/posix"
import "core:testing"
import dd ".."

@(private)
Metadata_Sample :: struct {
	names: string,
	value_size: int,
	fill: u8,
	get_errno: i32,
	list_fail, list_race, get_short, size_race: bool,
}

@(private)
Metadata_Script :: struct {
	first, second: Metadata_Sample,
	lists, size_reads: int,
}

@(private)
script_list :: proc(user: rawptr, _: posix.FD, bytes: []u8) -> int {
	s := (^Metadata_Script)(user)
	sample := s.first if s.lists < 2 else s.second
	s.lists += 1
	if sample.list_fail do return -1
	if bytes != nil && sample.list_race do return len(sample.names) + 1
	copy(bytes, sample.names)
	return len(sample.names)
}

@(private)
script_get :: proc(user: rawptr, _: posix.FD, bytes: []u8) -> (int, i32) {
	s := (^Metadata_Script)(user)
	sample := s.first if s.lists <= 2 else s.second
	if sample.get_errno != 0 do return -1, sample.get_errno
	if bytes == nil {
		s.size_reads += 1
		return sample.value_size + int(sample.size_race && s.size_reads == 2), 0
	}
	for &byte in bytes do byte = sample.fill
	return sample.value_size - int(sample.get_short), 0
}

@(private)
script_stamp :: proc(a, b: Metadata_Sample, acl_absent := true) -> Metadata_Stamp {
	script := Metadata_Script{first = a, second = b}
	return observe_provenance({&script, script_list, script_get}, -1, acl_absent)
}

@(test)
provenance_observation_refuses_inconsistent_or_extra_metadata :: proc(t: ^testing.T) {
	empty := Metadata_Sample{get_errno = DARWIN_ENOATTR}
	small := Metadata_Sample{names = PROVENANCE_NAME, value_size = 1, fill = 0x33}
	large := Metadata_Sample{names = PROVENANCE_NAME, value_size = PROVENANCE_LIMIT, fill = 0xa5}
	testing.expect_value(t, script_stamp(empty, empty), METADATA_ABSENT)
	testing.expect_value(t, script_stamp(empty, empty, false), Metadata_Stamp{})
	small_stamp := script_stamp(small, small)
	large_stamp := script_stamp(large, large)
	testing.expect_value(t, small_stamp.tag, u8(2))
	expected := dd.Digest{
		0xde, 0x4e, 0x49, 0x56, 0x86, 0x21, 0x5d, 0x37, 0x35, 0x10, 0xf0, 0xa3, 0x23, 0xc7, 0xed, 0xa1,
		0xfc, 0x63, 0xdb, 0x01, 0x22, 0x75, 0x5b, 0xe9, 0x21, 0xb1, 0xf6, 0x13, 0x7b, 0xaf, 0x13, 0x25,
	}
	testing.expect_value(t, small_stamp.digest, expected)
	testing.expect_value(t, large_stamp.tag, u8(2))
	testing.expect(t, small_stamp.digest != large_stamp.digest)
	bad := [?]Metadata_Sample{
		{names = PROVENANCE_NAME, value_size = PROVENANCE_LIMIT+1},
		{names = PROVENANCE_NAME},
		{names = PROVENANCE_NAME, value_size = 1, get_short = true},
		{names = PROVENANCE_NAME, value_size = 1, size_race = true},
		{names = PROVENANCE_NAME, list_race = true},
		{list_fail = true},
		{list_race = true, get_errno = DARWIN_ENOATTR},
		{get_errno = i32(posix.Errno.EINTR)},
		{get_errno = i32(posix.Errno.ENOTSUP)},
		{get_errno = i32(posix.Errno.EACCES)},
		{get_errno = i32(posix.Errno.ERANGE)},
		{value_size = 1},
		{names = PROVENANCE_NAME, get_errno = DARWIN_ENOATTR},
		{names = "com.apple.provenance", value_size = 1},
		{names = "com.apple.provenanc\x00\x00", value_size = 1},
		{names = "com.Apple.provenance\x00", value_size = 1},
		{names = "com.apple.provenanceX", value_size = 1},
		{names = PROVENANCE_NAME + PROVENANCE_NAME, value_size = 1},
		{names = PROVENANCE_NAME + "com.apple.quarantine\x00", value_size = 1},
		{names = "com.apple.ResourceFork\x00" + PROVENANCE_NAME, value_size = 1},
		{names = "com.apple.FinderInfo\x00", value_size = 1},
	}
	for sample in bad do testing.expect_value(t, script_stamp(sample, sample), Metadata_Stamp{})
	changed := small
	changed.fill += 1
	testing.expect_value(t, script_stamp(small, changed), Metadata_Stamp{})
	testing.expect_value(t, script_stamp(small, empty), Metadata_Stamp{})
	testing.expect_value(t, script_stamp(empty, small), Metadata_Stamp{})
	testing.expect_value(t, script_stamp(small, large), Metadata_Stamp{})
}

@(private)
test_encode_record :: proc(t: ^testing.T, record: Install_Record, bytes: []u8, magic := INSTALL_RECORD_MAGIC) -> int {
	n, err := encode_install_record(record, bytes, magic)
	testing.expect_value(t, err, .None)
	return n
}

@(test)
install_record_metadata_is_canonical_and_legacy_implies_absence :: proc(t: ^testing.T) {
	root := dd.Root_ID{1, 2}
	record := Install_Record{
		state = {root = root},
		control_id = {1, 3}, self_id = {1, 4},
		control_stamp = {tag = 2, digest = {0 = 1}}, self_stamp = METADATA_ABSENT,
	}
	bytes: [INSTALL_RECORD_CAP]u8
	n := test_encode_record(t, record, bytes[:])
	testing.expect_value(t, n, 3408)
	decoded, err := decode_install_record(bytes[:n])
	testing.expect_value(t, err, .None)
	testing.expect_value(t, decoded, record)
	for magic in ([2]string{INSTALL_RECORD_V1, INSTALL_RECORD_V2}) {
		n = test_encode_record(t, record, bytes[:], magic)
		decoded, err = decode_install_record(bytes[:n])
		testing.expect_value(t, err, .None)
		testing.expect_value(t, decoded.control_stamp, METADATA_ABSENT)
		testing.expect_value(t, decoded.self_stamp, METADATA_ABSENT)
		testing.expect_value(t, decoded.self_id, dd.Root_ID{})
	}
	for malformed in ([4]Metadata_Stamp{{}, {tag = 1, digest = {0 = 1}}, {tag = 2}, {tag = 3, digest = {0 = 1}}}) {
		bad := record
		bad.self_stamp = malformed
		n = test_encode_record(t, bad, bytes[:])
		_, err = decode_install_record(bytes[:n])
		testing.expect_value(t, err, .Record)
	}
	bad := record
	bad.self_id.device = 2
	n = test_encode_record(t, bad, bytes[:])
	_, err = decode_install_record(bytes[:n])
	testing.expect_value(t, err, .Record)
	n = test_encode_record(t, record, bytes[:])
	header :: len(INSTALL_RECORD_MAGIC)+4
	end := n - len(dd.Digest{})
	bytes[end] = 0
	size := u32(end+1-header)
	h := Record_Wire{data = bytes[len(INSTALL_RECORD_MAGIC):header], ok = true}
	wire_int(&h, &size)
	sum := record_digest(bytes[:end+1])
	copy(bytes[end+1:], sum[:])
	_, err = decode_install_record(bytes[:n+1])
	testing.expect_value(t, err, .Record)

	pin := dd.Bundle_Pin{generation = {0 = 4}, digest = {0 = 1}}
	bad = record
	bad.journal = {transaction = {0 = 7}, review = {0 = 8}, verb = .Install, before = record.state, candidate = {pin = pin}}
	// A v1 writer must refuse a live journal. Exercise the reader separately
	// with a correctly sized and checksummed v1 record that contains one.
	n, err = encode_install_record(bad, bytes[:], INSTALL_RECORD_V1)
	testing.expect_value(t, err, .Bounds)
	testing.expect_value(t, n, 0)
	n = test_encode_record(t, record, bytes[:], INSTALL_RECORD_V1)
	end = n - len(dd.Digest{})
	v1 := Record_Wire{data = bytes[header:end], ok = true}
	wire_id(&v1, &bad.control_id)
	wire_state(&v1, &bad.state)
	wire_bytes(&v1, bad.receipt_transaction[:])
	wire_bytes(&v1, bad.receipt_review[:])
	wire_bytes(&v1, bad.recovered_transaction[:])
	wire_bytes(&v1, bad.recovered_review[:])
	wire_tree(&v1, &bad.current)
	wire_tree(&v1, &bad.previous)
	wire_journal(&v1, &bad.journal)
	testing.expect(t, v1.ok && v1.offset < len(v1.data))
	sum = record_digest(bytes[:end])
	copy(bytes[end:n], sum[:])
	_, err = decode_install_record(bytes[:n])
	testing.expect_value(t, err, .Record)
}
