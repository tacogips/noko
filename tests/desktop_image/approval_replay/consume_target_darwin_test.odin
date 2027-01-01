#+test
#+build darwin

package main

import "core:testing"
import dd "../../../odin/desktopdelivery"

@(private = "file")
CONSUME_TARGET_ENTRY :: 11
@(private = "file")
CONSUME_TARGET_ROWS :: 13
@(private = "file")
CONSUME_TARGET_SHA256 :: dd.Digest{
	0xd9, 0x66, 0xcf, 0x2a, 0xe9, 0x15, 0xf6, 0x72,
	0x44, 0x6f, 0x43, 0x70, 0xb7, 0x4d, 0xc7, 0x30,
	0x2f, 0x8c, 0xa2, 0x4e, 0xbb, 0x51, 0x75, 0xec,
	0x9e, 0xc2, 0x06, 0x88, 0x17, 0x1f, 0x7f, 0xb6,
}

// The pilot supplies the held, immutable spans after independent custody
// preflight. It owns final rechecks and the separate JSON comparison.
// Entry names and decoded rows stay within this call.
@(private)
check_consume_target :: proc(manifest, source: []u8) -> Issue {
	order: [APPROVAL_DIRECTED_COUNT]Expected
	entries: [APPROVAL_DIRECTED_COUNT]Entry
	pin, issue := inventory_pin(.Directed, order[:])
	if issue.err != .None {
		return issue
	}
	if issue = check_manifest(manifest, entries[:], &pin); issue.err != .None {
		return issue
	}
	return check_consume_target_trace(source, entries[CONSUME_TARGET_ENTRY], pin.limits)
}

@(private = "file")
check_consume_target_trace :: proc(source: []u8, entry: Entry, limits: Limits) -> Issue {
	stage :: "Consume_Target"
	if entry.name != APPROVAL_0012_LEAF {
		return manifest_issue(.Pin, stage, "name", CONSUME_TARGET_ENTRY)
	}
	if entry.sha256 != CONSUME_TARGET_SHA256 {
		return manifest_issue(.Pin, stage, "sha256", CONSUME_TARGET_ENTRY)
	}
	if entry.rows != CONSUME_TARGET_ROWS {
		return manifest_issue(.Pin, stage, "rows", CONSUME_TARGET_ENTRY)
	}

	rows: [CONSUME_TARGET_ROWS]Row
	count, issue := decode_trace(source, entry, limits, rows[:])
	if issue.err != .None {
		issue.entry = CONSUME_TARGET_ENTRY
		return issue
	}
	if count != len(rows) {
		return manifest_issue(.Membership, "Compare_Rows", "rows", CONSUME_TARGET_ENTRY)
	}
	issue = compare_0012_rows(rows[:count])
	if issue.err != .None {
		issue.entry = CONSUME_TARGET_ENTRY
	}
	return issue
}

@(test)
approval_consume_target_rejects_unpinned_manifest :: proc(t: ^testing.T) {
	testing.expect_value(t, check_consume_target(nil, nil), Issue{.Pin, "Manifest", "manifest_bytes", -1, -1})
	manifest: [151598]u8
	testing.expect_value(t, check_consume_target(manifest[:], nil), Issue{.Pin, "Manifest", "sha256", -1, -1})
}

@(test)
approval_consume_target_requires_literal_entry :: proc(t: ^testing.T) {
	entry := Entry{name = APPROVAL_0012_LEAF, sha256 = CONSUME_TARGET_SHA256, rows = 13}

	wrong := entry
	wrong.name = "iap_control_ordinary_skipsequence_twin_0011_run.itf.json"
	testing.expect_value(t, check_consume_target_trace(nil, wrong, {}), Issue{.Pin, "Consume_Target", "name", 11, -1})

	wrong = entry
	wrong.sha256[0] ~= 1
	testing.expect_value(t, check_consume_target_trace(nil, wrong, {}), Issue{.Pin, "Consume_Target", "sha256", 11, -1})

	wrong = entry
	wrong.rows = 12
	testing.expect_value(t, check_consume_target_trace(nil, wrong, {}), Issue{.Pin, "Consume_Target", "rows", 11, -1})
}

@(test)
approval_consume_target_attributes_trace_pin_errors :: proc(t: ^testing.T) {
	order: [APPROVAL_DIRECTED_COUNT]Expected
	pin, issue := inventory_pin(.Directed, order[:])
	if !testing.expect_value(t, issue, Issue{}) {
		return
	}

	// Exercise the trace pin failures with a synthetic one-byte input.
	probe := [1]u8{'{'}
	entry := Entry{name = APPROVAL_0012_LEAF, sha256 = CONSUME_TARGET_SHA256, rows = 13, bytes = u64(len(probe))}
	testing.expect_value(t, check_consume_target_trace(nil, entry, pin.limits), Issue{.Pin, "Trace_Pin", "bytes", 11, -1})
	testing.expect_value(t, check_consume_target_trace(probe[:], entry, pin.limits), Issue{.Pin, "Trace_Pin", "sha256", 11, -1})
}

@(test)
approval_consume_target_rejects_changed_service_and_missing_delivery :: proc(t: ^testing.T) {
	// Exercise the comparison alone with typed rows. Altered original
	// bytes would fail their pin before the helper could compare them.
	rows := expected_0012_rows()
	rows[11].edge.output = 38
	testing.expect_value(t, compare_0012_rows(rows[:]), Issue{.Identity, "Compare_Rows", "edge.output", -1, 11})
	rows = expected_0012_rows()
	rows[11].edge.next = 12
	testing.expect_value(t, compare_0012_rows(rows[:]), Issue{.Identity, "Compare_Rows", "edge.next", -1, 11})
	rows = expected_0012_rows()
	testing.expect_value(t, compare_0012_rows(rows[:12]), Issue{.Membership, "Compare_Rows", "rows", -1, -1})
}
