#+test
#+build darwin
#+vet explicit-allocators

package main

import "core:log"
import "core:slice"
import "core:sys/posix"
import "core:testing"
import dd "../../../odin/desktopdelivery"

foreign import measure_meta_fixture_libc "system:c"
@(default_calling_convention = "c")
foreign measure_meta_fixture_libc {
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
	testing.expectf(t, error == expected && status.first == FIssue{.Metadata, -1, expected, .NONE},
		"metadata refusal expected %v, returned %v, status %v", expected, error, status)
	testing.expect_value(t, status.recheck, FIssue{})
	testing.expect_value(t, status.cleanup, FIssue{})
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
	for fd in ([2]posix.FD{disk.file, disk.dir}) {
		status = {}
		testing.expect_value(t, measure_fixture_meta(fd, nil, &status), dd.Error.Invalid)
		testing.expect_value(t, status.first, FIssue{.Inputs, -1, .Invalid, .NONE})

		status = {}
		out = {}
		got := measure_fixture_meta(fd, &out, &status)
		if !testing.expectf(t, got == .None && status == {}, "fresh object returned %v, status %v", got, status) {
			return
		}
		testing.expect(t, out == FMeta{tag = 1})
		testing.expect_value(t, measure_fixture_meta(fd, &out, &status), dd.Error.Invalid)
		testing.expect_value(t, status.first, FIssue{.Inputs, -1, .Invalid, .NONE})
		testing.expect(t, out == FMeta{tag = 1})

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

	result = measure_meta_fixture_flags(disk.file, 1) // UF_NODUMP
	if !testing.expectf(t, result == 0, "set UF_NODUMP errno %v", posix.errno()) {
		return
	}
	measure_meta_fixture_refuse(t, disk.file, .Metadata)
	result = measure_meta_fixture_flags(disk.file, 0)
	if !testing.expectf(t, result == 0, "clear UF_NODUMP errno %v", posix.errno()) {
		return
	}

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
	disk := Measure_Meta_Fixture_Disk{dir = -1, file = -1}
	defer measure_meta_fixture_close(t, &disk)
	if !measure_meta_fixture_open(t, &disk) {
		return
	}
	name :: "com.apple.provenance"
	bytes: [4097]u8
	for &b, i in bytes {
		b = u8(i % 256)
	}
	for n, i in ([?]int{1, 4096, 0, 4097}) {
		result := measure_meta_fixture_set(disk.file, name, raw_data(bytes[:]), uint(n), 0, 0)
		why := posix.errno()
		// Darwin can reserve this attribute for the system. The literal and
		// size controls remain mandatory even when the host refuses setup.
		if i == 0 && result == -1 &&
		   (why == .EPERM || why == .EACCES || why == .ENOTSUP || why == .EOPNOTSUPP) {
			log.warnf("Fixture host refused provenance setup (%v)", why)
			return
		}
		if !testing.expectf(t, result == 0, "set %d-byte fixture provenance errno %v", n, why) {
			return
		}
		if n == 0 || n == 4097 {
			measure_meta_fixture_refuse(t, disk.file, .Bounds)
			continue
		}
		meta: FMeta
		status: FStatus
		error := measure_fixture_meta(disk.file, &meta, &status)
		testing.expectf(t, error == .None && status == {}, "metadata returned %v, status %v", error, status)
		testing.expect_value(t, meta.tag, u8(2))
		testing.expect_value(t, meta.length, n)
		testing.expect(t, slice.equal(meta.raw[:n], bytes[:n]))
		testing.expect(t, meta.digest != {})
	}
}
