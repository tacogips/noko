#+build darwin
package cache

// Capacity eviction. Every rank is checked and summed once. A store over
// capacity is then walked in pages over the LRU index, so scratch does not grow
// with the number of rows. All of it runs in the caller's writer transaction.

import policy "../cachepolicy"
import "core:strings"

// The last rank of a page, where the next page starts. The names borrow the
// page, which is safe because the statement copies them before rows are read.
@(private)
Cursor :: struct {
	seq:        i64,
	scope, key: string,
}

// The type of every rank and the checked sum of the stored sizes. Keeps nothing.
@(private)
ranked_total :: proc(db: rawptr, arena: ^Arena) -> (total: i64, err: Error) {
	stmt := prepare(db, "SELECT access_seq,scope,key,byte_count,protected FROM cache_entries") or_return
	defer finalize(stmt)
	for {
		found := step(stmt) or_return
		if !found {
			return total, .None
		}
		_ = column_int(stmt, 0) or_return
		if sqlite3_column_type(stmt, 1) != SQLITE_TEXT || sqlite3_column_type(stmt, 2) != SQLITE_TEXT {
			return 0, .Foreign_Database
		}
		bytes := column_int(stmt, 3) or_return
		_ = column_int(stmt, 4) or_return
		if bytes < 0 || bytes > max(i64) - total {
			return 0, .Foreign_Database
		}
		total += bytes
		when CACHE_FAULTS {
			if arena.probe != nil {
				arena.probe.ranked += 1
			}
		}
	}
}

// Copy one name into reused storage. A short copy refuses the whole eviction:
// a later row is never taken in place of one that could not be held.
@(private)
keep_candidate :: proc(b: ^strings.Builder, stmt: rawptr, col: i32) -> (name: string, err: Error) {
	view := column_view(stmt, col) or_return
	strings.builder_reset(b)
	if strings.write_string(b, view) != len(view) {
		return "", .Io
	}
	return strings.to_string(b^), .None
}

// The next ranks in binary (sequence, scope, key) order, read to their end. The
// order must be the one policy.next_victim compares, or a later page could hold
// the victim. The collation of the continuation is named on the parameters: on
// the columns it would cut the index range down to the sequence.
@(private)
read_page :: proc(db: rawptr, page: ^Eviction_Page, after: Maybe(Cursor), arena: ^Arena) -> (n: int, err: Error) {
	stmt: rawptr
	if last, ok := after.?; ok {
		stmt = prepare(db, "SELECT access_seq,scope,key,byte_count,protected FROM cache_entries WHERE (access_seq,scope,key)>(?1,?2 COLLATE BINARY,?3 COLLATE BINARY) ORDER BY access_seq,scope COLLATE BINARY,key COLLATE BINARY LIMIT ?4", last.seq, last.scope, last.key, i64(EVICT_PAGE)) or_return
	} else {
		stmt = prepare(db, "SELECT access_seq,scope,key,byte_count,protected FROM cache_entries ORDER BY access_seq,scope COLLATE BINARY,key COLLATE BINARY LIMIT ?1", i64(EVICT_PAGE)) or_return
	}
	defer finalize(stmt)
	for n < EVICT_PAGE {
		found := step(stmt) or_return
		if !found {
			break
		}
		row: policy.Row_Rank
		row.seq = column_int(stmt, 0) or_return
		row.scope = keep_candidate(&page.scopes[n], stmt, 1) or_return
		row.key = keep_candidate(&page.keys[n], stmt, 2) or_return
		row.bytes = column_int(stmt, 3) or_return
		flag := column_int(stmt, 4) or_return
		row.protected = flag != 0
		page.ranks[n] = row
		n += 1
		when CACHE_FAULTS {
			if arena.probe != nil {
				arena.probe.walked += 1
			}
		}
	}
	return n, .None
}

// Delete the least unprotected ranks until the total is within capacity.
@(private)
evict :: proc(db: rawptr, limits: Policy, arena: ^Arena) -> (count: i64, err: Error) {
	total := ranked_total(db, arena) or_return
	if total <= limits.max_bytes {
		return 0, .None
	}
	if arena.page == nil {
		// lifetime: the operation arena owns the page and its builders.
		arena.page = new(Eviction_Page)
		if arena.page == nil {
			return 0, .Io
		}
	}
	page := arena.page
	after: Maybe(Cursor)
	for {
		n := read_page(db, page, after, arena) or_return
		more := n == EVICT_PAGE
		if more {
			last := page.ranks[n - 1]
			after = Cursor{last.seq, last.scope, last.key}
		}
		for total > limits.max_bytes && n > 0 {
			index, decision := policy.next_victim(page.ranks[:n], total, limits.max_bytes)
			if decision != .Evict {
				break // only protected rows are left on this page
			}
			victim := page.ranks[index]
			changed := execute(db, "DELETE FROM cache_entries WHERE scope=?1 COLLATE BINARY AND key=?2 COLLATE BINARY", victim.scope, victim.key) or_return
			if changed != 1 {
				return 0, .Io
			}
			total -= victim.bytes
			count += 1
			n -= 1
			page.ranks[index] = page.ranks[n]
			when CACHE_FAULTS {
				if probe := arena.probe; probe != nil {
					probe.deleted += 1
					if probe.deleted == probe.fail_after_delete {
						probe.failed_after_delete = true
						return 0, .Io
					}
				}
			}
		}
		if total <= limits.max_bytes {
			return count, .None
		}
		if !more {
			return count, .Protected_Capacity
		}
	}
}
