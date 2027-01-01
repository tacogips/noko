#+test
#+build darwin
#+vet explicit-allocators

package main

import "core:encoding/hex"
import "core:slice"
import "core:sys/posix"
import "core:testing"
import dd "../../../odin/desktopdelivery"

foreign import measure_meta_libc "system:c"
@(default_calling_convention = "c")
foreign measure_meta_libc {
	@(private = "file", link_name = "flistxattr")
	measure_meta_list_call :: proc(fd: posix.FD, data: rawptr, size: uint, flags: i32) -> int ---
	@(private = "file", link_name = "fgetxattr")
	measure_meta_get_call :: proc(fd: posix.FD, name: cstring, data: rawptr, size: uint, position: u32, flags: i32) -> int ---
	@(private = "file", link_name = "acl_get_fd_np")
	measure_meta_acl_get :: proc(fd: posix.FD, kind: i32) -> rawptr ---
	@(private = "file", link_name = "acl_get_entry")
	measure_meta_acl_entry :: proc(acl: rawptr, selector: i32, entry: ^rawptr) -> i32 ---
	@(private = "file", link_name = "acl_free")
	measure_meta_acl_free :: proc(acl: rawptr) -> i32 ---
}

@(private = "file")
MEASURE_META_NAME :: "com.apple.provenance"
@(private = "file")
MEASURE_META_LIST_CAP :: len(MEASURE_META_NAME) + 1 + 128
@(private = "file")
MEASURE_META_CAP :: 4096
@(private = "file")
MEASURE_META_TRIES :: 8
@(private = "file")
MEASURE_META_ENOATTR :: posix.Errno(93)

@(private = "file")
Measure_Meta_Raw :: struct {
	present: bool,
	length: int,
	bytes: [MEASURE_META_CAP]u8,
}

// Match the LP64 Darwin fields used by the independent observation.
#assert(size_of(posix.stat_t) == 144 && align_of(posix.stat_t) == 8)
#assert(size_of(posix.dev_t) == 4 && size_of(posix.ino_t) == 8 && size_of(posix.nlink_t) == 2)
#assert(size_of(posix.timespec) == 16 && size_of(posix.off_t) == 8)
#assert(offset_of(posix.stat_t, st_ino) == 8 && offset_of(posix.stat_t, st_mtim) == 48)
#assert(offset_of(posix.stat_t, st_ctim) == 64 && offset_of(posix.stat_t, st_birthtimespec) == 80)
#assert(offset_of(posix.stat_t, st_size) == 96 && offset_of(posix.stat_t, st_flags) == 116)
#assert(offset_of(posix.stat_t, st_gen) == 120)

@(private = "file")
measure_meta_issue :: proc(error: dd.Error, why: posix.Errno = .NONE) -> FIssue {
	return {.Metadata, -1, error, why}
}

@(private = "file")
measure_meta_status_error :: proc(status: ^FStatus) -> dd.Error {
	if status.first.error != .None {
		return status.first.error
	}
	if status.recheck.error != .None {
		return status.recheck.error
	}
	return status.cleanup.error
}

@(private = "file")
measure_meta_stat_shape :: proc(s: ^posix.stat_t, uid: posix.uid_t) -> dd.Error {
	if s.st_dev == 0 || s.st_ino == 0 || s.st_nlink == 0 || s.st_size < 0 || s.st_uid != uid ||
	   !(posix.S_ISDIR(s.st_mode) || posix.S_ISREG(s.st_mode)) {
		return .Identity
	}
	for stamp in ([3]posix.timespec{s.st_mtim, s.st_ctim, s.st_birthtimespec}) {
		if stamp.tv_nsec < 0 || stamp.tv_nsec >= 1_000_000_000 {
			return .Identity
		}
	}
	return .None if s.st_flags == 0 else .Metadata
}

@(private = "file")
measure_meta_same_stat :: proc(a, b: ^posix.stat_t) -> bool {
	return a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_mode == b.st_mode &&
	       a.st_uid == b.st_uid && a.st_gid == b.st_gid && a.st_nlink == b.st_nlink &&
	       a.st_size == b.st_size && a.st_mtim == b.st_mtim && a.st_ctim == b.st_ctim &&
	       a.st_birthtimespec == b.st_birthtimespec && a.st_flags == b.st_flags && a.st_gen == b.st_gen
}

@(private = "file")
measure_meta_stat :: proc(fd: posix.FD, s: ^posix.stat_t) -> FIssue {
	for _ in 0 ..< MEASURE_META_TRIES {
		if posix.fstat(fd, s) == .OK {
			return {}
		}
		why := posix.errno()
		if why != .EINTR {
			return measure_meta_issue(.IO, why)
		}
	}
	return measure_meta_issue(.IO, .EINTR)
}

@(private = "file")
measure_meta_acl_result :: proc(result: i32, why: posix.Errno, has_entry: bool) -> FIssue {
	if result == -1 && why == .EINVAL && !has_entry {
		return {}
	}
	if result < 0 {
		return measure_meta_issue(.IO, why)
	}
	return measure_meta_issue(.Metadata)
}

@(private = "file")
measure_meta_no_acl :: proc(fd: posix.FD, cleanup: ^FIssue) -> FIssue {
	acl: rawptr
	for _ in 0 ..< MEASURE_META_TRIES {
		posix.errno(.NONE)
		acl = measure_meta_acl_get(fd, 0x100) // ACL_TYPE_EXTENDED
		if acl != nil {
			break
		}
		why := posix.errno()
		if why == .ENOENT {
			return {}
		}
		if why != .EINTR {
			return measure_meta_issue(.IO, why)
		}
	}
	if acl == nil {
		return measure_meta_issue(.IO, .EINTR)
	}

	entry: rawptr
	result: i32
	why: posix.Errno
	for _ in 0 ..< MEASURE_META_TRIES {
		entry = nil
		posix.errno(.NONE)
		result = measure_meta_acl_entry(acl, 0, &entry) // ACL_FIRST_ENTRY
		why = posix.errno()
		if result != -1 || why != .EINTR || entry != nil {
			break
		}
	}
	// Consume the ACL exactly once and retain both errors when both calls fail.
	posix.errno(.NONE)
	if measure_meta_acl_free(acl) != 0 {
		free_errno := posix.errno()
		if cleanup.error == .None {
			cleanup^ = {.Free, -1, .IO, free_errno}
		}
	}
	return measure_meta_acl_result(result, why, entry != nil)
}

@(private = "file")
measure_meta_list :: proc(fd: posix.FD, buf: []u8, flags: i32) -> (int, posix.Errno) {
	for _ in 0 ..< MEASURE_META_TRIES {
		n := measure_meta_list_call(fd, raw_data(buf), uint(len(buf)), flags)
		if n >= 0 {
			return n, .NONE
		}
		why := posix.errno()
		if n != -1 || why != .EINTR {
			return n, why
		}
	}
	return -1, .EINTR
}

@(private = "file")
measure_meta_get :: proc(fd: posix.FD, buf: []u8) -> (int, posix.Errno) {
	for _ in 0 ..< MEASURE_META_TRIES {
		n := measure_meta_get_call(fd, MEASURE_META_NAME, raw_data(buf), uint(len(buf)), 0, 0)
		if n >= 0 {
			return n, .NONE
		}
		why := posix.errno()
		if n != -1 || why != .EINTR {
			return n, why
		}
	}
	return -1, .EINTR
}

@(private = "file")
measure_meta_exact_count :: proc(observed: int, expected: int, why: posix.Errno) -> FIssue {
	if observed < 0 {
		return measure_meta_issue(.IO, why)
	}
	if observed != expected {
		return measure_meta_issue(.Stale)
	}
	return {}
}

@(private = "file")
measure_meta_list_presence :: proc(bytes: []u8) -> (bool, FIssue) {
	if len(bytes) == 0 {
		return false, {}
	}
	// With a one-name allowlist, only this complete byte string is legal.
	// This simultaneously rejects duplicates, empty names, bad framing and aliases.
	if string(bytes) == MEASURE_META_NAME + "\x00" {
		return true, {}
	}
	return false, measure_meta_issue(.Metadata)
}

@(private = "file")
measure_meta_read_namespace :: proc(fd: posix.FD, flags: i32) -> (bool, FIssue) {
	names: [MEASURE_META_LIST_CAP]u8
	n, why := measure_meta_list(fd, nil, flags)
	if n < 0 {
		return false, measure_meta_issue(.IO, why)
	}
	if n > len(names) {
		return false, measure_meta_issue(.Bounds)
	}
	// Use a nonzero buffer even for an empty list so growth is observable.
	got, read_errno := measure_meta_list(fd, names[:], flags)
	issue := measure_meta_exact_count(got, n, read_errno)
	if issue.error != .None {
		return false, issue
	}
	return measure_meta_list_presence(names[:n])
}

@(private = "file")
measure_meta_value_size :: proc(present: bool, size: int, why: posix.Errno) -> FIssue {
	if !present && size == -1 && why == MEASURE_META_ENOATTR {
		return {}
	}
	if size < 0 {
		if size == -1 && why == MEASURE_META_ENOATTR {
			return measure_meta_issue(.Stale, why)
		}
		return measure_meta_issue(.IO, why)
	}
	if !present {
		return measure_meta_issue(.Stale)
	}
	if size == 0 || size > MEASURE_META_CAP {
		return measure_meta_issue(.Bounds)
	}
	return {}
}

@(private = "file")
measure_meta_sample :: proc(fd: posix.FD, raw: ^Measure_Meta_Raw, cleanup: ^FIssue) -> FIssue {
	acl := measure_meta_no_acl(fd, cleanup)
	if acl.error != .None || cleanup.error != .None {
		return acl
	}
	ordinary, ordinary_issue := measure_meta_read_namespace(fd, 0)
	if ordinary_issue.error != .None {
		return ordinary_issue
	}
	visible, visible_issue := measure_meta_read_namespace(fd, 0x20) // XATTR_SHOWCOMPRESSION
	if visible_issue.error != .None {
		return visible_issue
	}
	if ordinary != visible {
		return measure_meta_issue(.Stale)
	}

	n, why := measure_meta_get(fd, nil)
	issue := measure_meta_value_size(ordinary, n, why)
	if issue.error != .None || !ordinary {
		return issue
	}
	got, read_errno := measure_meta_get(fd, raw.bytes[:n])
	issue = measure_meta_exact_count(got, n, read_errno)
	if issue.error != .None {
		return issue
	}
	again, size_errno := measure_meta_get(fd, nil)
	issue = measure_meta_exact_count(again, n, size_errno)
	if issue.error != .None {
		return issue
	}
	raw.present = true
	raw.length = n
	return {}
}

@(private = "file")
measure_meta_stamp :: proc(raw: ^Measure_Meta_Raw, out: ^FMeta) -> dd.Error {
	n := raw.length
	if !raw.present {
		if n != 0 || raw.bytes != {} {
			return .Metadata
		}
		out^ = {tag = 1}
		return .None
	}
	if n < 1 || n > len(raw.bytes) {
		return .Bounds
	}
	domain :: "NOKO-PROVENANCE\x00"
	preimage: [len(domain) + 4 + MEASURE_META_CAP]u8
	copy(preimage[:], domain)
	for i in 0 ..< 4 {
		preimage[len(domain) + i] = u8((u32(n) >> uint(8 * i)) & 0xff)
	}
	copy(preimage[len(domain) + 4:], raw.bytes[:n])
	digest := dd.digest_bytes(preimage[:len(domain) + 4 + n])
	if digest == {} {
		return .Metadata
	}
	stamp := FMeta{tag = 2, digest = digest, length = n}
	copy(stamp.raw[:], raw.bytes[:n])
	out^ = stamp
	return .None
}

@(private = "file")
measure_meta_compare_samples :: proc(first, second: ^Measure_Meta_Raw) -> FIssue {
	if first^ != second^ {
		return measure_meta_issue(.Stale)
	}
	return {}
}

// Borrow fd through both samples. Only publish to empty output after comparing
// complete raw observations and their brackets. The caller still owns fd.
@(private)
measure_fixture_meta :: proc(fd: posix.FD, out: ^FMeta, status: ^FStatus) -> dd.Error {
	if status == nil {
		return .Invalid
	}
	latched := measure_meta_status_error(status)
	if latched != .None {
		return latched
	}
	if fd < 0 || out == nil || out^ != {} {
		status.first = {.Inputs, -1, .Invalid, .NONE}
		return .Invalid
	}

	before: posix.stat_t
	status.first = measure_meta_stat(fd, &before)
	if status.first.error != .None {
		return status.first.error
	}
	shape := measure_meta_stat_shape(&before, posix.geteuid())
	if shape != .None {
		status.first = measure_meta_issue(shape)
		return shape
	}

	samples: [2]Measure_Meta_Raw
	for &sample, index in samples {
		issue := measure_meta_sample(fd, &sample, &status.cleanup)
		if index == 0 {
			status.first = issue
		} else {
			status.recheck = issue
		}
		// Complete the bracket even after a failed sample or ACL release.
		after: posix.stat_t
		bracket := measure_meta_stat(fd, &after)
		if bracket.error == .None && !measure_meta_same_stat(&before, &after) {
			bracket = measure_meta_issue(.Stale)
		}
		if status.recheck.error == .None {
			status.recheck = bracket
		}
		failed := measure_meta_status_error(status)
		if failed != .None {
			return failed
		}
	}

	status.recheck = measure_meta_compare_samples(&samples[0], &samples[1])
	if status.recheck.error != .None {
		return status.recheck.error
	}
	error := measure_meta_stamp(&samples[0], out)
	if error != .None {
		status.first = measure_meta_issue(error)
	}
	return error
}

// Private pure controls exercise the production predicates without substituting
// a successful syscall or publishing a synthetic descriptor observation.
@(test)
measure_meta_wire_boundaries :: proc(t: ^testing.T) {
	// Literal tag and digest bytes from the independently reviewed incoming/wire
	// absent-nodes.hex, provenance-1.hex and provenance-4096.hex.
	vectors := [?]string{
		"010000000000000000000000000000000000000000000000000000000000000000",
		"0260568eb59a5e4de9f0d7eac693a2470656d546d489801f64f3f68202c1314b9d",
		"0272c494605e7b1d6d70ac853f569083f1862fa7b723491ad7cda108ae2221a05d",
	}
	for n, i in ([3]int{0, 1, 4096}) {
		raw := Measure_Meta_Raw{present = n != 0, length = n}
		for j in 0 ..< n {
			raw.bytes[j] = u8(j % 256)
		}
		want: [33]u8
		decoded, ok := hex.decode_into_buffer(transmute([]u8)vectors[i], want[:])
		if !testing.expect(t, ok && len(decoded) == len(want)) {
			return
		}
		got: FMeta
		testing.expect_value(t, measure_meta_stamp(&raw, &got), dd.Error.None)
		testing.expect_value(t, got.tag, want[0])
		testing.expect(t, slice.equal(got.digest[:], want[1:]))
		testing.expect_value(t, got.length, n)
		testing.expect(t, got.raw == raw.bytes)
	}
}

@(test)
measure_meta_refuses_malformed_observations :: proc(t: ^testing.T) {
	for good in ([?]string{"", "com.apple.provenance\x00"}) {
		present, issue := measure_meta_list_presence(transmute([]u8)good)
		testing.expect_value(t, issue, FIssue{})
		testing.expect_value(t, present, good != "")
	}
	for bad in ([?]string{
		"\x00", "com.apple.provenance", "com.apple.provenance\x00\x00",
		"Com.apple.provenance\x00", "com.apple.provenance\x00com.apple.provenance\x00",
		"com.apple.provenance\x00com.apple.decmpfs\x00", "com.apple.decmpfs\x00",
		"com.apple.ResourceFork\x00", "com.apple.provenance\x00other",
	}) {
		present, issue := measure_meta_list_presence(transmute([]u8)bad)
		testing.expect(t, !present)
		testing.expect_value(t, issue, FIssue{.Metadata, -1, .Metadata, .NONE})
	}

	testing.expect_value(t, measure_meta_value_size(false, -1, MEASURE_META_ENOATTR), FIssue{})
	testing.expect_value(t, measure_meta_value_size(false, -1, .ENOENT), FIssue{.Metadata, -1, .IO, .ENOENT})
	testing.expect_value(t, measure_meta_value_size(false, 0, .NONE).error, dd.Error.Stale)
	testing.expect_value(t, measure_meta_value_size(true, -1, MEASURE_META_ENOATTR).errno, MEASURE_META_ENOATTR)
	for n in ([?]int{0, 4097}) {
		testing.expect_value(t, measure_meta_value_size(true, n, .NONE), FIssue{.Metadata, -1, .Bounds, .NONE})
		got: FMeta
		raw := Measure_Meta_Raw{present = true, length = n}
		testing.expect_value(t, measure_meta_stamp(&raw, &got), dd.Error.Bounds)
		testing.expect(t, got == {})
	}
	testing.expect_value(t, measure_meta_exact_count(1, 2, .NONE).error, dd.Error.Stale)
	testing.expect_value(t, measure_meta_exact_count(2, 1, .NONE).error, dd.Error.Stale)
	testing.expect_value(t, measure_meta_exact_count(-1, 1, .ERANGE), FIssue{.Metadata, -1, .IO, .ERANGE})
	testing.expect_value(t, measure_meta_acl_result(-1, .EINVAL, false), FIssue{})
	testing.expect_value(t, measure_meta_acl_result(-1, .EINVAL, true), FIssue{.Metadata, -1, .IO, .EINVAL})
	testing.expect_value(t, measure_meta_acl_result(0, .NONE, true).error, dd.Error.Metadata)
}

@(test)
measure_meta_compares_presence_length_and_raw :: proc(t: ^testing.T) {
	absent: Measure_Meta_Raw
	zero_byte := Measure_Meta_Raw{present = true, length = 1}
	testing.expect_value(t, measure_meta_compare_samples(&absent, &zero_byte).error, dd.Error.Stale)
	two_bytes := Measure_Meta_Raw{present = true, length = 2}
	testing.expect_value(t, measure_meta_compare_samples(&zero_byte, &two_bytes).error, dd.Error.Stale)
	full := Measure_Meta_Raw{present = true, length = 4096}
	other := full
	testing.expect_value(t, measure_meta_compare_samples(&full, &other), FIssue{})
	other.bytes[4095] = 0xff
	testing.expect_value(t, measure_meta_compare_samples(&full, &other).error, dd.Error.Stale)
}

@(test)
measure_meta_compares_full_stat_bracket :: proc(t: ^testing.T) {
	a := posix.stat_t{
		st_dev = -1, st_ino = 1, st_nlink = 1, st_mode = posix.S_IFREG | {.IRUSR, .IWUSR},
		st_mtim = {tv_sec = -2, tv_nsec = 999_999_999},
		st_ctim = {tv_sec = 3, tv_nsec = 4},
		st_birthtimespec = {tv_sec = 5, tv_nsec = 6},
	}
	testing.expect_value(t, measure_meta_stat_shape(&a, 0), dd.Error.None)
	b := a
	b.st_atim.tv_sec = 3
	testing.expect(t, measure_meta_same_stat(&a, &b))
	for field in 0 ..< 12 {
		b = a
		switch field {
		case 0: b.st_dev = 1
		case 1: b.st_ino += 1
		case 2: b.st_mode += {.IRGRP}
		case 3: b.st_uid += 1
		case 4: b.st_gid += 1
		case 5: b.st_nlink += 1
		case 6: b.st_size += 1
		case 7: b.st_mtim.tv_nsec -= 1
		case 8: b.st_ctim.tv_nsec += 1
		case 9: b.st_birthtimespec.tv_nsec += 1
		case 10: b.st_flags = 1
		case 11: b.st_gen = 1
		}
		testing.expectf(t, !measure_meta_same_stat(&a, &b), "stable stat field %d", field)
	}
	b = a
	b.st_ctim.tv_nsec = 1_000_000_000
	testing.expect_value(t, measure_meta_stat_shape(&b, 0), dd.Error.Identity)
	b = a
	b.st_flags = 1
	testing.expect_value(t, measure_meta_stat_shape(&b, 0), dd.Error.Metadata)
}
