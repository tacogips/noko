#+test
#+build darwin
#+vet explicit-allocators

package main

import "core:testing"

@(test)
work_measure_census_limit_ranges :: proc(t: ^testing.T) {
	valid := [?]CLimits{{1, 1}, {1, 4096}, {4095, 4096}, {4096, 4096}}
	for pair in valid {
		usable, issue := measure_census_normalize(pair)
		testing.expect_value(t, usable, pair)
		testing.expect_value(t, issue, CIssue{.Complete, -1, .NONE})
	}
	invalid := [?]CLimits{
		{}, {0, 4096}, {1, 0}, {2, 1}, {4096, 4097}, {4097, 4097},
		{8192, 9_223_372_036_854_775_807},
		{9_223_372_036_854_775_807, 9_223_372_036_854_775_807},
		{1, max(u64)}, {max(u64), max(u64)},
		{(u64(1) << 32) + 1, (u64(1) << 32) + 4096},
	}
	for pair in invalid {
		usable, issue := measure_census_normalize(pair)
		testing.expect_value(t, usable, CLimits{})
		testing.expect_value(t, issue, CIssue{.Limit_Range, -1, .NONE})
	}

	usable, issue := measure_census_limits(nil)
	testing.expect_value(t, usable, CLimits{})
	testing.expect_value(t, issue, CIssue{.Invalid, -1, .NONE})
}

@(test)
work_measure_census_depth_budget :: proc(t: ^testing.T) {
	valid := [?]struct { depth, peak: int }{{0, 71}, {1, 72}, {510, 581}, {511, 582}}
	for entry in valid {
		peak, issue := measure_census_need(entry.depth)
		testing.expect_value(t, peak, entry.peak)
		testing.expect_value(t, issue, CIssue{.Complete, -1, .NONE})
	}
	invalid := [?]int{min(int), -1, 512, max(int) - 70, max(int)}
	for depth in invalid {
		peak, issue := measure_census_need(depth)
		testing.expect_value(t, peak, 0)
		testing.expect_value(t, issue, CIssue{.Capacity, -1, .NONE})
	}
}

@(test)
work_measure_census_startup_headroom :: proc(t: ^testing.T) {
	complete := CIssue{.Complete, -1, .NONE}
	capacity := CIssue{.Capacity, -1, .NONE}
	testing.expect_value(t, measure_census_headroom({71, 71}, 7, 0), complete)
	testing.expect_value(t, measure_census_headroom({70, 4096}, 7, 0), capacity)
	testing.expect_value(t, measure_census_headroom({582, 582}, 7, 511), complete)
	testing.expect_value(t, measure_census_headroom({581, 4096}, 7, 511), capacity)
	testing.expect_value(t, measure_census_headroom({4096, 4096}, 7, 511), complete)
	testing.expect_value(t, measure_census_headroom({1, 4096}, 7, 0), capacity)
	invalid_counts := [?]int{min(int), -1, 0, 6, 8, 4096, 4097, max(int)}
	for count in invalid_counts {
		testing.expect_value(t, measure_census_headroom({4096, 4096}, count, 0), capacity)
	}
	testing.expect_value(t, measure_census_headroom({4096, 4096}, 7, max(int)), capacity)
	testing.expect_value(t, measure_census_headroom({4097, 4097}, 7, 0),
	                     CIssue{.Limit_Range, -1, .NONE})
}

@(test)
work_measure_census_snapshot_equality :: proc(t: ^testing.T) {
	allocator := context.allocator
	tables, err := new([2]CTable, allocator)
	if !testing.expect_value(t, err, .None) || !testing.expect(t, tables != nil) {
		return
	}
	defer testing.expect_value(t, free(tables, allocator), .None)
	expected, observed := &tables[0], &tables[1]
	complete := CIssue{.Complete, -1, .NONE}

	testing.expect_value(t, measure_census_compare(expected, observed), complete)
	expected.count = 2
	expected.slots[7] = {true, 1, 2, 0x1_0000_0003, 0x2_0000_0004, 0, 0o100600,
	                     1, 0x3_0000_0005, true}
	expected.slots[4095] = {true, 0, 1, 0, 88, 0, 0o010600, 0, 0, false}

	// The observed records are independently initialized in a different order.
	observed.slots[4095] = {live = true, status = 1, ino = 88, mode = 0o010600}
	observed.slots[7] = {
		live = true, fd_flags = 1, status = 2, dev = 0x1_0000_0003, ino = 0x2_0000_0004,
		mode = 0o100600, links = 1, offset = 0x3_0000_0005, has_offset = true,
	}
	observed.count = 2
	testing.expect_value(t, measure_census_compare(expected, observed), complete)

	low, high := observed.slots[7], observed.slots[4095]
	observed.slots[7], observed.slots[4095] = high, low
	testing.expect_value(t, measure_census_compare(expected, observed), CIssue{.Drift, 7, .NONE})
	observed.slots[7], observed.slots[4095] = low, high

	observed.slots[7] = {}
	observed.count = 1
	testing.expect_value(t, measure_census_compare(expected, observed), CIssue{.Set, 7, .NONE})
	observed.slots[7] = low
	observed.slots[4095] = {}
	testing.expect_value(t, measure_census_compare(expected, observed), CIssue{.Set, 4095, .NONE})
	testing.expect_value(t, measure_census_compare(observed, expected), CIssue{.Set, 4095, .NONE})
	observed.slots[4095], observed.count = high, 2

	variants := [9]CSlot{}
	for &slot in variants {
		slot = low
	}
	variants[0].fd_flags = 0 // Includes an emulated F_GETFD value.
	variants[1].status = 2 | 0x4000_0000
	variants[2].dev = 3
	variants[3].ino = 4
	variants[4].rdev = 0x4_0000_0000
	variants[5].mode = 0o040600
	variants[6].links = 0x1_0000_0001
	variants[7].offset = 5
	variants[8].offset, variants[8].has_offset = 0, false
	for slot, i in variants {
		observed.slots[7] = slot
		issue := measure_census_compare(expected, observed)
		testing.expectf(t, issue == (CIssue{.Drift, 7, .NONE}), "slot mutation %d returned %v", i, issue)
	}
	observed.slots[7] = low
	observed.slots[4095].has_offset = true // Nonseekable and a real zero offset differ.
	testing.expect_value(t, measure_census_compare(expected, observed), CIssue{.Drift, 4095, .NONE})
}

@(test)
work_measure_census_snapshot_malformed :: proc(t: ^testing.T) {
	allocator := context.allocator
	tables, err := new([2]CTable, allocator)
	if !testing.expect_value(t, err, .None) || !testing.expect(t, tables != nil) {
		return
	}
	defer testing.expect_value(t, free(tables, allocator), .None)
	expected, observed := &tables[0], &tables[1]
	invalid := CIssue{.Invalid, -1, .NONE}

	testing.expect_value(t, measure_census_compare(nil, observed), invalid)
	testing.expect_value(t, measure_census_compare(expected, nil), invalid)
	testing.expect_value(t, measure_census_compare(expected, expected), invalid)
	invalid_counts := [?]int{min(int), -1, 1, 4096, 4097, max(int)}
	for count in invalid_counts {
		expected.count = count
		testing.expect_value(t, measure_census_compare(expected, observed), invalid)
		testing.expect_value(t, measure_census_compare(observed, expected), invalid)
	}
	observed.count = 1
	expected.count = 1
	testing.expect_value(t, measure_census_compare(expected, observed), invalid)
	observed.count, expected.count = 0, 0

	// Garbage in a vacant slot must fail on either side, even if both agree.
	expected.slots[4095].fd_flags = 1
	bad_slot := CIssue{.Invalid, 4095, .NONE}
	testing.expect_value(t, measure_census_compare(expected, observed), bad_slot)
	testing.expect_value(t, measure_census_compare(observed, expected), bad_slot)
	observed.slots[4095].fd_flags = 1
	testing.expect_value(t, measure_census_compare(expected, observed), bad_slot)

	malformed := [?]CSlot{
		{live = true, mode = 0o100600},
		{live = true, ino = 17},
		{live = true, ino = 17, mode = 0o100600, offset = 1},
		{live = true, ino = 17, mode = 0o100600, offset = -1, has_offset = true},
	}
	expected.count, observed.count = 1, 1
	for slot in malformed {
		expected.slots[4095], observed.slots[4095] = slot, slot
		testing.expect_value(t, measure_census_compare(expected, observed), bad_slot)
	}
}
