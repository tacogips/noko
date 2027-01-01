#+test
#+build darwin
#+vet explicit-allocators

package main

import "core:crypto/sha2"
import "core:mem"
import "core:sys/posix"
import dd "../../../odin/desktopdelivery"

@(private = "file")
MEASURE_READ_TRIES :: 8
@(private = "file")
MEASURE_READ_CHUNK :: 256 * 1024

// Indices within .Hold. Other sites are unindexed.
@(private = "file")
Measure_Read_Step :: enum { Before, Allocate, Data, EOF, After }

#assert(size_of(posix.stat_t) == 144)
#assert(offset_of(posix.stat_t, st_dev) == 0 && offset_of(posix.stat_t, st_mode) == 4)
#assert(offset_of(posix.stat_t, st_nlink) == 6 && offset_of(posix.stat_t, st_ino) == 8)
#assert(offset_of(posix.stat_t, st_uid) == 16 && offset_of(posix.stat_t, st_gid) == 20)
#assert(offset_of(posix.stat_t, st_mtim) == 48 && offset_of(posix.stat_t, st_ctim) == 64)
#assert(offset_of(posix.stat_t, st_birthtimespec) == 80 && offset_of(posix.stat_t, st_size) == 96)
#assert(offset_of(posix.stat_t, st_flags) == 116 && offset_of(posix.stat_t, st_gen) == 120)

// Caller holds the descriptor and its named route under custody, including
// both route checks around this operation. Caller supplies the tighter cap
// for the specific file and expected nonempty bytes, immutable for this call.
// Out must be zero and disjoint from status and expected. Success sets only
// present, stat, bytes and digest. Out owns the exact allocation, backed by
// allocator until measure_fixture_read_release with the same allocator.
// Keep the bytes pointer and length intact. Callers may borrow them until
// release. Failure leaves out unchanged. This call never moves or closes fd.
@(private)
measure_fixture_read :: proc(
	fd: posix.FD, expected: string, cap: int, allocator: mem.Allocator, out: ^FValue, status: ^FStatus,
) -> dd.Error {
	if status == nil ||
	   measure_read_overlap(status, size_of(FStatus), out, size_of(FValue)) ||
	   measure_read_overlap(status, size_of(FStatus), raw_data(expected), len(expected)) {
		return .Invalid
	}
	for prior in ([3]dd.Error{status.first.error, status.recheck.error, status.cleanup.error}) {
		if prior != .None {
			return prior
		}
	}
	if out == nil || fd < 0 || out^ != (FValue{}) || raw_data(out.bytes) != nil ||
	   measure_read_overlap(out, size_of(FValue), raw_data(expected), len(expected)) {
		return measure_read_fail(status, {.Inputs, -1, .Invalid, {}})
	}
	size := len(expected)
	if size <= 0 || cap < size || cap > dd.MAX_IMAGE_BYTES {
		return measure_read_fail(status, {.Inputs, -1, .Bounds, {}})
	}
	if raw_data(expected) == nil {
		return measure_read_fail(status, {.Inputs, -1, .Invalid, {}})
	}
	if allocator.procedure == nil {
		return measure_read_fail(status, {.Inputs, -1, .Allocation, {}})
	}

	before, err, why := measure_read_stat(fd)
	if err == .None {
		err = measure_read_shape(before, size, cap)
	}
	if err != .None {
		return measure_read_fail(status, {.Hold, int(Measure_Read_Step.Before), err, why})
	}

	storage, allocation := mem.alloc_bytes_non_zeroed(size, align_of(u8), allocator)
	if measure_read_overlap(raw_data(storage), max(1, len(storage)), raw_data(expected), size) ||
	   measure_read_overlap(raw_data(storage), max(1, len(storage)), out, size_of(FValue)) ||
	   measure_read_overlap(raw_data(storage), max(1, len(storage)), status, size_of(FStatus)) {
		// A broken allocator returned borrowed storage. It cannot be written or freed here.
		return measure_read_fail(status, {.Hold, int(Measure_Read_Step.Allocate), .Allocation, {}})
	}
	if allocation != nil || len(storage) != size || raw_data(storage) == nil {
		err = measure_read_fail(status, {.Hold, int(Measure_Read_Step.Allocate), .Allocation, {}})
		measure_read_free(storage, allocator, status)
		return err
	}

	issue := measure_read_exact(fd, storage)
	digest: dd.Digest
	if issue.error == .None {
		actual := transmute(string)storage
		digest = measure_read_digest(storage)
		if actual != expected || digest != measure_read_digest(transmute([]u8)expected) {
			issue = {.Compare, -1, .Pin, {}}
		}
	}
	if issue.error != .None {
		measure_read_fail(status, issue)
	}

	// Keep a failed custody recheck even if transfer or comparison failed first.
	after, recheck, recheck_errno := measure_read_stat(fd)
	if recheck == .None && after != before {
		recheck = .Identity
	}
	if recheck != .None {
		status.recheck = {.Hold, int(Measure_Read_Step.After), recheck, recheck_errno}
	}
	if issue.error != .None || recheck != .None {
		measure_read_free(storage, allocator, status)
		return issue.error if issue.error != .None else recheck
	}

	out^ = {present = true, stat = before, bytes = transmute(string)storage, digest = digest}
	return .None
}

// Only for an owning result of measure_fixture_read (or a zero slot). Release
// after the last borrower. Clear ownership before free and never retry it.
// Status retains any earlier issue and the first cleanup failure.
@(private)
measure_fixture_read_release :: proc(value: ^FValue, allocator: mem.Allocator, status: ^FStatus) -> dd.Error {
	if value == nil || status == nil ||
	   measure_read_overlap(value, size_of(FValue), status, size_of(FStatus)) ||
	   measure_read_overlap(raw_data(value.bytes), len(value.bytes), status, size_of(FStatus)) ||
	   measure_read_overlap(raw_data(value.bytes), len(value.bytes), value, size_of(FValue)) {
		return .Invalid
	}
	if value^ == (FValue{}) && raw_data(value.bytes) == nil {
		return .None
	}
	if !value.present || len(value.bytes) <= 0 || raw_data(value.bytes) == nil ||
	   allocator.procedure == nil {
		return .Invalid
	}
	storage := transmute([]u8)value.bytes
	value^ = {}
	return measure_read_free(storage, allocator, status)
}

@(private = "file")
measure_read_overlap :: proc(a: rawptr, a_size: int, b: rawptr, b_size: int) -> bool {
	if a == nil || b == nil || a_size <= 0 || b_size <= 0 {
		return false
	}
	first, second := uintptr(a), uintptr(b)
	if first <= second {
		return second - first < uintptr(a_size)
	}
	return first - second < uintptr(b_size)
}

@(private = "file")
measure_read_fail :: proc(status: ^FStatus, issue: FIssue) -> dd.Error {
	if status.first.error == .None {
		status.first = issue
	}
	return issue.error
}

@(private = "file")
measure_read_free :: proc(storage: []u8, allocator: mem.Allocator, status: ^FStatus) -> dd.Error {
	if raw_data(storage) == nil || mem.free_bytes(storage, allocator) == nil {
		return .None
	}
	if status.cleanup.error == .None {
		status.cleanup = {.Free, -1, .IO, {}}
	}
	return .IO
}

@(private = "file")
measure_read_stat :: proc(fd: posix.FD) -> (Retained_Stamp, dd.Error, posix.Errno) {
	why: posix.Errno
	for _ in 0 ..< MEASURE_READ_TRIES {
		s: posix.stat_t
		if posix.fstat(fd, &s) == .OK {
			// Retained_Stamp includes all stable fields and excludes access time.
			return {s.st_dev, s.st_ino, s.st_mode, s.st_uid, s.st_gid, s.st_nlink, s.st_size,
				s.st_mtim, s.st_ctim, s.st_birthtimespec, s.st_flags, s.st_gen}, .None, {}
		}
		why = posix.errno()
		if why != .EINTR {
			break
		}
	}
	return {}, .IO, why
}

@(private = "file")
measure_read_shape :: proc(stamp: Retained_Stamp, size, cap: int) -> dd.Error {
	if !posix.S_ISREG(stamp.mode) || stamp.dev == 0 || stamp.ino == 0 || stamp.links != 1 ||
	   stamp.uid != posix.geteuid() || stamp.flags != 0 {
		return .Identity
	}
	for time in ([3]posix.timespec{stamp.modified, stamp.changed, stamp.created}) {
		if time.tv_nsec < 0 || time.tv_nsec >= 1_000_000_000 {
			return .Identity
		}
	}
	if stamp.size < 0 || stamp.size > posix.off_t(cap) {
		return .Bounds
	}
	if stamp.size != posix.off_t(size) {
		return .Membership
	}
	return .None
}

@(private = "file")
measure_read_exact :: proc(fd: posix.FD, storage: []u8) -> FIssue {
	for offset := 0; offset < len(storage); {
		amount := min(len(storage) - offset, MEASURE_READ_CHUNK)
		count, err, why := measure_read_pread(fd, storage[offset:offset + amount], offset)
		if err != .None || count == 0 {
			return {.Hold, int(Measure_Read_Step.Data), .Membership if err == .None else err, why}
		}
		offset += count
	}
	extra: [1]u8
	count, err, why := measure_read_pread(fd, extra[:], len(storage))
	if err != .None || count != 0 {
		return {.Hold, int(Measure_Read_Step.EOF), .Membership if err == .None else err, why}
	}
	return {}
}

@(private = "file")
measure_read_pread :: proc(fd: posix.FD, bytes: []u8, offset: int) -> (int, dd.Error, posix.Errno) {
	why: posix.Errno
	for _ in 0 ..< MEASURE_READ_TRIES {
		count := posix.pread(fd, raw_data(bytes), uint(len(bytes)), posix.off_t(offset))
		if count >= 0 {
			if count > len(bytes) {
				return 0, .IO, {}
			}
			return int(count), .None, {}
		}
		why = posix.errno()
		if why != .EINTR {
			break
		}
	}
	return 0, .IO, why
}

@(private = "file")
measure_read_digest :: proc(bytes: []u8) -> (digest: dd.Digest) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, bytes)
	sha2.final(&ctx, digest[:])
	return
}
