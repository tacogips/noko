#+test
#+build darwin
#+vet explicit-allocators

package main

import "core:sys/posix"

@(private)
Measure_Census_Scan_Op :: enum {
	Get_FD, Get_FL, Stat, Offset,
}

@(private)
Measure_Census_Scan_Probe :: proc(
	data: rawptr, op: Measure_Census_Scan_Op, fd: posix.FD, info: ^posix.stat_t,
) -> (i64, posix.Errno)

@(private = "file")
MEASURE_CENSUS_SCAN_ATTEMPTS :: 8

// out borrows empty scratch, owns no descriptors, and is cleared on failure.
// A complete local observation still requires independent lineage and set checks.
@(private)
measure_census_scan :: proc(limits: CLimits, out: ^CTable) -> CIssue {
	return measure_census_scan_observe(
		limits, out, nil, measure_census_scan_native_limits, measure_census_scan_native_probe,
	)
}

@(private = "file")
measure_census_scan_native_limits :: proc(_: rawptr) -> (CLimits, CIssue) {
	raw: CLimits
	return measure_census_limits(&raw)
}

@(private = "file")
measure_census_scan_native_probe :: proc(
	_: rawptr, op: Measure_Census_Scan_Op, fd: posix.FD, info: ^posix.stat_t,
) -> (i64, posix.Errno) {
	value: i64
	switch op {
	case .Get_FD:
		value = i64(posix.fcntl(fd, .GETFD))
	case .Get_FL:
		value = i64(posix.fcntl(fd, .GETFL))
	case .Stat:
		value = i64(posix.fstat(fd, info))
	case .Offset:
		value = i64(posix.lseek(fd, 0, .CUR))
	}
	if value < 0 {
		return value, posix.errno()
	}
	return value, .NONE
}

@(private = "file")
measure_census_scan_retry :: proc(
	data: rawptr, probe: Measure_Census_Scan_Probe,
	op: Measure_Census_Scan_Op, fd: posix.FD, info: ^posix.stat_t,
) -> (i64, posix.Errno) {
	for _ in 0..<MEASURE_CENSUS_SCAN_ATTEMPTS {
		value, why := probe(data, op, fd, info)
		if value >= 0 || why != .EINTR {
			return value, why
		}
	}
	return -1, .EINTR
}

// The synthetic tests exercise this internal observer with local inputs.
// The scan entry above always supplies the fixed native calls.
@(private)
measure_census_scan_observe :: proc(
	limits: CLimits, out: ^CTable, data: rawptr,
	read_limits: proc(data: rawptr) -> (CLimits, CIssue), probe: Measure_Census_Scan_Probe,
) -> CIssue {
	invalid := CIssue{.Invalid, -1, .NONE}
	if out == nil {
		return invalid
	}
	if out.count != 0 {
		out^ = {}
		return invalid
	}
	for &slot in out.slots {
		if slot != {} {
			out^ = {}
			return invalid
		}
	}
	if _, issue := measure_census_normalize(limits); issue.site != .Complete {
		return issue
	}
	actual, issue := read_limits(data)
	if issue.site != .Complete {
		return issue
	}
	if actual != limits {
		return {.Drift, -1, .NONE}
	}

	// out is exclusive scratch until return. Roll back any incomplete observation
	// in place to avoid a second 4096-slot table on the stack.
	complete := false
	defer if !complete {
		out^ = {}
	}
	live := 0
	for i in 0..<len(out.slots) {
		fd := posix.FD(i) // The fixed table has 4096 entries.
		info: posix.stat_t
		fd_flags, fd_why := measure_census_scan_retry(data, probe, .Get_FD, fd, &info)
		if fd_flags == -1 && fd_why == .EBADF {
			continue
		}
		if fd_flags < 0 || fd_flags > i64(max(i32)) {
			return {.Query, fd, fd_why}
		}
		status, status_why := measure_census_scan_retry(data, probe, .Get_FL, fd, &info)
		if status < 0 || status > i64(max(i32)) {
			return {.Query, fd, status_why}
		}
		stat_result, stat_why := measure_census_scan_retry(data, probe, .Stat, fd, &info)
		if stat_result != 0 {
			return {.Query, fd, stat_why}
		}
		offset, offset_why := measure_census_scan_retry(data, probe, .Offset, fd, &info)
		if offset < 0 && (offset != -1 || offset_why != .ESPIPE) {
			return {.Query, fd, offset_why}
		}
		slot := CSlot{
			live = true, fd_flags = i32(fd_flags), status = i32(status),
			// Darwin dev_t is signed 32-bit. Preserve its native bits.
			dev = u64(u32(info.st_dev)), ino = u64(info.st_ino),
			rdev = u64(u32(info.st_rdev)), mode = u32(transmute(u16)info.st_mode),
			links = u64(info.st_nlink),
		}
		if offset >= 0 {
			slot.offset, slot.has_offset = offset, true
		}
		out.slots[i] = slot
		live += 1
	}

	out.count = live
	complete = true
	return {.Complete, -1, .NONE}
}
