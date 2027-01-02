#+test
#+build darwin
#+vet explicit-allocators

package main

import "core:crypto/sha2"
import "core:log"
import "core:slice"
import "core:sys/posix"
import "core:testing"
import dd "../../../odin/desktopdelivery"

foreign import measure_meta_fixture_libc "system:c"
@(default_calling_convention = "c")
foreign measure_meta_fixture_libc {
	@(private = "file", link_name = "flistxattr")
	measure_meta_fixture_list :: proc(fd: posix.FD, data: rawptr, size: uint, flags: i32) -> int ---
	@(private = "file", link_name = "fgetxattr")
	measure_meta_fixture_get :: proc(fd: posix.FD, name: cstring, data: rawptr, size: uint, position: u32, flags: i32) -> int ---
	@(private = "file", link_name = "fsetxattr")
	measure_meta_fixture_set :: proc(fd: posix.FD, name: cstring, data: rawptr, size: uint, position: u32, flags: i32) -> i32 ---
	@(private = "file", link_name = "fremovexattr")
	measure_meta_fixture_remove :: proc(fd: posix.FD, name: cstring, flags: i32) -> i32 ---
	@(private = "file", link_name = "fchflags")
	measure_meta_fixture_flags :: proc(fd: posix.FD, flags: u32) -> i32 ---
	@(private = "file", link_name = "acl_from_text")
	measure_meta_fixture_acl_parse :: proc(text: cstring) -> rawptr ---
	@(private = "file", link_name = "acl_set_fd_np")
	measure_meta_fixture_acl_set :: proc(fd: posix.FD, acl: rawptr, kind: i32) -> i32 ---
	@(private = "file", link_name = "acl_free")
	measure_meta_fixture_acl_free :: proc(acl: rawptr) -> i32 ---
}

@(private = "file")
FIXTURE_PROVENANCE :: "com.apple.provenance"

@(private = "file")
Measure_Meta_Fixture_Value :: struct {
	length: int, // -1 only for ENOATTR with an empty namespace.
	bytes: [4097]u8,
}

// Read a private fixture directly, with room for the oversize test value.
// Require exact agreement between the value read and both namespace views.
@(private = "file")
measure_meta_fixture_read :: proc(t: ^testing.T, fd: posix.FD) -> (Measure_Meta_Fixture_Value, bool) {
	value: Measure_Meta_Fixture_Value
	posix.errno(.NONE)
	value.length = measure_meta_fixture_get(fd, FIXTURE_PROVENANCE,
		raw_data(value.bytes[:]), uint(len(value.bytes)), 0, 0)
	read_errno := posix.errno()
	if !testing.expectf(t,
		(value.length == -1 && read_errno == posix.Errno(93)) || // Darwin ENOATTR
		(0 <= value.length && value.length <= len(value.bytes)),
		"raw fgetxattr returned %d, errno %v", value.length, read_errno) {
		return {}, false
	}
	expected_list := ""
	if value.length >= 0 {
		expected_list = FIXTURE_PROVENANCE + "\x00"
	}
	for flags in ([2]i32{0, 0x20}) { // Include the compression namespace.
		names: [256]u8
		posix.errno(.NONE)
		count := measure_meta_fixture_list(fd, raw_data(names[:]), uint(len(names)), flags)
		list_errno := posix.errno()
		if !testing.expectf(t, count == len(expected_list),
			"raw flistxattr flags %d returned %d, expected %d, errno %v",
			flags, count, len(expected_list), list_errno) {
			return {}, false
		}
		if !testing.expectf(t, string(names[:count]) == expected_list,
			"unexpected raw xattr names with flags %d: %q", flags, string(names[:count])) {
			return {}, false
		}
	}
	return value, true
}

// Encode the independently read bytes using the wire domain and a little-endian
// length. The software wire tests separately pin this format with golden literals.
@(private = "file")
measure_meta_fixture_expected :: proc(t: ^testing.T, value: ^Measure_Meta_Fixture_Value) -> (FMeta, bool) {
	if value.length == -1 {
		return FMeta{tag = 1}, true
	}
	want := FMeta{tag = 2, length = value.length}
	if !testing.expectf(t, 1 <= value.length && value.length <= len(want.raw),
		"expected valid fixture provenance, observed %d bytes", value.length) {
		return {}, false
	}
	length_bytes := transmute([4]u8)u32le(value.length)
	raw := value.bytes[:value.length]
	copy(want.raw[:], raw)
	hash: sha2.Context_256
	domain: string : "NOKO-PROVENANCE\x00"
	sha2.init_256(&hash)
	sha2.update(&hash, transmute([]u8)domain)
	sha2.update(&hash, length_bytes[:])
	sha2.update(&hash, raw)
	sha2.final(&hash, want.digest[:])
	return want, true
}

@(private = "file")
measure_meta_fixture_expect :: proc(t: ^testing.T, fd: posix.FD, want: ^FMeta) {
	got: FMeta
	status: FStatus
	error := measure_fixture_meta(fd, &got, &status)
	testing.expectf(t, error == .None && status == {}, "metadata returned %v, status %v", error, status)
	testing.expectf(t, got == want^,
		"FMeta differs from raw observation (tag %d/%d, length %d/%d, digest %x/%x, raw equal %v)",
		got.tag, want.tag, got.length, want.length, got.digest, want.digest, got.raw == want.raw)
}

@(private = "file")
Measure_Meta_Fixture_Disk :: struct {
	path: [1024]u8,
	created: bool,
	dir, file: posix.FD,
}

@(private = "file")
measure_meta_fixture_open :: proc(t: ^testing.T, disk: ^Measure_Meta_Fixture_Disk) -> bool {
	tmp := posix.getenv("TMPDIR")
	if !testing.expect(t, tmp != nil, "Use the coordinator's private TMPDIR") {
		return false
	}
	base := string(tmp)
	suffix :: "/noko measure metadata.XXXXXXXX"
	if !testing.expect(t, len(base) > 0 && base[0] == '/' && len(base) < len(disk.path) - len(suffix)) {
		return false
	}
	copy(disk.path[:], base)
	copy(disk.path[len(base):], suffix)
	name := posix.mkdtemp(raw_data(disk.path[:]))
	if !testing.expectf(t, name != nil, "mkdtemp errno %v", posix.errno()) {
		return false
	}
	disk.created = true
	disk.dir = posix.open(name, {.DIRECTORY, .NOFOLLOW, .NONBLOCK, .CLOEXEC})
	if !testing.expectf(t, disk.dir >= 0, "open fixture directory errno %v", posix.errno()) {
		return false
	}
	disk.file = posix.openat(disk.dir, "node", {.RDWR, .CREAT, .EXCL, .NOFOLLOW, .NONBLOCK, .CLOEXEC},
		{.IRUSR, .IWUSR})
	return testing.expectf(t, disk.file >= 0, "create fixture file errno %v", posix.errno())
}

@(private = "file")
measure_meta_fixture_close :: proc(t: ^testing.T, disk: ^Measure_Meta_Fixture_Disk) {
	if disk.file >= 0 {
		closed := posix.close(disk.file)
		testing.expectf(t, closed == .OK, "close fixture file errno %v", posix.errno())
		removed := posix.unlinkat(disk.dir, "node", {})
		testing.expectf(t, removed == .OK, "unlink fixture file errno %v", posix.errno())
	}
	if disk.dir >= 0 {
		closed := posix.close(disk.dir)
		testing.expectf(t, closed == .OK, "close fixture directory errno %v", posix.errno())
	}
	if disk.created {
		removed := posix.rmdir(cstring(raw_data(disk.path[:])))
		testing.expectf(t, removed == .OK, "rmdir fixture directory errno %v", posix.errno())
	}
}

@(private = "file")
measure_meta_fixture_refuse :: proc(t: ^testing.T, fd: posix.FD, expected: dd.Error) {
	meta: FMeta
	status: FStatus
	error := measure_fixture_meta(fd, &meta, &status)
	testing.expectf(t, error == expected && status == FStatus{first = {.Metadata, -1, expected, .NONE}},
		"metadata refusal expected %v, returned %v, status %v", expected, error, status)
	testing.expect(t, meta == {})
}

@(test)
measure_meta_fixture_inputs_and_absence :: proc(t: ^testing.T) {
	out: FMeta
	status: FStatus
	testing.expect_value(t, measure_fixture_meta(-1, &out, nil), dd.Error.Invalid)
	testing.expect_value(t, measure_fixture_meta(-1, &out, &status), dd.Error.Invalid)
	testing.expect_value(t, status.first, FIssue{.Inputs, -1, .Invalid, .NONE})
	testing.expect(t, out == {})
	bad_fd := posix.FD(max(i32))
	status = {}
	testing.expect_value(t, measure_fixture_meta(bad_fd, &out, &status), dd.Error.IO)
	testing.expect_value(t, status, FStatus{first = {.Metadata, -1, .IO, .EBADF}})
	testing.expect(t, out == {})

	disk := Measure_Meta_Fixture_Disk{dir = -1, file = -1}
	defer measure_meta_fixture_close(t, &disk)
	if !measure_meta_fixture_open(t, &disk) {
		return
	}
	for fd, index in ([2]posix.FD{disk.file, disk.dir}) {
		observed, read_ok := measure_meta_fixture_read(t, fd)
		if !read_ok {
			return
		}
		want, valid := measure_meta_fixture_expected(t, &observed)
		if !valid {
			return
		}
		status = {}
		testing.expect_value(t, measure_fixture_meta(fd, nil, &status), dd.Error.Invalid)
		testing.expect_value(t, status.first, FIssue{.Inputs, -1, .Invalid, .NONE})

		status = {}
		out = {}
		got := measure_fixture_meta(fd, &out, &status)
		if !testing.expectf(t, got == .None && status == {}, "fresh object returned %v, status %v", got, status) {
			return
		}
		testing.expect(t, out == want)
		if observed.length >= 0 {
			kind := "file" if index == 0 else "directory"
			log.warnf("Fresh %s has %d bytes of provenance. Native absence setup unavailable.", kind, observed.length)
		}
		testing.expect_value(t, measure_fixture_meta(fd, &out, &status), dd.Error.Invalid)
		testing.expect_value(t, status.first, FIssue{.Inputs, -1, .Invalid, .NONE})
		testing.expect(t, out == want)

		out = {}
		status = {
			first = {.Route, 3, .IO, .EACCES},
			recheck = {.Metadata, -1, .Stale, .NONE},
			cleanup = {.Free, -1, .IO, .EINTR},
		}
		saved := status
		testing.expect_value(t, measure_fixture_meta(fd, &out, &status), dd.Error.IO)
		testing.expect_value(t, status, saved)
		testing.expect(t, out == {})
	}
}

@(test)
measure_meta_fixture_rejects_xattr_flags_and_acl :: proc(t: ^testing.T) {
	disk := Measure_Meta_Fixture_Disk{dir = -1, file = -1}
	defer measure_meta_fixture_close(t, &disk)
	if !measure_meta_fixture_open(t, &disk) {
		return
	}
	baseline, read_ok := measure_meta_fixture_read(t, disk.file)
	if !read_ok {
		return
	}
	want, valid := measure_meta_fixture_expected(t, &baseline)
	if !valid {
		return
	}
	measure_meta_fixture_expect(t, disk.file, &want)
	value := u8(0xff)
	key :: "org.noko.fixture.metadata"
	result := measure_meta_fixture_set(disk.file, key, &value, 1, 0, 0)
	if !testing.expectf(t, result == 0, "set private xattr errno %v", posix.errno()) {
		return
	}
	measure_meta_fixture_refuse(t, disk.file, .Metadata)
	result = measure_meta_fixture_remove(disk.file, key, 0)
	if !testing.expectf(t, result == 0, "remove private xattr errno %v", posix.errno()) {
		return
	}
	measure_meta_fixture_expect(t, disk.file, &want)

	result = measure_meta_fixture_flags(disk.file, 1) // UF_NODUMP
	if !testing.expectf(t, result == 0, "set UF_NODUMP errno %v", posix.errno()) {
		return
	}
	measure_meta_fixture_refuse(t, disk.file, .Metadata)
	result = measure_meta_fixture_flags(disk.file, 0)
	if !testing.expectf(t, result == 0, "clear UF_NODUMP errno %v", posix.errno()) {
		return
	}
	measure_meta_fixture_expect(t, disk.file, &want)

	acl := measure_meta_fixture_acl_parse("!#acl 1\ngroup:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:::allow:read\n")
	if !testing.expectf(t, acl != nil, "parse fixture ACL errno %v", posix.errno()) {
		return
	}
	result = measure_meta_fixture_acl_set(disk.file, acl, 0x100)
	why := posix.errno()
	freed := measure_meta_fixture_acl_free(acl)
	testing.expectf(t, freed == 0, "free fixture ACL errno %v", posix.errno())
	if result == -1 && (why == .ENOTSUP || why == .EOPNOTSUPP) {
		log.warnf("Fixture filesystem does not support extended ACL setup (%v)", why)
		return
	}
	if testing.expectf(t, result == 0, "set fixture ACL errno %v", why) {
		measure_meta_fixture_refuse(t, disk.file, .Metadata)
	}
}

@(test)
measure_meta_fixture_reads_real_provenance_when_permitted :: proc(t: ^testing.T) {
	bytes: [4097]u8
	for &b, i in bytes {
		b = u8(i % 256)
	}
	for n in ([4]int{1, 4096, 0, 4097}) {
		measure_meta_fixture_write_case(t, &bytes, n)
	}
}

@(private = "file")
measure_meta_fixture_write_case :: proc(t: ^testing.T, bytes: ^[4097]u8, n: int) {
	disk := Measure_Meta_Fixture_Disk{dir = -1, file = -1}
	defer measure_meta_fixture_close(t, &disk)
	if !measure_meta_fixture_open(t, &disk) {
		return
	}
	before, read_ok := measure_meta_fixture_read(t, disk.file)
	if !read_ok {
		return
	}
	original, valid := measure_meta_fixture_expected(t, &before)
	if !valid {
		return
	}
	measure_meta_fixture_expect(t, disk.file, &original)

	requested := bytes[:n]
	// Supply a real buffer even for the zero-length write.
	posix.errno(.NONE)
	result := measure_meta_fixture_set(disk.file, FIXTURE_PROVENANCE, &bytes[0], uint(n), 0, 0)
	why := posix.errno()
	after, after_ok := measure_meta_fixture_read(t, disk.file)
	if !after_ok {
		return
	}
	denied := result == -1 && (why == .EPERM || why == .EACCES ||
		why == .ENOTSUP || why == .EOPNOTSUPP || (n >= 4096 && why == .E2BIG))
	if result == 0 && before != after && after.length == n && slice.equal(after.bytes[:n], requested) {
		log.infof("Native provenance setup stored the exact %d requested bytes.", n)
		if n == 0 || n > len(original.raw) {
			measure_meta_fixture_refuse(t, disk.file, .Bounds)
			return
		}
		want, ok := measure_meta_fixture_expected(t, &after)
		if ok {
			measure_meta_fixture_expect(t, disk.file, &want)
		}
		return
	}
	// A rejected write or a successful no-op on an existing system value
	// must preserve the complete observation. Any partial change fails.
	if !testing.expectf(t, (denied || (result == 0 && before.length >= 0)) && before == after,
		"set %d-byte provenance returned %d, errno %v, before/after lengths %d/%d, exact preservation %v",
		n, result, why, before.length, after.length, before == after) {
		return
	}
	measure_meta_fixture_expect(t, disk.file, &original)
	if denied {
		log.warnf("Native %d-byte provenance setup unavailable: fsetxattr denied (%v), original preserved.", n, why)
	} else {
		log.warnf("Native %d-byte provenance setup unavailable: fsetxattr reported success, original %d bytes preserved.",
			n, before.length)
	}
}
