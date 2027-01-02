#+test

package main

import "core:testing"

@(private)
APPROVAL_0012_LEAF :: "iap_control_ordinary_skipsequence_twin_0012_run.itf.json"

// Hand inventory from docs/migration/desktop-image-link.md, "First
// independent inventory, one Consume family". Q's publish uses the
// entering cursor as audit, with init publishing its own cursor. The run
// takes nine clean due steps, then due/gap, gapService/clean, and due/clean.
// These are expected scalars for a later comparison to a pinned original.
@(private)
expected_0012_rows :: proc() -> [13]Row {
	return {
		{{1, 0, 0, 0, 0}, {1, 0, 0, 0, 0}, {0, 0, 0, 0, 0, 1}}, // Init
		{{1, 0, 0, 0, 0}, {2, 0, 0, 5, 0}, {1, 1, 1, 14, 14, 2}}, // Issue proposal
		{{2, 0, 0, 5, 0}, {3, 0, 0, 0, 1}, {1, 1, 2, 0, 26, 3}}, // Issue write
		{{3, 0, 0, 0, 1}, {4, 0, 0, 0, 1}, {1, 1, 3, 0, 39, 4}}, // Issue confirmation
		{{4, 0, 0, 0, 1}, {5, 0, 0, 0, 1}, {1, 1, 1, 14, 14, 5}}, // Bind proposal
		{{5, 0, 0, 0, 1}, {6, 0, 0, 0, 1}, {1, 1, 2, 0, 26, 6}}, // Bind write
		{{6, 0, 0, 0, 1}, {7, 0, 0, 0, 1}, {1, 1, 3, 0, 39, 7}}, // Bind confirmation
		{{7, 0, 0, 0, 1}, {8, 0, 0, 0, 1}, {1, 1, 1, 14, 14, 8}}, // childAsk
		{{8, 0, 0, 0, 1}, {9, 0, 0, 0, 1}, {1, 1, 3, 63, 47, 9}}, // childAnswer
		{{9, 0, 0, 0, 1}, {10, 0, 1, 0, 1}, {1, 1, 3, 62, 48, 10}}, // Open
		{{10, 0, 1, 0, 1}, {11, 0, 1, 2, 1}, {1, 5, 1, 14, 14, 11}}, // 10: send with gap
		{{11, 0, 1, 2, 1}, {11, 36, 1, 0, 0}, {112, 1, 4, 39, 147, 11459}}, // 11: service refusal
		{{11, 36, 1, 0, 0}, {313, 0, 0, 0, 0}, {1, 1, 7, 54, 42, 313}}, // 12: negative delivery
	}
}

// The later ingestion test supplies rows from the pinned original named
// by APPROVAL_0012_LEAF, after framing, decoding and checking the links.
@(private)
compare_0012_rows :: proc(observed: []Row) -> Issue {
	expected := expected_0012_rows()
	return compare_rows(expected[:], observed)
}

// Name and mutate fields independently of the comparator's scalar list.
@(private = "file")
field_controls :: proc(row: ^Row) -> [16]struct { name: string, value: ^u32 } {
	return {
		{"audit.pc", &row.audit.pc}, {"audit.lane", &row.audit.lane}, {"audit.number", &row.audit.number},
		{"audit.carry", &row.audit.carry}, {"audit.scope", &row.audit.scope},
		{"cursor.pc", &row.cursor.pc}, {"cursor.lane", &row.cursor.lane}, {"cursor.number", &row.cursor.number},
		{"cursor.carry", &row.cursor.carry}, {"cursor.scope", &row.cursor.scope},
		{"edge.offer", &row.edge.offer}, {"edge.sample", &row.edge.sample}, {"edge.disposition", &row.edge.disposition},
		{"edge.output", &row.edge.output}, {"edge.effect", &row.edge.effect}, {"edge.next", &row.edge.next},
	}
}

@(test)
approval_0012_ordered_cuts :: proc(t: ^testing.T) {
	rows := expected_0012_rows()
	testing.expect_value(t, compare_0012_rows(rows[:]), Issue{})
	testing.expect_value(t, rows[10].edge, Edge{1, 5, 1, 14, 14, 11})
	testing.expect_value(t, rows[10].cursor.carry, u32(2))
	testing.expect_value(t, rows[11].edge, Edge{112, 1, 4, 39, 147, 11459})
	testing.expect_value(t, rows[11].cursor.lane, u32(36))
	testing.expect_value(t, rows[12].edge, Edge{1, 1, 7, 54, 42, 313})
	testing.expect_value(t, rows[12].cursor, Cursor{313, 0, 0, 0, 0})
}

@(test)
approval_0012_each_scalar_substitution :: proc(t: ^testing.T) {
	observed := expected_0012_rows()
	for &row, index in observed {
		for field in field_controls(&row) {
			field.value^ ~= 1
			testing.expect_value(t, compare_0012_rows(observed[:]), Issue{.Identity, "Compare_Rows", field.name, -1, index})
			field.value^ ~= 1
		}
	}
}

@(test)
approval_0012_first_of_two_scalar_mismatches :: proc(t: ^testing.T) {
	observed := expected_0012_rows()
	for &later_row, later_index in observed {
		for later, later_position in field_controls(&later_row) {
			later.value^ ~= 1
			// Introduce the later mismatch first, then try every earlier
			// mismatch individually, including those within the same row.
			for &earlier_row, earlier_index in observed[:later_index + 1] {
				fields := field_controls(&earlier_row)
				count := len(fields)
				if earlier_index == later_index {
					count = later_position
				}
				for earlier in fields[:count] {
					earlier.value^ ~= 1
					testing.expect_value(t, compare_0012_rows(observed[:]), Issue{.Identity, "Compare_Rows", earlier.name, -1, earlier_index})
					earlier.value^ ~= 1
				}
			}
			later.value^ ~= 1
		}
	}
}

@(test)
approval_0012_length_and_swap :: proc(t: ^testing.T) {
	rows := expected_0012_rows()
	inserted: [14]Row
	copy(inserted[:10], rows[:10])
	copy(inserted[10:], rows[9:])
	omitted: [12]Row
	copy(omitted[:10], rows[:10])
	copy(omitted[10:], rows[11:])

	count_issue := Issue{.Membership, "Compare_Rows", "rows", -1, -1}
	testing.expect_value(t, compare_0012_rows(inserted[:]), count_issue)
	testing.expect_value(t, compare_0012_rows(omitted[:]), count_issue)
	testing.expect_value(t, compare_0012_rows(nil), count_issue)

	swapped := rows
	swapped[10], swapped[11] = swapped[11], swapped[10]
	testing.expect_value(t, compare_0012_rows(swapped[:]), Issue{.Identity, "Compare_Rows", "audit.pc", -1, 10})
	swapped = rows
	swapped[11], swapped[12] = swapped[12], swapped[11]
	testing.expect_value(t, compare_0012_rows(swapped[:]), Issue{.Identity, "Compare_Rows", "audit.lane", -1, 11})
}
