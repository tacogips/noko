#+test

package imagenative

import "core:crypto/sha2"
import "core:os"
import "core:sys/posix"
import "core:testing"
import dd "../../desktopdelivery"

HELD_META_TEST_TICKET :: "com.tacogips.noko.test-ticket"
HELD_META_TEST_PROVENANCE_GOLDEN :: dd.Digest{
	0x4f, 0x58, 0x32, 0x9f, 0x5f, 0x33, 0x07, 0x54, 0x4d, 0xf1, 0x2d, 0x53, 0xb2, 0x8b, 0xd8, 0xae,
	0x10, 0xaf, 0x86, 0x0e, 0xd9, 0x19, 0x7d, 0x0b, 0xdd, 0xd0, 0x4c, 0xda, 0xca, 0xde, 0x4b, 0xb9,
}
HELD_META_TEST_TICKET_GOLDEN :: dd.Digest{
	0x14, 0x06, 0x94, 0x29, 0x15, 0x0a, 0xbc, 0xbf, 0x24, 0x4c, 0x4c, 0x2f, 0xb2, 0xc4, 0xc4, 0x6a,
	0x49, 0xc9, 0x3c, 0xa9, 0x45, 0x72, 0x63, 0xec, 0xd9, 0xeb, 0xb1, 0x76, 0xde, 0x3a, 0x58, 0xbb,
}
HELD_META_TEST_BYTES :: "\x00\x80\xffz"
HELD_META_TEST_P :: "com.apple.provenance\x00"
HELD_META_TEST_T :: HELD_META_TEST_TICKET + "\x00"

Held_Meta_Test_Fault :: enum {
	None, List_Interrupted, List_Range, List_Short, List_Negative, List_Oversize,
	Presence_Flip, Provenance_Drift, Provenance_Unlisted, Provenance_Missing,
	Provenance_Size_Confirm, Provenance_Read_Short, Provenance_Interrupted, Probe_Unsupported, Ticket_Drift,
	Ticket_Probe_Compression, ACL_Empty, ACL_Nil_Interrupted, ACL_Entry, ACL_Wrong_Error, ACL_Output, ACL_Free, ACL_Entry_Free,
}
Held_Meta_Test_Read :: struct {
	fault: Held_Meta_Test_Fault,
	ordinary, visible, ticket_name: string,
	provenance, ticket: int,
	list_calls, acl_calls, frees, value_calls: int,
}

held_meta_test_acl :: proc(user: rawptr, _: posix.FD) -> (rawptr, posix.Errno) {
	s := cast(^Held_Meta_Test_Read)user
	s.acl_calls += 1
	#partial switch s.fault {
	case .ACL_Nil_Interrupted: return nil, .EINTR
	case .ACL_Empty, .ACL_Entry, .ACL_Wrong_Error, .ACL_Output, .ACL_Free, .ACL_Entry_Free: return user, .NONE
	}
	return nil, .ENOENT
}

held_meta_test_acl_entry :: proc(user, acl: rawptr) -> (i32, posix.Errno, rawptr) {
	s := cast(^Held_Meta_Test_Read)user
	#partial switch s.fault {
	case .ACL_Entry, .ACL_Entry_Free: return 0, .NONE, acl
	case .ACL_Wrong_Error: return -1, .EINTR, nil
	case .ACL_Output: return -1, .EINVAL, acl
	}
	return -1, .EINVAL, nil
}

held_meta_test_acl_free :: proc(user: rawptr, _: rawptr) -> i32 {
	s := cast(^Held_Meta_Test_Read)user
	s.frees += 1
	return -1 if s.fault == .ACL_Free || s.fault == .ACL_Entry_Free else 0
}

held_meta_test_list :: proc(user: rawptr, _: posix.FD, out: []u8, flags: i32) -> (int, posix.Errno) {
	s := cast(^Held_Meta_Test_Read)user
	s.list_calls += 1
	names := s.ordinary if flags == 0 else s.visible
	#partial switch s.fault {
	case .List_Interrupted: return -1, .EINTR
	case .List_Range:
		if out != nil do return -1, .ERANGE
	case .List_Short:
		if out != nil do return len(names) - 1, .NONE
	case .List_Negative: return -2, .NONE
	case .List_Oversize: return HELD_METADATA_TEST_LIST_MAX + 1, .NONE
	case .Presence_Flip:
		if s.list_calls > 4 do names = ""
	}
	if out != nil do copy(out, names)
	return len(names), .NONE
}

held_meta_test_get :: proc(user: rawptr, _: posix.FD, name: cstring, out: []u8, flags: i32) -> (int, posix.Errno) {
	s := cast(^Held_Meta_Test_Read)user
	provenance := string(name) == "com.apple.provenance"
	if !provenance {
		expected := HELD_META_TEST_TICKET if s.ticket_name == "" else s.ticket_name
		if string(name) != expected do return -1, .EIO
		if s.fault == .Ticket_Probe_Compression && flags == 0x0020 do return 1, .NONE
	}
	n := s.provenance if provenance else s.ticket
	if provenance {
		s.value_calls += 1
		#partial switch s.fault {
		case .Presence_Flip:
			if s.list_calls > 4 do n = -1
		case .Provenance_Unlisted: n = 4
		case .Provenance_Missing: n = -1
		case .Provenance_Size_Confirm:
			if s.value_calls == 3 do return n + 1, .NONE
		case .Provenance_Read_Short:
			if out != nil do return n - 1, .NONE
		case .Provenance_Interrupted:
			if out != nil do return -1, .EINTR
		case .Probe_Unsupported: return -1, .ENOTSUP
		}
	}
	if n == -1 do return -1, posix.Errno(93)
	if out != nil {
		text := HELD_META_TEST_BYTES if provenance else "ticket"
		for i in 0..<min(n, len(out)) do out[i] = text[i % len(text)]
		if len(out) > 0 && ((s.fault == .Provenance_Drift && provenance && s.list_calls > 4) ||
		                   (s.fault == .Ticket_Drift && !provenance && flags != 0)) {
			out[0] += 1
		}
	}
	return n, .NONE
}

held_meta_test_reader :: proc(s: ^Held_Meta_Test_Read) -> Held_Metadata_Test_Reader {
	return {s, held_meta_test_acl, held_meta_test_acl_entry, held_meta_test_acl_free, held_meta_test_list, held_meta_test_get}
}

held_meta_test_slot :: proc(mode: Held_Metadata_Ticket_Mode) -> Held_Metadata_Ticket_Slot {
	slot := Held_Metadata_Ticket_Slot{mode = mode}
	if mode != .No_Ticket do copy(slot.name[:], HELD_META_TEST_TICKET)
	return slot
}

@(test)
held_metadata_reader_golden_and_bounds :: proc(t: ^testing.T) {
	scratch, allocated := new(Held_Metadata_Scratch)
	if !testing.expect(t, allocated == nil && scratch != nil) do return
	defer free(scratch)

	// Independent SHA-256 vectors for the encoded prefix, little-endian
	// length 4, and 00 80 ff 7a, and for the six bytes of "ticket".
	s := Held_Meta_Test_Read{ordinary = HELD_META_TEST_P + HELD_META_TEST_T,
	                         visible = HELD_META_TEST_T + HELD_META_TEST_P, provenance = 4, ticket = 6}
	stamp, value, failure := held_metadata_test_read(held_meta_test_reader(&s), -1, held_meta_test_slot(.Required), scratch)
	testing.expect_value(t, failure, Held_Metadata_Failure{})
	testing.expect_value(t, stamp, Held_Metadata_Stamp{2, HELD_META_TEST_PROVENANCE_GOLDEN})
	testing.expect_value(t, value, Held_Metadata_Ticket_Value{6, HELD_META_TEST_TICKET_GOLDEN})
	testing.expect_value(t, s.list_calls, 8)
	testing.expect_value(t, s.acl_calls, 2)
	testing.expect_value(t, s.value_calls, 6)

	s = {fault = .ACL_Empty, provenance = -1, ticket = -1}
	stamp, value, failure = held_metadata_test_read(held_meta_test_reader(&s), -1, held_meta_test_slot(.Forbidden), nil)
	testing.expect_value(t, failure, Held_Metadata_Failure{})
	testing.expect_value(t, stamp, HELD_METADATA_ABSENT)
	testing.expect_value(t, value, Held_Metadata_Ticket_Value{})
	testing.expect_value(t, s.list_calls, 8)
	testing.expect_value(t, s.value_calls, 2)
	testing.expect_value(t, s.frees, 2)

	max_slot := Held_Metadata_Ticket_Slot{mode = .Required}
	for &c in max_slot.name[:127] do c = 'a'
	max_list: [HELD_METADATA_TEST_LIST_MAX]u8
	copy(max_list[:], HELD_META_TEST_P)
	copy(max_list[len(HELD_META_TEST_P):], max_slot.name[:])
	max_names := string(max_list[:])
	s = {ordinary = max_names, visible = max_names, provenance = 4096, ticket = dd.MAX_RECORD_BYTES,
	     ticket_name = string(max_slot.name[:127])}
	stamp, value, failure = held_metadata_test_read(held_meta_test_reader(&s), -1, max_slot, scratch)
	testing.expect_value(t, failure, Held_Metadata_Failure{})
	testing.expect_value(t, stamp.tag, u8(2))
	testing.expect_value(t, value.length, u64(dd.MAX_RECORD_BYTES))
	for lengths in ([?][2]int{{0, 6}, {4097, 6}, {4, 0}, {4, dd.MAX_RECORD_BYTES + 1}}) {
		s = {ordinary = max_names, visible = max_names, provenance = lengths[0], ticket = lengths[1],
		     ticket_name = string(max_slot.name[:127])}
		stamp, value, failure = held_metadata_test_read(held_meta_test_reader(&s), -1, max_slot, scratch)
		testing.expect_value(t, failure.primary, dd.Error.Metadata)
		testing.expect_value(t, stamp, Held_Metadata_Stamp{})
		testing.expect_value(t, value, Held_Metadata_Ticket_Value{})
	}
}

@(test)
held_metadata_reader_refuses_ambiguity_and_errors :: proc(t: ^testing.T) {
	for names in ([?]string{
		HELD_META_TEST_P + HELD_META_TEST_P, HELD_META_TEST_P + "\x00", "com.apple.provenance",
		"com.apple.Provenance\x00", HELD_META_TEST_P + "com.apple.decmpfs\x00",
		"com.apple.quarantine\x00", "com.apple.FinderInfo\x00", "com.apple.ResourceFork\x00",
	}) {
		s := Held_Meta_Test_Read{ordinary = HELD_META_TEST_P, visible = names, provenance = 4, ticket = -1}
		stamp, value, failure := held_metadata_test_read(held_meta_test_reader(&s), -1, held_meta_test_slot(.No_Ticket), nil)
		testing.expect_value(t, failure.primary, dd.Error.Metadata)
		testing.expect_value(t, stamp, Held_Metadata_Stamp{})
		testing.expect_value(t, value, Held_Metadata_Ticket_Value{})
	}
	cases := [?]struct{fault: Held_Meta_Test_Fault, listed: bool, primary, cleanup: dd.Error, frees: int}{
		{.List_Interrupted, true, .IO, .None, 0}, {.List_Range, true, .Metadata, .None, 0},
		{.List_Short, true, .Metadata, .None, 0}, {.List_Negative, true, .Metadata, .None, 0},
		{.List_Oversize, true, .Metadata, .None, 0}, {.Presence_Flip, true, .Metadata, .None, 0},
		{.Provenance_Drift, true, .Metadata, .None, 0}, {.Provenance_Unlisted, false, .Metadata, .None, 0},
		{.Provenance_Missing, true, .Metadata, .None, 0}, {.Provenance_Size_Confirm, true, .Metadata, .None, 0},
		{.Provenance_Read_Short, true, .Metadata, .None, 0}, {.Provenance_Interrupted, true, .IO, .None, 0},
		{.Probe_Unsupported, false, .IO, .None, 0}, {.Ticket_Probe_Compression, true, .Metadata, .None, 0},
		{.ACL_Nil_Interrupted, true, .IO, .None, 0}, {.ACL_Entry, true, .Metadata, .None, 1},
		{.ACL_Wrong_Error, true, .IO, .None, 1}, {.ACL_Output, true, .IO, .None, 1},
		{.ACL_Free, true, .None, .IO, 1}, {.ACL_Entry_Free, true, .Metadata, .IO, 1},
	}
	for item in cases {
		names := HELD_META_TEST_P if item.listed else ""
		s := Held_Meta_Test_Read{fault = item.fault, ordinary = names, visible = names, provenance = 4, ticket = -1}
		stamp, value, failure := held_metadata_test_read(held_meta_test_reader(&s), -1, held_meta_test_slot(.Forbidden), nil)
		testing.expect_value(t, failure, Held_Metadata_Failure{item.primary, item.cleanup})
		testing.expect_value(t, stamp, Held_Metadata_Stamp{})
		testing.expect_value(t, value, Held_Metadata_Ticket_Value{})
		testing.expect_value(t, s.frees, item.frees)
	}
	scratch, allocated := new(Held_Metadata_Scratch)
	if !testing.expect(t, allocated == nil && scratch != nil) do return
	defer free(scratch)
	for names in ([?]string{"", HELD_META_TEST_T, HELD_META_TEST_T + HELD_META_TEST_T}) {
		s := Held_Meta_Test_Read{ordinary = HELD_META_TEST_P + HELD_META_TEST_T, visible = names, provenance = 4, ticket = 6}
		_, _, failure := held_metadata_test_read(held_meta_test_reader(&s), -1, held_meta_test_slot(.Required), scratch)
		testing.expect_value(t, failure.primary, dd.Error.Metadata)
	}
	s := Held_Meta_Test_Read{fault = .Ticket_Drift, ordinary = HELD_META_TEST_T, visible = HELD_META_TEST_T, provenance = -1, ticket = 6}
	_, _, failure := held_metadata_test_read(held_meta_test_reader(&s), -1, held_meta_test_slot(.Required), scratch)
	testing.expect_value(t, failure.primary, dd.Error.Metadata)
}

foreign import held_meta_test_libc "system:c"
@(default_calling_convention = "c")
foreign held_meta_test_libc {
	@(link_name = "fsetxattr")
	held_meta_test_set :: proc(fd: i32, name: cstring, bytes: rawptr, n: uint, pos: u32, flags: i32) -> i32 ---
}

Held_Meta_Test_Lease :: struct {
	run, attempt: dd.ID,
	request: dd.Digest,
	calls, expire_on: int,
	write_on: int,
	sibling_fd: posix.FD,
}

held_meta_test_lease :: proc(user: rawptr, scope: Held_Metadata_Scope) -> dd.Error {
	lease := cast(^Held_Meta_Test_Lease)user
	lease.calls += 1
	if scope.run != lease.run || scope.attempt != lease.attempt || scope.request != lease.request ||
	   lease.calls == lease.expire_on {
		return .Authority
	}
	if lease.calls == lease.write_on {
		byte: u8 = 'x'
		if posix.write(lease.sibling_fd, &byte, 1) != 1 do return .IO
	}
	return .None
}

// Read the fresh node independently of held_metadata_read and its stamp
// encoding. Only the lowest-level Darwin syscall bindings are shared.
held_meta_test_raw_stamp :: proc(t: ^testing.T, fd: posix.FD) -> Held_Metadata_Stamp {
	r := HELD_METADATA_TEST_SYSTEM
	acl, why := r.acl_get(nil, fd)
	if acl == nil {
		testing.expect_value(t, why, posix.Errno.ENOENT)
	} else {
		status, err, entry := r.acl_entry(nil, acl)
		testing.expect_value(t, status, i32(-1))
		testing.expect_value(t, err, posix.Errno.EINVAL)
		testing.expect(t, entry == nil)
		testing.expect_value(t, r.acl_free(nil, acl), i32(0))
	}
	raw: [4096]u8
	n, err := r.get(nil, fd, "com.apple.provenance", raw[:], 0)
	for flags in ([?]i32{0, 0x0020}) {
		names: [256]u8
		count, _ := r.list(nil, fd, names[:], flags)
		if n >= 0 {
			testing.expect_value(t, count, len(HELD_META_TEST_P))
			testing.expect_value(t, string(names[:len(HELD_META_TEST_P)]), HELD_META_TEST_P)
		} else {
			testing.expect_value(t, count, 0)
		}
	}
	if n == -1 {
		testing.expect_value(t, i32(err), i32(93))
		return {1, {}}
	}
	if !testing.expect(t, n > 0 && n <= len(raw)) do return {}
	// Assemble the complete preimage independently of the production encoding.
	message: [20 + 4096]u8
	copy(message[:], "NOKO-PROVENANCE\x00")
	message[16] = u8(n % 256)
	message[17] = u8(n / 256)
	copy(message[20:], raw[:n])
	digest: dd.Digest
	hash: sha2.Context_256
	sha2.init_256(&hash)
	sha2.update(&hash, message[:20 + n])
	sha2.final(&hash, digest[:])
	return {2, digest}
}

held_meta_test_real_node :: proc(t: ^testing.T, root, parent: posix.FD, scope: Held_Metadata_Scope,
                                 custody: Held_Metadata_Custody, scratch: ^Held_Metadata_Scratch) {
	fd, pin, created := held_metadata_capture_create(root, parent, scope, custody)
	if !testing.expect_value(t, created, Held_Metadata_Create_Failure{}) do return
	if !testing.expect(t, fd >= 0) do return
	defer testing.expect(t, posix.close(fd) == .OK)
	native_stat: posix.stat_t
	if !testing.expect(t, posix.fstat(fd, &native_stat) == .OK) do return
	id := dd.Root_ID{u64(u32(native_stat.st_dev)), u64(native_stat.st_ino)}
	testing.expect_value(t, pin.identity.id, id)
	testing.expect_value(t, pin.stamp, held_meta_test_raw_stamp(t, fd))

	no_ticket := Held_Metadata_Ticket{mode = .No_Ticket}
	forbidden := Held_Metadata_Ticket{.Forbidden, scope.slot, HELD_META_TEST_TICKET}
	required := Held_Metadata_Ticket{.Required, scope.slot, HELD_META_TEST_TICKET}
	observed, read := held_metadata_reobserve(fd, scope, forbidden, nil)
	if !testing.expect_value(t, read, Held_Metadata_Failure{}) do return
	testing.expect_value(t, held_metadata_compare(&observed, scope, id, .Creation_Pin, &pin, forbidden, {}), dd.Error.None)
	testing.expect_value(t, held_metadata_compare(&observed, scope, id, .Creation_Pin, nil, forbidden, {}), dd.Error.Pin)
	incomplete := pin
	incomplete.stamp = {}
	testing.expect_value(t, held_metadata_compare(&observed, scope, id, .Creation_Pin, &incomplete, forbidden, {}), dd.Error.Pin)
	stale := pin
	stale.binding.attempt[0] += 1
	testing.expect_value(t, held_metadata_compare(&observed, scope, id, .Creation_Pin, &stale, forbidden, {}), dd.Error.Pin)
	swapped := pin
	swapped.identity.id.inode += 1
	testing.expect_value(t, held_metadata_compare(&observed, scope, id, .Creation_Pin, &swapped, forbidden, {}), dd.Error.Pin)
	testing.expect_value(t, held_metadata_compare(&observed, scope, id, .Absence_Only, &pin, forbidden, {}), dd.Error.Pin)
	absence := dd.Error.None if pin.stamp.tag == 1 else dd.Error.Metadata
	testing.expect_value(t, held_metadata_compare(&observed, scope, id, .Absence_Only, nil, forbidden, {}), absence)
	_, denied := held_metadata_reobserve(fd, scope, required, scratch)
	testing.expect_value(t, denied.primary, dd.Error.Metadata)
	_, denied = held_metadata_reobserve(fd, scope, { .Required, "other", HELD_META_TEST_TICKET }, scratch)
	testing.expect_value(t, denied.primary, dd.Error.Pin)
	for reserved in ([?]string{"com.apple.provenance", "com.apple.PROVENANCE", "com.apple.decmpfs", "com.apple.ResourceFork"}) {
		_, denied = held_metadata_reobserve(fd, scope, {.Required, scope.slot, reserved}, scratch)
		testing.expect_value(t, denied.primary, dd.Error.Pin)
	}

	collision, bad_pin, blocked := held_metadata_capture_create(root, parent, scope, custody)
	if collision >= 0 do testing.expect(t, posix.close(collision) == .OK)
	testing.expect_value(t, collision, posix.FD(-1))
	testing.expect_value(t, bad_pin, Held_Metadata_Pin{})
	testing.expect_value(t, blocked, Held_Metadata_Create_Failure{primary = .Identity})

	// Only the disposable test ticket changes. The OS's metadata is untouched.
	ticket := transmute([]u8)string("ticket")
	if !testing.expect(t, held_meta_test_set(i32(fd), HELD_META_TEST_TICKET, raw_data(ticket), uint(len(ticket)), 0, 0) == 0) do return
	_, denied = held_metadata_reobserve(fd, scope, no_ticket, nil)
	testing.expect_value(t, denied.primary, dd.Error.Metadata)
	_, denied = held_metadata_reobserve(fd, scope, forbidden, nil)
	testing.expect_value(t, denied.primary, dd.Error.Metadata)
	// Reopen the same node by its exact fixture spelling for the full-pin check.
	flags := posix.O_Flags{.NOFOLLOW, .NONBLOCK, .CLOEXEC}
	leaf: cstring = "app" if scope.kind == .Directory else "main"
	if scope.kind == .Directory do flags += {.DIRECTORY}
	reopened := posix.openat(parent, leaf, flags)
	if !testing.expect(t, reopened >= 0) do return
	defer testing.expect(t, posix.close(reopened) == .OK)
	observed, read = held_metadata_reobserve(reopened, scope, required, scratch)
	if !testing.expect_value(t, read, Held_Metadata_Failure{}) do return
	golden := Held_Metadata_Ticket_Value{6, HELD_META_TEST_TICKET_GOLDEN}
	testing.expect_value(t, observed.value, golden)
	testing.expect_value(t, held_metadata_compare(&observed, scope, id, .Creation_Pin, &pin, required, {}), dd.Error.Pin)
	testing.expect_value(t, held_metadata_compare(&observed, scope, id, .Creation_Pin, &pin, required, {.Measure, {}}), dd.Error.None)
	testing.expect_value(t, held_metadata_compare(&observed, scope, id, .Creation_Pin, &pin, required, {.Pinned, golden}), dd.Error.None)
	malformed := golden
	malformed.length = 0
	testing.expect_value(t, held_metadata_compare(&observed, scope, id, .Creation_Pin, &pin, required, {.Pinned, malformed}), dd.Error.Pin)
	wrong := golden
	wrong.digest[0] += 1
	testing.expect_value(t, held_metadata_compare(&observed, scope, id, .Creation_Pin, &pin, required, {.Pinned, wrong}), dd.Error.Metadata)
}

@(test)
held_metadata_parent_link_counts_are_exact :: proc(t: ^testing.T) {
	Case :: struct {
		before, after, entries, directories: u64,
		kind: Held_Metadata_Kind,
		ok: bool,
	}
	for c in ([?]Case{
		{2, 3, 0, 0, .File, true},
		{3, 4, 1, 0, .Directory, true},
		{4, 5, 2, 1, .File, true},
		{3, 3, 2, 1, .File, true},
		{3, 4, 2, 1, .Directory, true},
		{2, 4, 0, 0, .File, false},
		{3, 3, 1, 0, .File, false},
		{4, 3, 2, 1, .File, false},
		{3, 3, 2, 1, .Directory, false},
		{4, 5, 1, 0, .Directory, false},
		{2, 3, 0, 0, .Invalid, false},
		{2, 3, 0, 1, .File, false},
		{65534, 65535, 65532, 65532, .Directory, true},
		{65535, 65535, 65533, 65533, .File, true},
		{65535, 0, 65533, 65533, .Directory, false},
		{65535, 65536, 65533, 65533, .Directory, false},
		{0, 1, max(u64), max(u64), .Directory, false},
	}) {
		testing.expect_value(t, held_metadata_parent_links(c.before, c.after, c.entries, c.directories, c.kind), c.ok)
	}
}

@(test)
held_metadata_darwin_exclusive_create_and_real_ticket :: proc(t: ^testing.T) {
	base := posix.getenv("TMPDIR")
	if !testing.expect(t, base != nil, "Use the coordinator's private TMPDIR") do return
	prefix := string(base)
	suffix :: "/noko metadata.XXXXXXXX"
	path: [1024]u8
	if !testing.expect(t, len(prefix) + len(suffix) < len(path)) do return
	copy(path[:], prefix)
	copy(path[len(prefix):], suffix)
	made := posix.mkdtemp(raw_data(path[:]))
	if !testing.expect(t, made != nil) do return
	defer testing.expect(t, os.remove_all(string(made)) == nil)
	root := posix.open(made, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if !testing.expect(t, root >= 0) do return
	defer testing.expect(t, posix.close(root) == .OK)
	st: posix.stat_t
	if !testing.expect(t, posix.fstat(root, &st) == .OK) do return
	id := dd.Root_ID{u64(u32(st.st_dev)), u64(st.st_ino)}
	scope := Held_Metadata_Scope{root = id, parent = id}
	scope.run[0], scope.attempt[0], scope.request[0] = 1, 2, 3
	lease := Held_Meta_Test_Lease{run = scope.run, attempt = scope.attempt, request = scope.request}
	custody := Held_Metadata_Custody{&lease, held_meta_test_lease}
	scope.slot, scope.kind = "nested", .Directory
	parent, pin, created := held_metadata_capture_create(root, root, scope, custody)
	if !testing.expect_value(t, created, Held_Metadata_Create_Failure{}) do return
	if !testing.expect(t, parent >= 0) do return
	defer testing.expect(t, posix.close(parent) == .OK)

	scratch, allocated := new(Held_Metadata_Scratch)
	if !testing.expect(t, allocated == nil && scratch != nil) do return
	defer free(scratch)
	scope.slot, scope.kind = "app", .Directory
	held_meta_test_real_node(t, root, root, scope, custody, scratch)
	empty_parent, file_parent, directory_parent: posix.stat_t
	if !testing.expect(t, posix.fstat(parent, &empty_parent) == .OK) do return
	testing.expect_value(t, u64(empty_parent.st_nlink), u64(2))
	scope.parent, scope.slot, scope.kind = pin.identity.id, "nested/main", .File
	held_meta_test_real_node(t, root, parent, scope, custody, scratch)
	if !testing.expect(t, posix.fstat(parent, &file_parent) == .OK) do return
	file_links := u64(file_parent.st_nlink)
	testing.expect(t, file_links == 2 || file_links == 3)

	// A populated parent keeps its file while adding one directory.
	scope.slot, scope.kind = "nested/folder", .Directory
	folder, folder_pin, folder_created := held_metadata_capture_create(root, parent, scope, custody)
	if !testing.expect_value(t, folder_created, Held_Metadata_Create_Failure{}) do return
	if !testing.expect(t, folder >= 0) do return
	defer testing.expect(t, posix.close(folder) == .OK)
	if !testing.expect(t, posix.fstat(parent, &directory_parent) == .OK) do return
	testing.expect_value(t, u64(directory_parent.st_nlink), file_links + 1)
	testing.expect_value(t, folder_pin.identity.id.device, scope.parent.device)
	testing.expect(t, folder_pin.identity.id != scope.parent)

	// Subsequent creation scans must preserve both a prefix and the longer name.
	scope.slot, scope.kind = "nested/mai", .File
	prefix_fd, prefix_pin, prefix_created := held_metadata_capture_create(root, parent, scope, custody)
	if !testing.expect_value(t, prefix_created, Held_Metadata_Create_Failure{}) do return
	if !testing.expect(t, prefix_fd >= 0) do return
	defer testing.expect(t, posix.close(prefix_fd) == .OK)
	scope.slot = "nested/maintained"
	next_fd, next_pin, next_created := held_metadata_capture_create(root, parent, scope, custody)
	if !testing.expect_value(t, next_created, Held_Metadata_Create_Failure{}) do return
	if !testing.expect(t, next_fd >= 0) do return
	defer testing.expect(t, posix.close(next_fd) == .OK)
	testing.expect(t, prefix_pin.identity.id != next_pin.identity.id)

	scope.slot, scope.kind = "other/forged", .Directory
	fd, denied_pin, denied := held_metadata_capture_create(root, parent, scope, custody)
	if fd >= 0 do testing.expect(t, posix.close(fd) == .OK)
	testing.expect_value(t, fd, posix.FD(-1))
	testing.expect_value(t, denied_pin, Held_Metadata_Pin{})
	testing.expect(t, denied.primary != .None && !denied.entry_may_exist)
	scope.slot = "nested/main"
	scope.kind = .Directory
	fd, denied_pin, denied = held_metadata_capture_create(root, parent, scope, custody)
	if fd >= 0 do testing.expect(t, posix.close(fd) == .OK)
	testing.expect_value(t, denied_pin, Held_Metadata_Pin{})
	testing.expect_value(t, denied, Held_Metadata_Create_Failure{primary = .Identity})

	// The descriptor and its claimed ID agree, but the exact route names a
	// different directory on the same device.
	wrong_parent := scope
	wrong_parent.parent, wrong_parent.slot, wrong_parent.kind = id, "nested/wrong-parent", .File
	fd, denied_pin, denied = held_metadata_capture_create(root, root, wrong_parent, custody)
	if fd >= 0 do testing.expect(t, posix.close(fd) == .OK)
	testing.expect_value(t, fd, posix.FD(-1))
	testing.expect_value(t, denied_pin, Held_Metadata_Pin{})
	testing.expect_value(t, denied, Held_Metadata_Create_Failure{primary = .Identity})

	// An exclusive create cannot adopt a symlink to a same-device file.
	if !testing.expect(t, posix.symlinkat("main", parent, "file-alias") == .OK) do return
	scope.slot, scope.kind = "nested/file-alias", .File
	fd, denied_pin, denied = held_metadata_capture_create(root, parent, scope, custody)
	if fd >= 0 do testing.expect(t, posix.close(fd) == .OK)
	testing.expect_value(t, fd, posix.FD(-1))
	testing.expect_value(t, denied_pin, Held_Metadata_Pin{})
	testing.expect_value(t, denied, Held_Metadata_Create_Failure{primary = .Identity})

	// Case-folding filesystems resolve this name, but exact route lookup must
	// still refuse to create through the alternate spelling.
	scope.slot, scope.kind = "NESTED/alias", .File
	fd, denied_pin, denied = held_metadata_capture_create(root, parent, scope, custody)
	if fd >= 0 do testing.expect(t, posix.close(fd) == .OK)
	testing.expect_value(t, denied_pin, Held_Metadata_Pin{})
	testing.expect(t, (denied.primary == .IO || denied.primary == .Identity) && !denied.entry_may_exist)

	scope.slot = "nested/expired"
	lease.expire_on = lease.calls + 3
	fd, denied_pin, denied = held_metadata_capture_create(root, parent, scope, custody)
	if fd >= 0 do testing.expect(t, posix.close(fd) == .OK)
	testing.expect_value(t, fd, posix.FD(-1))
	testing.expect_value(t, denied_pin, Held_Metadata_Pin{})
	testing.expect_value(t, denied, Held_Metadata_Create_Failure{primary = .Authority, entry_may_exist = true})

	// A sibling content change preserves parent membership and link count.
	// Break the custody callback contract deterministically and require denial.
	sibling := posix.openat(parent, "main", {.RDWR, .NOFOLLOW, .NONBLOCK, .CLOEXEC})
	if !testing.expect(t, sibling >= 0) do return
	defer testing.expect(t, posix.close(sibling) == .OK)
	lease.sibling_fd, lease.write_on = sibling, lease.calls + 3
	scope.slot = "nested/sibling-drift"
	fd, denied_pin, denied = held_metadata_capture_create(root, parent, scope, custody)
	if fd >= 0 do testing.expect(t, posix.close(fd) == .OK)
	testing.expect_value(t, fd, posix.FD(-1))
	testing.expect_value(t, denied_pin, Held_Metadata_Pin{})
	testing.expect_value(t, denied, Held_Metadata_Create_Failure{primary = .Identity, entry_may_exist = true})
	sibling_after: posix.stat_t
	if !testing.expect(t, posix.fstat(sibling, &sibling_after) == .OK) do return
	testing.expect(t, sibling_after.st_size == 1)
}
