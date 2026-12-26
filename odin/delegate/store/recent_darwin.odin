package delegatestore

// The newest records, for a caller that must not read every agent task ever
// stored (docs/migration/noko-app-topics.md, section 6.1).

// The newest limit records, newest first; more says that older ones exist.
// Identifiers are UUIDv7, so their order is the order of creation. The strings
// live in the temporary allocator, as those of list do. A limit below 1 reads
// nothing.
recent :: proc(s: ^Store, limit: int) -> (records: []Record, more: bool, status: Status) {
	if limit < 1 {return nil, false, .Ok}
	// One extra row tells whether older ones exist.
	wanted := i64(min(limit, max(int) - 1)) + 1
	stmt := prepare(s.db, "SELECT " + COLUMNS + " FROM drones ORDER BY id DESC LIMIT ?1", {wanted}) or_return
	defer _ = sqlite3_finalize(stmt)
	out := make([dynamic]Record, context.temp_allocator)
	for {
		status = next_row(stmt)
		if status == .Not_Found {return out[:], more, .Ok}
		if status != .Ok {return nil, false, status}
		if len(out) >= limit {
			more = true
			continue
		}
		record, read := read_record(stmt)
		if read != .Ok {return nil, false, read}
		if _, err := append(&out, record); err != nil {return nil, false, .Io}
	}
}
