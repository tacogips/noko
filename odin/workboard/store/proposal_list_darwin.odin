#+build darwin
package store

// The list of open proposals behind `noko tui --needs-you`
// (docs/migration/noko-tui-topics.md, 4.5). It reads through the checks of
// proposal_open and creates and changes nothing.

import wb ".."
import "core:mem"
import "core:strings"

MAX_PROPOSAL_LIST :: 256
MAX_PREVIEW_BYTES :: 64 * 1024

@(private)
PROPOSAL_LIST_BUSY_MS :: 250

Proposal_Row :: struct {
	id, drone_id, origin: string,
	preview:              string, // empty when it is not whole
	whole:                bool,
	created_at:           i64,
}

// One row copied with a. skip: it cannot be decided or shown.
@(private)
proposal_list_row :: proc(stmt: rawptr, a: mem.Allocator) -> (row: Proposal_Row, skip: bool, why: wb.Proposal_Error) {
	id, id_ok := proposal_text(stmt, 0)
	drone, drone_ok := proposal_text(stmt, 1)
	origin, origin_ok := proposal_text(stmt, 2)
	preview, preview_ok := proposal_text(stmt, 5)
	if !id_ok || !drone_ok || !origin_ok || !preview_ok || sqlite3_column_type(stmt, 3) != 1 ||
	   !wb.proposal_id_valid(id) {
		return {}, true, .None
	}
	row.created_at = sqlite3_column_int64(stmt, 3)
	row.whole = sqlite3_column_int64(stmt, 4) <= MAX_PREVIEW_BYTES
	e1, e2, e3, e4: mem.Allocator_Error
	row.id, e1 = strings.clone(id, a)
	row.drone_id, e2 = strings.clone(drone, a)
	row.origin, e3 = strings.clone(origin, a)
	if row.whole {row.preview, e4 = strings.clone(preview, a)}
	if e1 != nil || e2 != nil || e3 != nil || e4 != nil {return {}, false, .Out_Of_Memory}
	return row, false, .None
}

// Pending proposals that have not expired at now_sec, oldest first, with a, which
// should be an arena: a failure returns no rows and leaves what was copied to it.
// A missing store is an empty list. hidden counts rows that cannot be decided or
// shown. more: there are over MAX_PROPOSAL_LIST. Creates and changes nothing.
proposal_list_store :: proc(root: string, now_sec: i64, a: mem.Allocator) -> (rows: []Proposal_Row, hidden: int, more: bool, why: wb.Proposal_Error) {
	dir, file, opened := proposal_open_files(root, false)
	if opened == .Not_Found {return nil, 0, false, .None}
	if opened != .None {return nil, 0, false, opened}
	c := Proposal_Conn{dir = dir}
	defer proposal_close(&c)
	path, perr := strings.concatenate({root, "/", PROPOSAL_DIR, "/", PROPOSAL_DB}, context.temp_allocator)
	if perr != nil {return nil, 0, false, .Out_Of_Memory}
	name, nerr := strings.clone_to_cstring(path, context.temp_allocator)
	if nerr != nil {return nil, 0, false, .Out_Of_Memory}
	// Read and write: a journal that a killed writer left may be rolled back.
	if rc := sqlite3_open_v2(name, &c.db, PROPOSAL_OPEN_FLAGS, nil); rc != 0 {return nil, 0, false, proposal_rc(rc)}
	named, found, ok := named_meta(c.dir, PROPOSAL_DB)
	if !ok || !found || named.inode != file.inode || named.device != file.device {return nil, 0, false, .Unsafe_Store}
	if sqlite3_busy_timeout(c.db, PROPOSAL_LIST_BUSY_MS) != 0 {return nil, 0, false, .IO}
	proposal_exec(c.db, "PRAGMA trusted_schema = OFF") or_return
	// proposal_decide calls an age of exactly the lifetime expired.
	cutoff := now_sec - wb.PROPOSAL_EXPIRY_SECONDS if now_sec >= min(i64) + wb.PROPOSAL_EXPIRY_SECONDS else min(i64)
	#assert(MAX_PREVIEW_BYTES == 65536 && MAX_PROPOSAL_LIST == 256)
	stmt := proposal_prepare(
		c.db,
		"SELECT proposal_id,drone_id,origin,created_at,length(CAST(preview_json AS BLOB))," +
		"CASE WHEN length(CAST(preview_json AS BLOB))<=65536 THEN preview_json ELSE '' END " +
		"FROM proposals WHERE status='Pending' AND created_at>?1 ORDER BY created_at,proposal_id LIMIT 257",
		{cutoff},
	) or_return
	defer sqlite3_finalize(stmt)
	out, err := make([dynamic]Proposal_Row, a)
	if err != nil {return nil, 0, false, .Out_Of_Memory}
	seen := 0
	for {
		rc := sqlite3_step(stmt)
		if rc == 101 {break}
		if rc != 100 {return nil, 0, false, proposal_rc(rc)}
		seen += 1
		if seen > MAX_PROPOSAL_LIST {
			more = true
			break
		}
		row, skip := proposal_list_row(stmt, a) or_return
		if skip {
			hidden += 1
			continue
		}
		if _, e := append(&out, row); e != nil {return nil, 0, false, .Out_Of_Memory}
	}
	return out[:], hidden, more, .None // safety: the entries live in the caller's arena, which is released whole; the slice is never deleted.
}
