#+test
#+build darwin
#+vet explicit-allocators

package main

import "core:sys/posix"
import "core:testing"

@(private = "file")
MEASURE_CENSUS_SCAN_FIXTURE_LIMITS :: CLimits{8, 16}

@(private = "file")
Measure_Census_Scan_Fixture :: struct {
	current: CLimits,
	limit_error: posix.Errno,
	limit_reads: int,
	counts: [4096][Measure_Census_Scan_Op]u8,
	last_fd: posix.FD,
	bad_order: bool,
	fault_fd: posix.FD,
	fault_op: Measure_Census_Scan_Op,
	interrupts: u8,
	fail: bool,
	value: i64,
	why: posix.Errno,
}

@(private = "file")
measure_census_scan_fixture_limits :: proc(data: rawptr) -> (CLimits, CIssue) {
	fixture := (^Measure_Census_Scan_Fixture)(data)
	fixture.limit_reads += 1
	if fixture.limit_error != .NONE {
		return {}, {.Limit_Read, -1, fixture.limit_error}
	}
	return measure_census_normalize(fixture.current)
}

@(private = "file")
measure_census_scan_fixture_probe :: proc(
	data: rawptr, op: Measure_Census_Scan_Op, fd: posix.FD, info: ^posix.stat_t,
) -> (i64, posix.Errno) {
	fixture := (^Measure_Census_Scan_Fixture)(data)
	if fixture.limit_reads != 1 || fd < 0 || int(fd) >= len(fixture.counts) {
		fixture.bad_order = true
		return -1, .EIO
	}
	calls := &fixture.counts[fd]
	if fd != fixture.last_fd {
		if fd != fixture.last_fd + 1 || op != .Get_FD {
			fixture.bad_order = true
		}
		fixture.last_fd = fd
	}
	for n in Measure_Census_Scan_Op {
		if (n < op && calls[n] == 0) || (n > op && calls[n] != 0) {
			fixture.bad_order = true
		}
	}
	calls[op] += 1
	if fd == fixture.fault_fd && op == fixture.fault_op {
		if calls[op] <= fixture.interrupts {
			return -1, .EINTR
		}
		if fixture.fail {
			return fixture.value, fixture.why
		}
	}

	if fd != 0 && fd != 7 && fd != 4095 {
		if op != .Get_FD {
			fixture.bad_order = true
		}
		return -1, .EBADF
	}
	switch op {
	case .Get_FD:
		return 1 if fd == 4095 else 0, .NONE
	case .Get_FL:
		return 0x4000_0001 if fd == 4095 else 2, .NONE
	case .Stat:
		info^ = {
			st_dev = -2, st_ino = posix.ino_t(0x2_0000_0001 + u64(fd)),
			st_mode = transmute(posix.mode_t)u16(0o100640),
			st_nlink = 65_535, st_rdev = -3,
		}
		if fd == 4095 {
			info.st_mode = transmute(posix.mode_t)u16(0o010600)
			info.st_nlink = 0
		}
		return 0, .NONE
	case .Offset:
		if fd == 4095 {
			return -1, .ESPIPE
		}
		return 0x3_0000_0004 if fd == 0 else 0, .NONE
	}
	return -1, .EIO
}

@(private = "file")
measure_census_scan_fixture_run :: proc(
	limits: CLimits, out: ^CTable, fixture: ^Measure_Census_Scan_Fixture,
) -> CIssue {
	return measure_census_scan_observe(
		limits, out, fixture, measure_census_scan_fixture_limits, measure_census_scan_fixture_probe,
	)
}

@(private = "file")
measure_census_scan_fixture_empty :: proc(t: ^testing.T, table: ^CTable) {
	testing.expect_value(t, table.count, 0)
	for &slot, fd in table.slots {
		if !testing.expectf(t, slot == {}, "slot %d was not cleared", fd) {
			return
		}
	}
}

@(test)
work_measure_census_scan_rejects_invalid_input :: proc(t: ^testing.T) {
	limits := MEASURE_CENSUS_SCAN_FIXTURE_LIMITS
	invalid := CIssue{.Invalid, -1, .NONE}
	range_issue := CIssue{.Limit_Range, -1, .NONE}
	allocator := context.allocator
	table, err := new(CTable, allocator)
	if !testing.expect_value(t, err, .None) || !testing.expect(t, table != nil) {
		return
	}
	defer testing.expect_value(t, free(table, allocator), .None)

	// Each public call here rejects from its arguments on every host.
	testing.expect_value(t, measure_census_scan(limits, nil), invalid)
	table.count = 1
	table.slots[0].live = true
	testing.expect_value(t, measure_census_scan(limits, table), invalid)
	measure_census_scan_fixture_empty(t, table)
	table.slots[4095].offset = 1
	testing.expect_value(t, measure_census_scan(limits, table), invalid)
	measure_census_scan_fixture_empty(t, table)
	invalid_pairs := [?]CLimits{{}, {2, 1}, {1, 4097}, {(u64(1) << 32) + 8, (u64(1) << 32) + 16}}
	for pair in invalid_pairs {
		testing.expect_value(t, measure_census_scan(pair, table), range_issue)
		measure_census_scan_fixture_empty(t, table)
	}
}

@(test)
work_measure_census_scan_rechecks_limits_before_probing :: proc(t: ^testing.T) {
	allocator := context.allocator
	table, err := new(CTable, allocator)
	if !testing.expect_value(t, err, .None) || !testing.expect(t, table != nil) {
		return
	}
	defer testing.expect_value(t, free(table, allocator), .None)

	cases := [?]struct { current: CLimits, err: posix.Errno, want: CIssue }{
		{{8, 16}, .EINTR, {.Limit_Read, -1, .EINTR}},
		{{8, 16}, .EIO, {.Limit_Read, -1, .EIO}},
		{{8, u64(posix.RLIM_INFINITY)}, .NONE, {.Limit_Range, -1, .NONE}},
		{{0, 16}, .NONE, {.Limit_Range, -1, .NONE}},
		{{17, 16}, .NONE, {.Limit_Range, -1, .NONE}},
		{{8, 4097}, .NONE, {.Limit_Range, -1, .NONE}},
		{{8, (u64(1) << 32) + 16}, .NONE, {.Limit_Range, -1, .NONE}},
		{{7, 16}, .NONE, {.Drift, -1, .NONE}},
		{{8, 15}, .NONE, {.Drift, -1, .NONE}},
	}
	for entry in cases {
		fixture := Measure_Census_Scan_Fixture{
			current = entry.current, limit_error = entry.err, last_fd = -1,
		}
		issue := measure_census_scan_fixture_run(MEASURE_CENSUS_SCAN_FIXTURE_LIMITS, table, &fixture)
		testing.expect_value(t, issue, entry.want)
		testing.expect_value(t, fixture.limit_reads, 1)
		testing.expect_value(t, fixture.last_fd, -1)
		testing.expect(t, !fixture.bad_order)
		measure_census_scan_fixture_empty(t, table)
	}
}

@(test)
work_measure_census_scan_observes_every_slot :: proc(t: ^testing.T) {
	allocator := context.allocator
	tables, err := new([2]CTable, allocator)
	if !testing.expect_value(t, err, .None) || !testing.expect(t, tables != nil) {
		return
	}
	defer testing.expect_value(t, free(tables, allocator), .None)

	observed, expected := &tables[0], &tables[1]
	expected.count = 3
	expected.slots[0] = {true, 0, 2, 0xffff_fffe, 0x2_0000_0001, 0xffff_fffd,
	                     0o100640, 65_535, 0x3_0000_0004, true}
	expected.slots[7] = {true, 0, 2, 0xffff_fffe, 0x2_0000_0008, 0xffff_fffd,
	                     0o100640, 65_535, 0, true}
	expected.slots[4095] = {true, 1, 0x4000_0001, 0xffff_fffe, 0x2_0000_1000, 0xffff_fffd,
	                        0o010600, 0, 0, false}
	fixture := Measure_Census_Scan_Fixture{current = MEASURE_CENSUS_SCAN_FIXTURE_LIMITS, last_fd = -1}
	issue := measure_census_scan_fixture_run(MEASURE_CENSUS_SCAN_FIXTURE_LIMITS, observed, &fixture)
	testing.expect_value(t, issue, CIssue{.Complete, -1, .NONE})
	testing.expect_value(t, measure_census_compare(expected, observed), CIssue{.Complete, -1, .NONE})
	testing.expect_value(t, fixture.limit_reads, 1)
	testing.expect_value(t, fixture.last_fd, posix.FD(4095))
	testing.expect(t, !fixture.bad_order)
	for calls, fd in fixture.counts {
		live := u8(1) if fd == 0 || fd == 7 || fd == 4095 else u8(0)
		want := [Measure_Census_Scan_Op]u8{.Get_FD = 1, .Get_FL = live, .Stat = live, .Offset = live}
		if !testing.expectf(t, calls == want, "slot %d calls %v, expected %v", fd, calls, want) {
			break
		}
	}

	// A live CLOEXEC slot above both supplied limits is still part of the snapshot.
	expected.slots[4095] = {}
	expected.count -= 1
	testing.expect_value(t, measure_census_compare(expected, observed), CIssue{.Set, 4095, .NONE})
}

@(test)
work_measure_census_scan_query_failures_clear_output :: proc(t: ^testing.T) {
	allocator := context.allocator
	table, err := new(CTable, allocator)
	if !testing.expect_value(t, err, .None) || !testing.expect(t, table != nil) {
		return
	}
	defer testing.expect_value(t, free(table, allocator), .None)

	cases := [?]struct { op: Measure_Census_Scan_Op, value: i64, why: posix.Errno }{
		{.Get_FD, -1, .EIO},
		{.Get_FD, -1, .ESPIPE},
		{.Get_FD, -2, .EBADF},
		{.Get_FD, i64(max(i32)) + 1, .NONE},
		{.Get_FL, -1, .EBADF},
		{.Get_FL, i64(max(i32)) + 1, .NONE},
		{.Stat, -1, .EBADF},
		{.Stat, 1, .NONE},
		{.Offset, -1, .EBADF},
		{.Offset, -1, .EINVAL},
		{.Offset, -2, .ESPIPE},
	}
	for entry in cases {
		fixture := Measure_Census_Scan_Fixture{
			current = MEASURE_CENSUS_SCAN_FIXTURE_LIMITS, last_fd = -1, fault_fd = 7,
			fault_op = entry.op, fail = true, value = entry.value, why = entry.why,
		}
		issue := measure_census_scan_fixture_run(MEASURE_CENSUS_SCAN_FIXTURE_LIMITS, table, &fixture)
		testing.expect_value(t, issue, CIssue{.Query, 7, entry.why})
		testing.expect_value(t, fixture.last_fd, posix.FD(7))
		testing.expect(t, !fixture.bad_order)
		for op in Measure_Census_Scan_Op {
			testing.expect_value(t, fixture.counts[7][op], u8(1) if op <= entry.op else u8(0))
		}
		measure_census_scan_fixture_empty(t, table)
	}
}

@(test)
work_measure_census_scan_eintr_has_eight_attempts :: proc(t: ^testing.T) {
	allocator := context.allocator
	table, err := new(CTable, allocator)
	if !testing.expect_value(t, err, .None) || !testing.expect(t, table != nil) {
		return
	}
	defer testing.expect_value(t, free(table, allocator), .None)

	for op in Measure_Census_Scan_Op {
		fixture := Measure_Census_Scan_Fixture{
			current = MEASURE_CENSUS_SCAN_FIXTURE_LIMITS, last_fd = -1,
			fault_fd = 7, fault_op = op, interrupts = 7,
		}
		issue := measure_census_scan_fixture_run(MEASURE_CENSUS_SCAN_FIXTURE_LIMITS, table, &fixture)
		testing.expect_value(t, issue, CIssue{.Complete, -1, .NONE})
		testing.expect_value(t, table.count, 3)
		testing.expect_value(t, fixture.last_fd, posix.FD(4095))
		testing.expect(t, !fixture.bad_order)
		for called_op in Measure_Census_Scan_Op {
			testing.expect_value(t, fixture.counts[7][called_op], u8(8) if called_op == op else u8(1))
		}

		table^ = {}
		fixture.counts, fixture.last_fd, fixture.limit_reads, fixture.bad_order = {}, -1, 0, false
		fixture.interrupts = 8
		issue = measure_census_scan_fixture_run(MEASURE_CENSUS_SCAN_FIXTURE_LIMITS, table, &fixture)
		testing.expect_value(t, issue, CIssue{.Query, 7, .EINTR})
		testing.expect_value(t, fixture.last_fd, posix.FD(7))
		testing.expect(t, !fixture.bad_order)
		for called_op in Measure_Census_Scan_Op {
			want := u8(8) if called_op == op else u8(1) if called_op < op else u8(0)
			testing.expect_value(t, fixture.counts[7][called_op], want)
		}
		measure_census_scan_fixture_empty(t, table)
	}
}
