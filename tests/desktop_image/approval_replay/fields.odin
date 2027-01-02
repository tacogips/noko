package main

// Compare expected rows (first) to observed rows (second). Compare_Rows
// checks the row count before any scalar, then visits zero-based rows in
// order, with audit, cursor and edge fields in declaration order. The
// caller owns the entry index. Count mismatches have no row index.
compare_rows :: proc(expected, observed: []Row) -> Issue {
	stage :: "Compare_Rows"
	if len(expected) != len(observed) {
		return {.Membership, stage, "rows", -1, -1}
	}

	fields := [16]string{
		"audit.pc", "audit.lane", "audit.number", "audit.carry", "audit.scope",
		"cursor.pc", "cursor.lane", "cursor.number", "cursor.carry", "cursor.scope",
		"edge.offer", "edge.sample", "edge.disposition", "edge.output", "edge.effect", "edge.next",
	}
	for row, index in expected {
		want := row_scalars(row)
		got := row_scalars(observed[index])
		for field, position in fields {
			if want[position] != got[position] {
				return {.Identity, stage, field, -1, index}
			}
		}
	}
	return {}
}

@(private = "file")
row_scalars :: proc(row: Row) -> [16]u32 {
	return {
		row.audit.pc, row.audit.lane, row.audit.number, row.audit.carry, row.audit.scope,
		row.cursor.pc, row.cursor.lane, row.cursor.number, row.cursor.carry, row.cursor.scope,
		row.edge.offer, row.edge.sample, row.edge.disposition, row.edge.output, row.edge.effect, row.edge.next,
	}
}
