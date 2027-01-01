#+test
#+build darwin
#+vet explicit-allocators

package main

import "core:sys/posix"

@(private)
CLimits :: struct {
	soft, hard: u64,
}

@(private)
CSite :: enum u8 {
	Invalid, Limit_Read, Limit_Range, Environment, Query, Set, Binding,
	Capacity, Drift, Release, Complete,
}

@(private)
CIssue :: struct {
	site: CSite,
	fd: posix.FD,
	errno: posix.Errno,
}

@(private)
CSlot :: struct {
	live: bool,
	fd_flags, status: i32,
	dev, ino, rdev: u64,
	mode: u32,
	links: u64,
	offset: i64,
	has_offset: bool,
}

@(private)
CTable :: struct {
	slots: [4096]CSlot,
	count: int,
}

// The entry owns the audit allocation. The tables record facts and own no fds.
@(private)
CAudit :: struct {
	raw, limits: CLimits,
	expected, observed: CTable,
	paths: [4]Measure_Root_Path,
	depth, required, peak: int,
	first, recheck, cleanup: CIssue,
	ready: bool,
}

@(private)
measure_census_normalize :: proc(raw: CLimits) -> (CLimits, CIssue) {
	infinity :: u64(posix.RLIM_INFINITY)
	if raw.soft == infinity || raw.hard == infinity ||
	   raw.soft == 0 || raw.soft > raw.hard || raw.hard > 4096 {
		return {}, {.Limit_Range, -1, .NONE}
	}
	return raw, {.Complete, -1, .NONE}
}

// raw borrows caller storage. Preserve the queried native pair on range failure.
@(private)
measure_census_limits :: proc(raw: ^CLimits) -> (CLimits, CIssue) {
	if raw == nil {
		return {}, {.Invalid, -1, .NONE}
	}
	raw^ = {}
	native: posix.rlimit
	if posix.getrlimit(.NOFILE, &native) != .OK {
		why := posix.errno()
		return {}, {.Limit_Read, -1, why}
	}
	raw^ = {u64(native.rlim_cur), u64(native.rlim_max)}
	return measure_census_normalize(raw^)
}

// D counts components, so / has depth zero and still uses one route fd.
@(private)
measure_census_need :: proc(depth: int) -> (int, CIssue) {
	if depth < 0 || depth > 511 {
		return 0, {.Capacity, -1, .NONE}
	}
	return depth + 71, {.Complete, -1, .NONE}
}

// occupied is the independently counted occupancy below soft. The startup
// caller must separately establish the exact inherited map and lineage.
@(private)
measure_census_headroom :: proc(limits: CLimits, occupied, depth: int) -> CIssue {
	usable, limit_issue := measure_census_normalize(limits)
	if limit_issue.site != .Complete {
		return limit_issue
	}
	required, need_issue := measure_census_need(depth)
	if need_issue.site != .Complete {
		return need_issue
	}
	soft := int(usable.soft)
	inherited :: 7
	if occupied != inherited || occupied > soft {
		return {.Capacity, -1, .NONE}
	}
	if soft - occupied < required - inherited {
		return {.Capacity, -1, .NONE}
	}
	return {.Complete, -1, .NONE}
}

@(private = "file")
measure_census_slot_valid :: proc(slot: CSlot) -> bool {
	if !slot.live {
		return slot == {}
	}
	return slot.ino != 0 && slot.mode & 0o170000 != 0 &&
	       (slot.offset >= 0 if slot.has_offset else slot.offset == 0)
}

// Both tables borrow independent evidence. Complete means local equality.
@(private)
measure_census_compare :: proc(expected, observed: ^CTable) -> CIssue {
	if expected == nil || observed == nil || expected == observed {
		return {.Invalid, -1, .NONE}
	}
	if expected.count < 0 || expected.count > len(expected.slots) ||
	   observed.count < 0 || observed.count > len(observed.slots) {
		return {.Invalid, -1, .NONE}
	}
	live := 0
	for i in 0..<len(expected.slots) {
		want, got := expected.slots[i], observed.slots[i]
		fd := posix.FD(i) // The fixed table has 4096 entries.
		if !measure_census_slot_valid(want) || !measure_census_slot_valid(got) {
			return {.Invalid, fd, .NONE}
		}
		if want.live != got.live {
			return {.Set, fd, .NONE}
		}
		if want != got {
			return {.Drift, fd, .NONE}
		}
		if want.live {
			live += 1
		}
	}
	if expected.count != live || observed.count != live {
		return {.Invalid, -1, .NONE}
	}
	return {.Complete, -1, .NONE}
}
