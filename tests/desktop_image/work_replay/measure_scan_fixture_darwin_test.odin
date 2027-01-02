#+test
#+build darwin
#+vet explicit-allocators

package main

import "core:sys/posix"
import "core:testing"
import dd "../../../odin/desktopdelivery"

@(private = "file")
Measure_Scan_Test_Dir :: struct {
	path: [1024]u8,
	fd: posix.FD,
	created: bool,
	stream: posix.DIR,
}

@(private = "file")
measure_scan_test_open :: proc(t: ^testing.T, fixture: ^Measure_Scan_Test_Dir) -> bool {
	fixture.fd = -1
	tmp := posix.getenv("TMPDIR")
	if !testing.expect(t, tmp != nil, "Use the coordinator's private TMPDIR") {
		return false
	}
	base := string(tmp)
	suffix :: "/noko-measure-scan.XXXXXXXX"
	if !testing.expect(t, len(base) > 0 && len(base) < len(fixture.path) - len(suffix)) {
		return false
	}
	copy(fixture.path[:], base)
	copy(fixture.path[len(base):], suffix)
	path := posix.mkdtemp(raw_data(fixture.path[:]))
	if !testing.expect(t, path != nil) {
		return false
	}
	fixture.created = true
	fixture.fd = posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	return testing.expect(t, fixture.fd >= 0)
}

@(private = "file")
measure_scan_test_drop :: proc(t: ^testing.T, fixture: ^Measure_Scan_Test_Dir) {
	if fixture.fd >= 0 {
		for leaf in ([?]cstring{"z", "alpha", "A", "☃", "extra", "Target", "link"}) {
			result := posix.unlinkat(fixture.fd, leaf, {.REMOVEDIR} if leaf == "Target" else {})
			testing.expect(t, result == .OK || posix.errno() == .ENOENT)
		}
		if fixture.stream != nil {
			testing.expect_value(t, posix.closedir(fixture.stream), posix.result.OK)
		} else {
			testing.expect_value(t, posix.close(fixture.fd), posix.result.OK)
		}
	}
	if fixture.created {
		testing.expect_value(t, posix.rmdir(cstring(raw_data(fixture.path[:]))), posix.result.OK)
	}
}

@(private = "file")
measure_scan_test_file :: proc(t: ^testing.T, fd: posix.FD, leaf: cstring) -> bool {
	child := posix.openat(fd, leaf, {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
	if !testing.expect(t, child >= 0) {
		return false
	}
	return testing.expect_value(t, posix.close(child), posix.result.OK)
}

// Under the coordinator's single-threaded test run, openat returns the
// first free slot. Each scan acquires at most one descriptor.
@(private = "file")
measure_scan_test_vacancy :: proc(t: ^testing.T, fd: posix.FD) -> posix.FD {
	probe := posix.openat(fd, ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, probe >= 0) {
		return -1
	}
	if !testing.expect_value(t, posix.close(probe), posix.result.OK) {
		return -1
	}
	return probe
}

@(private = "file")
measure_scan_test_custody :: proc(t: ^testing.T, fd, vacancy: posix.FD, offset: posix.off_t) {
	testing.expect_value(t, posix.fcntl(fd, .GETFD), posix.FD_CLOEXEC)
	testing.expect_value(t, posix.lseek(fd, 0, .CUR), offset)
	probe := posix.fcntl(vacancy, .GETFD)
	why := posix.errno()
	testing.expect_value(t, probe, -1)
	testing.expect_value(t, why, posix.Errno.EBADF)
}

@(test)
work_measure_scan_complete_sorted_and_bounded :: proc(t: ^testing.T) {
	fixture: Measure_Scan_Test_Dir
	opened := measure_scan_test_open(t, &fixture)
	defer measure_scan_test_drop(t, &fixture)
	if !opened {
		return
	}
	fd := fixture.fd
	out: FNames
	status: FStatus
	posix.set_errno(.EIO)
	testing.expect_value(t, measure_fixture_scan(fd, &out, &status), dd.Error.None)
	testing.expect_value(t, out, FNames{})
	testing.expect_value(t, status, FStatus{})

	for leaf in ([?]cstring{"☃", "z", "alpha", "A"}) {
		if !measure_scan_test_file(t, fd, leaf) {
			return
		}
	}
	// Prime the borrowed description through libc. The scan must still see
	// all entries from the start and leave the borrowed kernel offset alone.
	fixture.stream = posix.fdopendir(fd)
	if !testing.expect(t, fixture.stream != nil) {
		return
	}
	if !testing.expect(t, posix.readdir(fixture.stream) != nil) {
		return
	}
	offset := posix.lseek(fd, 0, .CUR)
	vacancy := measure_scan_test_vacancy(t, fd)
	if !testing.expect(t, offset > 0 && vacancy >= 0) {
		return
	}
	if !testing.expect_value(t, measure_fixture_scan(fd, &out, &status), dd.Error.None) {
		return
	}
	want: FNames
	want.count = 4
	for name, i in ([?]string{"A", "alpha", "z", "☃"}) {
		want.lengths[i] = len(name)
		copy(want.names[i][:], name)
	}
	testing.expect_value(t, out, want)
	testing.expect_value(t, status, FStatus{})
	measure_scan_test_custody(t, fd, vacancy, offset)

	if !measure_scan_test_file(t, fd, "extra") {
		return
	}
	testing.expect_value(t, measure_fixture_scan(fd, &out, &status), dd.Error.Invalid)
	testing.expect_value(t, out, want)
	testing.expect_value(t, status.first, FIssue{.Inputs, -1, .Invalid, .NONE})

	out, status = {}, {}
	testing.expect_value(t, measure_fixture_scan(fd, &out, &status), dd.Error.Membership)
	testing.expect_value(t, out, FNames{})
	testing.expect_value(t, status.first, FIssue{.Listing, 4, .Membership, .NONE})
	testing.expect_value(t, status.cleanup, FIssue{})
	measure_scan_test_custody(t, fd, vacancy, offset)
}

@(test)
work_measure_scan_anchor_exact_nofollow :: proc(t: ^testing.T) {
	fixture: Measure_Scan_Test_Dir
	opened := measure_scan_test_open(t, &fixture)
	defer measure_scan_test_drop(t, &fixture)
	if !opened {
		return
	}
	fd := fixture.fd
	if !testing.expect_value(t, posix.mkdirat(fd, "Target", posix.S_IRWXU), posix.result.OK) {
		return
	}
	for leaf in ([?]cstring{"A", "alpha", "z", "extra"}) {
		if !measure_scan_test_file(t, fd, leaf) {
			return
		}
	}
	if !testing.expect_value(t, posix.symlinkat("Target", fd, "link"), posix.result.OK) {
		return
	}
	info: posix.stat_t
	if !testing.expect_value(t, posix.fstatat(fd, "Target", &info, {.SYMLINK_NOFOLLOW}), posix.result.OK) {
		return
	}
	inode := u64(info.st_ino)
	offset := posix.lseek(fd, 0, .CUR)
	vacancy := measure_scan_test_vacancy(t, fd)
	if !testing.expect(t, offset >= 0 && vacancy >= 0) {
		return
	}
	status: FStatus
	testing.expect_value(t, measure_fixture_spelling(fd, "Target", inode, &status), dd.Error.None)
	testing.expect_value(t, status, FStatus{})
	measure_scan_test_custody(t, fd, vacancy, offset)

	for missing in ([?]string{"target", "missing"}) {
		status = {}
		testing.expect_value(t, measure_fixture_spelling(fd, missing, inode, &status), dd.Error.Membership)
		testing.expect_value(t, status.first, FIssue{.Route, -1, .Membership, .NONE})
		testing.expect_value(t, status.cleanup, FIssue{})
		measure_scan_test_custody(t, fd, vacancy, offset)
	}
	status = {}
	testing.expect_value(t, measure_fixture_spelling(fd, "link", inode, &status), dd.Error.Identity)
	testing.expect_value(t, status.first.site, FSite.Route)
	testing.expect_value(t, status.first.errno, posix.Errno.NONE)
	testing.expect_value(t, status.cleanup, FIssue{})
	measure_scan_test_custody(t, fd, vacancy, offset)
	first := status.first
	testing.expect_value(t, measure_fixture_spelling(fd, "Target", inode, &status), dd.Error.Identity)
	testing.expect_value(t, status.first, first)

	if !testing.expect_value(t, posix.fstatat(fd, "link", &info, {.SYMLINK_NOFOLLOW}), posix.result.OK) {
		return
	}
	status = {}
	testing.expect_value(t, measure_fixture_spelling(fd, "link", u64(info.st_ino), &status), dd.Error.None)
	testing.expect_value(t, status, FStatus{})
	measure_scan_test_custody(t, fd, vacancy, offset)
}

@(test)
work_measure_scan_rejects_invalid_inputs :: proc(t: ^testing.T) {
	status: FStatus
	out: FNames
	testing.expect_value(t, measure_fixture_scan(-1, &out, nil), dd.Error.Invalid)
	testing.expect_value(t, measure_fixture_scan(-1, nil, &status), dd.Error.Invalid)
	testing.expect_value(t, status.first, FIssue{.Inputs, -1, .Invalid, .NONE})
	testing.expect_value(t, out, FNames{})

	fixture: Measure_Scan_Test_Dir
	opened := measure_scan_test_open(t, &fixture)
	defer measure_scan_test_drop(t, &fixture)
	if !opened {
		return
	}
	fd := fixture.fd
	for name in ([?]string{"", ".", "..", "a/b", "a\x00b", "\xff", "a\u0085"}) {
		status = {}
		testing.expect_value(t, measure_fixture_spelling(fd, name, 1, &status), dd.Error.Invalid)
		testing.expect_value(t, status.first, FIssue{.Inputs, -1, .Invalid, .NONE})
	}
	status = {}
	testing.expect_value(t, measure_fixture_spelling(fd, "A", 0, &status), dd.Error.Invalid)
	testing.expect_value(t, measure_fixture_spelling(fd, "A", 1, nil), dd.Error.Invalid)
	testing.expect_value(t, status.first, FIssue{.Inputs, -1, .Invalid, .NONE})

	if !measure_scan_test_file(t, fd, "A") {
		return
	}
	file := posix.openat(fd, "A", {.NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, file >= 0) {
		return
	}
	status = {}
	testing.expect_value(t, measure_fixture_scan(file, &out, &status), dd.Error.Identity)
	testing.expect_value(t, status.first, FIssue{.Listing, -1, .Identity, .NONE})
	testing.expect_value(t, status.cleanup, FIssue{})
	testing.expect_value(t, out, FNames{})
	testing.expect_value(t, posix.fcntl(file, .GETFD), posix.FD_CLOEXEC)
	if !testing.expect_value(t, posix.close(file), posix.result.OK) {
		return
	}
	status = {}
	testing.expect_value(t, measure_fixture_scan(file, &out, &status), dd.Error.IO)
	testing.expect_value(t, status.first, FIssue{.Listing, -1, .IO, .EBADF})
	testing.expect_value(t, status.cleanup, FIssue{})
	testing.expect_value(t, out, FNames{})
}

@(test)
work_measure_scan_malformed_dirents :: proc(t: ^testing.T) {
	name_offset :: int(offset_of(posix.dirent, d_name))
	dots: [2]bool
	valid: posix.dirent
	valid.d_ino = 11
	valid.d_reclen = u16((name_offset + 3 + 3) &~ 3)
	valid.d_namelen = 2
	valid.d_name[0], valid.d_name[1] = 'x', 'y'

	for i in 0 ..< 10 {
		entry := valid
		want := dd.Error.Membership
		switch i {
		case 0: entry.d_namelen = 0
		case 1: entry.d_namelen = 256
		case 2: entry.d_namelen = max(u16)
		case 3: entry.d_reclen = u16((name_offset + 2) &~ 3)
		case 4: entry.d_reclen = size_of(posix.dirent) + 1
		case 5: entry.d_name[2] = 'z'
		case 6: entry.d_name[1] = 0
		case 7: entry.d_name[1] = '/'
		case 8:
			entry.d_ino = 0
			want = .Identity
		case 9: entry.d_reclen += 1
		}
		name, err := measure_scan_decode_entry(&entry, &dots)
		testing.expect_value(t, name, "")
		testing.expect_value(t, err, want)
		testing.expect_value(t, dots, [2]bool{})
	}

	for length in 1 ..= 2 {
		entry := valid
		entry.d_namelen = u16(length)
		entry.d_reclen = u16((name_offset + length + 1 + 3) &~ 3)
		entry.d_name[0], entry.d_name[1] = '.', '.' if length == 2 else 0
		name, err := measure_scan_decode_entry(&entry, &dots)
		testing.expect_value(t, name, "")
		testing.expect_value(t, err, dd.Error.None)
		name, err = measure_scan_decode_entry(&entry, &dots)
		testing.expect_value(t, name, "")
		testing.expect_value(t, err, dd.Error.Membership)
	}

	entry := valid
	entry.d_namelen = 255
	entry.d_reclen = u16((name_offset + 256 + 3) &~ 3)
	for i in 0 ..< 255 {
		entry.d_name[i] = 'q'
	}
	name, err := measure_scan_decode_entry(&entry, &dots)
	testing.expect_value(t, err, dd.Error.None)
	testing.expect_value(t, len(name), 255)

	listing: FNames
	testing.expect_value(t, measure_scan_insert(&listing, name), dd.Error.None)
	saved := listing
	testing.expect_value(t, measure_scan_insert(&listing, name), dd.Error.Membership)
	testing.expect_value(t, listing, saved)
}
