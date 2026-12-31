#+test

#+build darwin
package imagenative

import dd "../../desktopdelivery"
import "core:mem"
import "core:os"
import "core:sys/posix"
import "core:testing"

@(private = "file")
HELD_FIXTURE_LEAF :: "Payload.dmg"
@(private = "file")
HELD_FIXTURE_DIGEST :: dd.Digest{
	0xba, 0x78, 0x16, 0xbf, 0x8f, 0x01, 0xcf, 0xea, 0x41, 0x41, 0x40, 0xde, 0x5d, 0xae, 0x22, 0x23,
	0xb0, 0x03, 0x61, 0xa3, 0x96, 0x17, 0x7a, 0x9c, 0xb4, 0x10, 0xff, 0x61, 0xf2, 0x00, 0x15, 0xad,
}

@(private = "file")
Held_Fixture :: struct {
	path: string,
	dir: ^os.File,
	parent, file: posix.FD,
	request: Held_File_Request,
}

@(private = "file")
held_fixture_init :: proc(t: ^testing.T, fixture: ^Held_Fixture) -> bool {
	fixture.parent, fixture.file = -1, -1
	path, made := os.make_directory_temp("", "noko held file-*", context.allocator)
	if !testing.expect_value(t, made, nil) do return false
	fixture.path = path
	dir, opened := os.open(path)
	if !testing.expect_value(t, opened, nil) do return false
	fixture.dir = dir
	fixture.parent = posix.FD(os.fd(dir))
	stat: posix.stat_t
	if !testing.expect_value(t, posix.fstat(fixture.parent, &stat), posix.result.OK) do return false
	fixture.request = {
		parent_id = {u64(u32(stat.st_dev)), u64(stat.st_ino)},
		leaf = HELD_FIXTURE_LEAF, uid = posix.geteuid(), mode = 0o600,
		max_length = dd.MAX_RECORD_BYTES,
	}
	fd := held_fixture_create(t, fixture.parent, HELD_FIXTURE_LEAF)
	fixture.file = fd
	return fd >= 0
}

@(private = "file")
held_fixture_create :: proc(t: ^testing.T, parent: posix.FD, leaf: cstring) -> posix.FD {
	mode := transmute(posix.mode_t)u16(0o600)
	fd := posix.openat(parent, leaf, {.CREAT, .EXCL, .RDWR, .CLOEXEC, .NOFOLLOW}, mode)
	if !testing.expect(t, fd >= 0) do return -1
	bytes := [3]u8{'a', 'b', 'c'}
	if !testing.expect_value(t, posix.fchmod(fd, mode), posix.result.OK) ||
	   !testing.expect_value(t, posix.write(fd, raw_data(bytes[:]), 3), 3) {
		testing.expect_value(t, posix.close(fd), posix.result.OK)
		return -1
	}
	return fd
}

@(private = "file")
held_fixture_destroy :: proc(t: ^testing.T, fixture: ^Held_Fixture) {
	if fixture.file >= 0 do testing.expect_value(t, posix.close(fixture.file), posix.result.OK)
	if fixture.parent >= 0 {
		names := [?]cstring{HELD_FIXTURE_LEAF, "Alias", "Fifo", "Old"}
		for name in names {
			status := posix.unlinkat(fixture.parent, name, {})
			testing.expect(t, status == .OK || posix.errno() == .ENOENT)
		}
	}
	if fixture.dir != nil do testing.expect_value(t, os.close(fixture.dir), nil)
	if fixture.path != "" {
		testing.expect_value(t, os.remove(fixture.path), nil)
		testing.expect_value(t, delete(fixture.path, context.allocator), mem.Allocator_Error.None)
	}
}

@(private = "file")
expect_held_refusal :: proc(t: ^testing.T, observation: ^Held_File_Observation, got, wanted: Held_File_Error) {
	testing.expect_value(t, got, wanted)
	testing.expect(t, observation.pin == {} && observation.bytes == nil && observation.allocator.procedure == nil)
	testing.expect_value(t, destroy_held_file(observation), Held_File_Error.None)
}

@(test)
held_file_retains_observed_bytes_and_rechecks_pin :: proc(t: ^testing.T) {
	f: Held_Fixture
	ready := held_fixture_init(t, &f)
	defer held_fixture_destroy(t, &f)
	if !ready do return
	f.request.expected = Held_File_Content{3, HELD_FIXTURE_DIGEST}
	f.request.mode = 0o755
	f.request.retain = true
	if !testing.expect_value(t, posix.fchmod(f.file, transmute(posix.mode_t)f.request.mode), posix.result.OK) do return
	observation, err := observe_held_file(f.parent, f.file, f.request, context.allocator)
	defer testing.expect_value(t, destroy_held_file(&observation), Held_File_Error.None)
	if !testing.expect_value(t, err, Held_File_Error.None) do return
	testing.expect_value(t, string(observation.bytes), "abc")
	testing.expect_value(t, observation.pin.content, Held_File_Content{3, HELD_FIXTURE_DIGEST})
	testing.expect_value(t, observation.pin.parent, f.request.parent_id)
	s: posix.stat_t
	if !testing.expect_value(t, posix.fstat(f.file, &s), posix.result.OK) do return
	testing.expect_value(t, observation.pin.id, dd.Root_ID{u64(u32(s.st_dev)), u64(s.st_ino)})
	testing.expect_value(t, posix.lseek(f.file, 0, .CUR), 3)
	f.request.expected = observation.pin
	f.request.retain = false
	reopened := posix.openat(f.parent, HELD_FIXTURE_LEAF, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if !testing.expect(t, reopened >= 0) do return
	defer testing.expect_value(t, posix.close(reopened), posix.result.OK)
	streamed, checked := observe_held_file(f.parent, reopened, f.request, {})
	defer testing.expect_value(t, destroy_held_file(&streamed), Held_File_Error.None)
	testing.expect_value(t, checked, Held_File_Error.None)
	testing.expect_value(t, streamed.pin, observation.pin)
	testing.expect(t, streamed.bytes == nil)
	testing.expect_value(t, destroy_held_file(&observation), Held_File_Error.None)
	testing.expect(t, observation.pin == {} && observation.bytes == nil)
}

@(test)
held_file_streams_multiple_blocks_with_a_wide_bound :: proc(t: ^testing.T) {
	f: Held_Fixture
	ready := held_fixture_init(t, &f)
	defer held_fixture_destroy(t, &f)
	if !ready do return
	if !testing.expect_value(t, posix.ftruncate(f.file, 0), posix.result.OK) ||
	   !testing.expect_value(t, posix.ftruncate(f.file, 140_000), posix.result.OK) {
		return
	}
	digest := dd.Digest{
		0xea, 0x41, 0xaf, 0x3f, 0x67, 0x67, 0xe6, 0x0f, 0x2f, 0xc7, 0x2a, 0x1c, 0x9a, 0x7c, 0x51, 0xbe,
		0x02, 0xe8, 0xa4, 0x3a, 0xde, 0x23, 0x51, 0xc2, 0x77, 0xfb, 0x97, 0x8a, 0xa4, 0xe2, 0x33, 0xec,
	}
	f.request.max_length = u64(1) << 33
	observation, err := observe_held_file(f.parent, f.file, f.request, {})
	defer testing.expect_value(t, destroy_held_file(&observation), Held_File_Error.None)
	testing.expect_value(t, err, Held_File_Error.None)
	testing.expect_value(t, observation.pin.content, Held_File_Content{140_000, digest})
	testing.expect(t, observation.bytes == nil)
	f.request.retain = true
	refused, refusal := observe_held_file(f.parent, f.file, f.request, context.allocator)
	expect_held_refusal(t, &refused, refusal, .Bounds)
}

@(test)
held_file_refuses_aliases_nonregular_entries_and_substitution :: proc(t: ^testing.T) {
	f: Held_Fixture
	ready := held_fixture_init(t, &f)
	defer held_fixture_destroy(t, &f)
	if !ready do return
	first, err := observe_held_file(f.parent, f.file, f.request, {})
	defer testing.expect_value(t, destroy_held_file(&first), Held_File_Error.None)
	if !testing.expect_value(t, err, Held_File_Error.None) do return

	bad_names := [?]string{"", ".", "..", "./Payload.dmg", "Payload.dmg\x00", "a/b", "/Payload.dmg"}
	for bad in bad_names {
		request := f.request
		request.leaf = bad
		got, why := observe_held_file(f.parent, f.file, request, {})
		expect_held_refusal(t, &got, why, .Invalid)
	}

	request := f.request
	request.leaf = "payload.dmg"
	alias, alias_err := observe_held_file(f.parent, f.file, request, {})
	expect_held_refusal(t, &alias, alias_err, .Identity)
	if !testing.expect_value(t, posix.linkat(f.parent, HELD_FIXTURE_LEAF, f.parent, "Alias", {}), posix.result.OK) do return
	linked, link_err := observe_held_file(f.parent, f.file, f.request, {})
	expect_held_refusal(t, &linked, link_err, .Identity)
	if !testing.expect_value(t, posix.unlinkat(f.parent, "Alias", {}), posix.result.OK) ||
	   !testing.expect_value(t, posix.symlinkat(HELD_FIXTURE_LEAF, f.parent, "Alias"), posix.result.OK) {
		return
	}
	request.leaf = "Alias"
	symlink, symlink_err := observe_held_file(f.parent, f.file, request, {})
	expect_held_refusal(t, &symlink, symlink_err, .Identity)

	if !testing.expect_value(t, posix.mkfifoat(f.parent, "Fifo", transmute(posix.mode_t)u16(0o600)), posix.result.OK) do return
	fifo := posix.openat(f.parent, "Fifo", {.NONBLOCK, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, fifo >= 0) do return
	defer testing.expect_value(t, posix.close(fifo), posix.result.OK)
	request.leaf = "Fifo"
	special, special_err := observe_held_file(f.parent, fifo, request, {})
	expect_held_refusal(t, &special, special_err, .Identity)

	if !testing.expect_value(t, posix.renameat(f.parent, HELD_FIXTURE_LEAF, f.parent, "Old"), posix.result.OK) do return
	replacement := held_fixture_create(t, f.parent, HELD_FIXTURE_LEAF)
	if replacement < 0 do return
	defer testing.expect_value(t, posix.close(replacement), posix.result.OK)
	stale, stale_err := observe_held_file(f.parent, f.file, f.request, {})
	expect_held_refusal(t, &stale, stale_err, .Identity)
	request = f.request
	request.expected = first.pin
	swapped, swap_err := observe_held_file(f.parent, replacement, request, {})
	expect_held_refusal(t, &swapped, swap_err, .Mismatch)
}

@(test)
held_file_refuses_bad_length_digest_mode_owner_and_volume :: proc(t: ^testing.T) {
	f: Held_Fixture
	ready := held_fixture_init(t, &f)
	defer held_fixture_destroy(t, &f)
	if !ready do return
	request := f.request
	request.retain = true
	request.expected = Held_File_Content{3, dd.Digest{0 = 1}}
	got, err := observe_held_file(f.parent, f.file, request, context.allocator)
	expect_held_refusal(t, &got, err, .Mismatch)
	request.expected = Held_File_Content{4, HELD_FIXTURE_DIGEST}
	got, err = observe_held_file(f.parent, f.file, request, context.allocator)
	expect_held_refusal(t, &got, err, .Mismatch)
	request = f.request
	request.max_length = 2
	got, err = observe_held_file(f.parent, f.file, request, {})
	expect_held_refusal(t, &got, err, .Bounds)
	request = f.request
	request.uid = 0 if request.uid != 0 else 1
	got, err = observe_held_file(f.parent, f.file, request, {})
	expect_held_refusal(t, &got, err, .Metadata)
	request = f.request
	if !testing.expect_value(t, posix.fchmod(f.file, transmute(posix.mode_t)u16(0o644)), posix.result.OK) do return
	got, err = observe_held_file(f.parent, f.file, request, {})
	expect_held_refusal(t, &got, err, .Metadata)
	request.mode = 0o644
	request.parent_id.inode = 1 if request.parent_id.inode != 1 else 2
	got, err = observe_held_file(f.parent, f.file, request, {})
	expect_held_refusal(t, &got, err, .Identity)

	// Darwin devfs provides a distinct real volume without mounting a fixture.
	dev := posix.open("/dev", {.DIRECTORY, .NOFOLLOW, .NONBLOCK, .CLOEXEC})
	if !testing.expect(t, dev >= 0) do return
	defer testing.expect_value(t, posix.close(dev), posix.result.OK)
	stat: posix.stat_t
	if !testing.expect_value(t, posix.fstat(dev, &stat), posix.result.OK) do return
	request.parent_id = {u64(u32(stat.st_dev)), u64(stat.st_ino)}
	if !testing.expect(t, request.parent_id.device != f.request.parent_id.device) do return
	got, err = observe_held_file(dev, f.file, request, {})
	expect_held_refusal(t, &got, err, .Volume)
}

@(test)
held_file_refuses_same_length_rewrite_of_the_held_inode :: proc(t: ^testing.T) {
	f: Held_Fixture
	ready := held_fixture_init(t, &f)
	defer held_fixture_destroy(t, &f)
	if !ready do return
	before, measured := observe_held_file(f.parent, f.file, f.request, {})
	defer testing.expect_value(t, destroy_held_file(&before), Held_File_Error.None)
	if !testing.expect_value(t, measured, Held_File_Error.None) do return

	bytes := [3]u8{'x', 'y', 'z'}
	if !testing.expect_value(t, posix.pwrite(f.file, raw_data(bytes[:]), 3, 0), 3) do return
	f.request.expected = before.pin.content
	f.request.retain = true
	refused, why := observe_held_file(f.parent, f.file, f.request, context.allocator)
	expect_held_refusal(t, &refused, why, .Mismatch)
	f.request.expected = before.pin
	refused, why = observe_held_file(f.parent, f.file, f.request, context.allocator)
	expect_held_refusal(t, &refused, why, .Mismatch)

	f.request.expected = nil
	fresh, err := observe_held_file(f.parent, f.file, f.request, context.allocator)
	defer testing.expect_value(t, destroy_held_file(&fresh), Held_File_Error.None)
	testing.expect_value(t, err, Held_File_Error.None)
	testing.expect_value(t, fresh.pin.id, before.pin.id)
	testing.expect_value(t, string(fresh.bytes), "xyz")
	testing.expect(t, fresh.pin.content.digest != before.pin.content.digest)
}

@(private = "file")
Held_Alloc_Fault :: struct {
	backing: mem.Allocator,
	fd: posix.FD,
	length: posix.off_t, // Zero disables truncation.
	fail: bool,
	changed: bool,
	allocations, frees: int,
}

@(private = "file")
held_fault_allocator :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr,
	old_size: int, location := #caller_location,
) -> ([]u8, mem.Allocator_Error) {
	fault := cast(^Held_Alloc_Fault)data
	if mode == .Alloc || mode == .Alloc_Non_Zeroed {
		fault.allocations += 1
		if fault.fail do return nil, .Out_Of_Memory
		if fault.length != 0 do fault.changed = posix.ftruncate(fault.fd, fault.length) == .OK
	}
	if mode == .Free do fault.frees += 1
	return fault.backing.procedure(fault.backing.data, mode, size, alignment, old_memory, old_size, location)
}

@(test)
held_file_refuses_growth_shrink_and_failed_allocation_without_output :: proc(t: ^testing.T) {
	f: Held_Fixture
	ready := held_fixture_init(t, &f)
	defer held_fixture_destroy(t, &f)
	if !ready do return
	f.request.retain = true
	// lifetime: Each allocator borrows fault until its synchronous call returns.
	fault := Held_Alloc_Fault{backing = context.allocator, fd = f.file, fail = true}
	allocator := mem.Allocator{held_fault_allocator, &fault}
	refused, why := observe_held_file(f.parent, f.file, f.request, allocator)
	expect_held_refusal(t, &refused, why, .Allocation)
	testing.expect_value(t, fault.allocations, 1)
	testing.expect_value(t, fault.frees, 0)
	changed_lengths := [?]posix.off_t{4, 1}
	for length in changed_lengths {
		if !testing.expect_value(t, posix.ftruncate(f.file, 3), posix.result.OK) do return
		fault = {backing = context.allocator, fd = f.file, length = length}
		refused, why = observe_held_file(f.parent, f.file, f.request, allocator)
		expect_held_refusal(t, &refused, why, .Identity)
		testing.expect(t, fault.changed)
		testing.expect_value(t, fault.allocations, 1)
		testing.expect_value(t, fault.frees, 1)
	}
	// Use an actual write-only descriptor to reach a pread error on the same inode.
	write_only := posix.openat(f.parent, HELD_FIXTURE_LEAF, {.WRONLY, .CLOEXEC, .NOFOLLOW})
	if !testing.expect(t, write_only >= 0) do return
	defer testing.expect_value(t, posix.close(write_only), posix.result.OK)
	refused, why = observe_held_file(f.parent, write_only, f.request, context.allocator)
	expect_held_refusal(t, &refused, why, .IO)
}

@(private = "file")
held_fail_closedir :: proc "c" (dir: posix.DIR) -> posix.result {
	// This test owns the real enumeration and releases it before reporting the fault.
	closed := posix.closedir(dir)
	return posix.result(-1) if closed == .OK else closed
}

@(test)
held_file_directory_close_failure_overrides_a_found_entry :: proc(t: ^testing.T) {
	f: Held_Fixture
	ready := held_fixture_init(t, &f)
	defer held_fixture_destroy(t, &f)
	if !ready do return
	s: posix.stat_t
	if !testing.expect_value(t, posix.fstat(f.file, &s), posix.result.OK) do return
	testing.expect_value(t, held_file_exact_entry(f.parent, HELD_FIXTURE_LEAF, u64(s.st_ino), posix.closedir), Held_File_Error.None)
	testing.expect_value(t, held_file_exact_entry(f.parent, HELD_FIXTURE_LEAF, u64(s.st_ino), held_fail_closedir), Held_File_Error.Cleanup)
}

foreign import held_fixture_libc "system:c"
@(default_calling_convention = "c")
foreign held_fixture_libc {
	@(private, link_name = "fsetxattr")
	held_fixture_setxattr :: proc(fd: i32, name: cstring, bytes: rawptr, count: uint, offset: u32, flags: i32) -> i32 ---
	@(private, link_name = "fremovexattr")
	held_fixture_removexattr :: proc(fd: i32, name: cstring, flags: i32) -> i32 ---
	@(private, link_name = "acl_from_text")
	held_fixture_acl_parse :: proc(text: cstring) -> rawptr ---
	@(private, link_name = "acl_set_fd_np")
	held_fixture_acl_set :: proc(fd: i32, acl: rawptr, acl_type: i32) -> i32 ---
}

@(test)
held_file_measures_only_the_selected_ticket_attribute :: proc(t: ^testing.T) {
	f: Held_Fixture
	ready := held_fixture_init(t, &f)
	defer held_fixture_destroy(t, &f)
	if !ready do return
	ticket :: "com.example.noko.fixture-ticket"
	other :: "com.example.noko.other"
	bytes := [6]u8{'t', 'i', 'c', 'k', 'e', 't'}
	digest := dd.Digest{
		0x14, 0x06, 0x94, 0x29, 0x15, 0x0a, 0xbc, 0xbf, 0x24, 0x4c, 0x4c, 0x2f, 0xb2, 0xc4, 0xc4, 0x6a,
		0x49, 0xc9, 0x3c, 0xa9, 0x45, 0x72, 0x63, 0xec, 0xd9, 0xeb, 0xb1, 0x76, 0xde, 0x3a, 0x58, 0xbb,
	}
	got, err := observe_held_file_with_ticket(f.parent, f.file, f.request, ticket, {})
	expect_held_refusal(t, &got, err, .Metadata)
	if !testing.expect_value(t, held_fixture_setxattr(i32(f.file), ticket, raw_data(bytes[:]), 6, 0, 0), 0) do return
	got, err = observe_held_file(f.parent, f.file, f.request, {})
	expect_held_refusal(t, &got, err, .Metadata)
	got, err = observe_held_file_with_ticket(f.parent, f.file, f.request, other, {})
	expect_held_refusal(t, &got, err, .Metadata)
	got, err = observe_held_file_with_ticket(f.parent, f.file, f.request, ticket + "\x00other", {})
	expect_held_refusal(t, &got, err, .Invalid)

	observed, observed_err := observe_held_file_with_ticket(f.parent, f.file, f.request, ticket, {})
	defer testing.expect_value(t, destroy_held_file(&observed), Held_File_Error.None)
	if !testing.expect_value(t, observed_err, Held_File_Error.None) do return
	testing.expect_value(t, observed.pin.ticket, Held_File_Content{6, digest})
	testing.expect_value(t, observed.pin.content, Held_File_Content{3, HELD_FIXTURE_DIGEST})
	request := f.request
	request.expected = observed.pin
	rechecked, rechecked_err := observe_held_file_with_ticket(f.parent, f.file, request, ticket, {})
	defer testing.expect_value(t, destroy_held_file(&rechecked), Held_File_Error.None)
	testing.expect_value(t, rechecked_err, Held_File_Error.None)
	testing.expect_value(t, rechecked.pin, observed.pin)

	if !testing.expect_value(t, held_fixture_setxattr(i32(f.file), other, raw_data(bytes[:]), 6, 0, 0), 0) do return
	got, err = observe_held_file_with_ticket(f.parent, f.file, f.request, ticket, {})
	expect_held_refusal(t, &got, err, .Metadata)
	if !testing.expect_value(t, held_fixture_removexattr(i32(f.file), other, 0), 0) do return
	bytes[0] = 'T'
	if !testing.expect_value(t, held_fixture_setxattr(i32(f.file), ticket, raw_data(bytes[:]), 6, 0, 0), 0) do return
	got, err = observe_held_file_with_ticket(f.parent, f.file, request, ticket, {})
	expect_held_refusal(t, &got, err, .Mismatch)
}

@(test)
held_file_refuses_an_extended_acl :: proc(t: ^testing.T) {
	f: Held_Fixture
	ready := held_fixture_init(t, &f)
	defer held_fixture_destroy(t, &f)
	if !ready do return
	acl := held_fixture_acl_parse("!#acl 1\ngroup:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:::allow:read\n")
	if !testing.expect(t, acl != nil) do return
	defer testing.expect_value(t, held_acl_free(acl), 0)
	if !testing.expect_value(t, held_fixture_acl_set(i32(f.file), acl, HELD_ACL_EXTENDED), 0) do return
	got, err := observe_held_file(f.parent, f.file, f.request, {})
	expect_held_refusal(t, &got, err, .Metadata)
}
