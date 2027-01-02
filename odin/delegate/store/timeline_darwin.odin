// The reads behind the topic screens of `noko tui`
// (docs/migration/noko-tui-topics.md, 4.4). Nothing here writes. Returned data
// lives in the temporary allocator.
package delegatestore

import delegate "../"

MESSAGE_START :: 400 // characters of the message in a row

Timeline_Row :: struct {
	using record: Record,
	start:        string, // the first MESSAGE_START characters of the message
}

Topic_Row :: struct {
	topic:         string,
	turns, active: i64,
}

// The newest limit turns of a topic, oldest first. more: there are older ones.
timeline :: proc(s: ^Store, topic: string, limit: int) -> (rows: []Timeline_Row, more: bool, status: Status) {
	if limit <= 0 {return nil, false, .Ok}
	// substr counts characters. COLUMNS holds 0..19, so the start is column 20.
	stmt := prepare(
		s.db,
		"SELECT " + COLUMNS + ",substr(text,1,400) FROM drones WHERE topic=?1 ORDER BY id DESC LIMIT ?2",
		{topic, i64(limit) + 1},
	) or_return
	defer _ = sqlite3_finalize(stmt)
	out, err := make([dynamic]Timeline_Row, context.temp_allocator)
	if err != nil {return nil, false, .Io}
	for {
		status = next_row(stmt)
		if status == .Not_Found {break}
		if status != .Ok {return nil, false, status}
		if len(out) == limit {
			more = true
			break
		}
		row: Timeline_Row
		read: Status
		row.record, read = read_record(stmt)
		if read == .Ok {row.start, read = text_at(stmt, 20)}
		if read != .Ok {return nil, false, read}
		if _, e := append(&out, row); e != nil {return nil, false, .Io}
	}
	for i in 0 ..< len(out) / 2 {
		out[i], out[len(out) - 1 - i] = out[len(out) - 1 - i], out[i]
	}
	return out[:], more, .Ok
}

// The message of one drone. The launch paths of the drone are not returned.
message :: proc(s: ^Store, id: string) -> (text: string, status: Status) {
	stmt := prepare(s.db, "SELECT text FROM drones WHERE id=?", {id}) or_return
	defer _ = sqlite3_finalize(stmt)
	status = next_row(stmt)
	if status == .Ok {text, status = text_at(stmt, 0)}
	return
}

// At most limit topics that have turns, by name.
topics :: proc(s: ^Store, limit: int) -> (rows: []Topic_Row, status: Status) {
	// state<=2 counts Queued, Starting and Running.
	#assert(int(delegate.State.Running) == 2)
	stmt := prepare(
		s.db,
		"SELECT topic,COUNT(*),SUM(state<=2) FROM drones GROUP BY topic ORDER BY topic LIMIT ?1",
		{i64(max(limit, 0))},
	) or_return
	defer _ = sqlite3_finalize(stmt)
	out, err := make([dynamic]Topic_Row, context.temp_allocator)
	if err != nil {return nil, .Io}
	for {
		status = next_row(stmt)
		if status == .Not_Found {return out[:], .Ok}
		if status != .Ok {return nil, status}
		topic, read := text_at(stmt, 0)
		if read != .Ok {return nil, read}
		row := Topic_Row{topic, sqlite3_column_int64(stmt, 1), sqlite3_column_int64(stmt, 2)}
		if _, e := append(&out, row); e != nil {return nil, .Io}
	}
}
