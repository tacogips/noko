#+build darwin
package keylocal

import sk ".."
import "core:mem"
import "core:sys/posix"

// One public inventory row. All fields are values owned by the caller.
Entry :: struct {
	id:   [ID_BYTES]u8,
	info: Info,
}

// Snapshot a private, initialized store in binary ID order. The first count
// entries are valid on success. Failure returns zero and clears any written
// prefix. No grant or serving authority is changed.
list :: proc(dir: string, destination: []Entry, opts := Options{}) -> (count: int, err: Error) {
	s: Session
	defer close_session(&s)
	open_session(&s, dir, nil, nil) or_return
	begin(&s) or_return
	meta_count := sql_scalar(s.db, "SELECT count(*) FROM meta") or_return
	if meta_count != 1 || (s.ledger.host == .None) != (s.ledger.highest == 0) {
		return 0, .Corrupt
	}
	distinct_count := sql_scalar(s.db, "SELECT count(DISTINCT digest) FROM grants NOT INDEXED") or_return
	if distinct_count != i64(s.records) {return 0, .Corrupt}
	if s.records > len(destination) {return 0, .Unavailable}

	stored_floor := s.ledger.floor
	_ = sample(&s, opts, 0)
	stmt := sql_prepare(s.db, SELECT_ROWS + " NOT INDEXED ORDER BY id", nil) or_return
	written := 0
	complete := false
	defer if !complete {
		for i in 0 ..< written {destination[i] = {}}
	}
	err = read_inventory(&s, stmt, destination, stored_floor, &written)
	finalized := sqlite3_finalize(stmt)
	if err != .None {return 0, err}
	if finalized != SQLITE_OK {return 0, sql_status(finalized)}
	commit(&s, opts.fault == .Commit_List) or_return
	finish_inventory(&s) or_return
	complete = true
	return written, .None
}

@(private = "file")
read_inventory :: proc(s: ^Session, stmt: rawptr, destination: []Entry, stored_floor: u64, written: ^int) -> Error {
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE {return .None if written^ == s.records else .Corrupt}
		if rc != SQLITE_ROW {
			status := sql_status(rc)
			return .Corrupt if status == .None else status
		}
		i := written^
		if i >= s.records {return .Corrupt}
		row, well_formed := read_row(stmt)
		if !well_formed {return .Corrupt}
		g := row.grant
		if g.instance != words(s.instance) || g.issued == 0 || g.issued > stored_floor ||
		   g.expires - g.issued > sk.TTL_MAX {
			return .Corrupt
		}
		if i > 0 {
			previous := destination[i - 1].id
			if mem.compare(previous[:], row.id[:]) >= 0 {return .Corrupt}
		}
		destination[i] = {row.id, grant_info(g, s.ledger.floor)}
		written^ += 1
	}
}

@(private = "file")
finish_inventory :: proc(s: ^Session) -> Error {
	// All statements have been finalized and the transaction committed.
	db, dir := s.db, s.dir
	s.db, s.dir = nil, -1
	db_status := sqlite3_close(db)
	dir_status := posix.close(posix.FD(dir))
	if db_status != SQLITE_OK {return sql_status(db_status)}
	if dir_status != .OK {return .Unavailable}
	return .None
}
