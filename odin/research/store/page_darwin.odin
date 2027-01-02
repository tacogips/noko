#+build darwin
package researchstore

import rs ".."
import "../../sqlitefile"
import "core:crypto/sha2"
import "core:mem"
import "core:strings"
import "core:sys/posix"

Page_Directory :: struct {
	device, inode: u64,
}

Page :: struct {
	allocator: mem.Allocator,
	rows: []rs.Page_Row, // owns the full allocation, including the unused tail
	used: int,
	next: Maybe(rs.Page_Token),
}

page_release :: proc(page: ^Page) {
	if page.rows != nil {delete(page.rows, page.allocator)}
	page^ = {}
}

@(private)
Page_Open :: struct {
	bound: Page_Directory,
	dir: posix.FD,
	leaf: sqlitefile.Leaf,
}

@(private)
SQLite_File :: struct {
	methods: ^SQLite_Read_Methods,
}

@(private)
SQLite_Read_Methods :: struct {
	version: i32,
	close: proc "c" (file: ^SQLite_File) -> i32,
	read: proc "c" (file: ^SQLite_File, out: rawptr, n: i32, offset: i64) -> i32,
}

@(private)
Page_Stamp :: struct {
	header: [100]u8,
	stat: [5]u64, // size, mtime seconds/nanoseconds, ctime seconds/nanoseconds
}

@(private)
page_no_wal :: proc(dir: posix.FD) -> bool {
	stat: posix.stat_t
	for name in ([2]cstring{"research.db-wal", "research.db-shm"}) {
		if posix.fstatat(dir, name, &stat, {.SYMLINK_NOFOLLOW}) == .OK || posix.errno() != .ENOENT {
			return false
		}
	}
	return true
}

// Use only the public sqlite3_file and sqlite3_io_methods prefix. The file
// pointer is borrowed for xRead and may only be closed by SQLite.
@(private)
page_header :: proc(db: rawptr, head: ^[100]u8) -> Error {
	file: ^SQLite_File
	FCNTL_FILE_POINTER :: 7
	if sqlite3_file_control(db, "main", FCNTL_FILE_POINTER, &file) != 0 ||
	   file == nil || file.methods == nil || file.methods.version < 1 || file.methods.read == nil {
		return .Io
	}
	rc := file.methods.read(file, head, i32(len(head^)), 0)
	if rc != 0 {return rc_error(rc)}
	if string(head[:16]) != "SQLite format 3\x00" {return .Corrupt}
	if head[18] != 1 || head[19] != 1 {return .Invalid}
	return .None
}

@(private)
page_finish_stmt :: proc(stmt: rawptr, err: Error) -> Error {
	rc := sqlite3_finalize(stmt)
	return err != .None ? err : rc_error(rc)
}

@(private)
page_check_journal :: proc(db: rawptr, has_header: bool) -> Error {
	if sqlite3_db_readonly(db, "main") != 1 {return .Invalid}
	if has_header {
		head: [100]u8
		page_header(db, &head) or_return
	}
	stmt := prepare(db, "SELECT CAST(journal_mode AS BLOB) FROM pragma_journal_mode") or_return
	err := page_read_journal(stmt)
	return page_finish_stmt(stmt, err)
}

@(private)
page_read_journal :: proc(stmt: rawptr) -> Error {
	found := step(stmt) or_return
	if !found {return .Corrupt}
	mode: [6]u8
	n := page_copy_blob(stmt, 0, mode[:]) or_return
	if string(mode[:n]) != "delete" {return .Invalid}
	return .None
}

@(private)
page_stat :: proc(open: ^Page_Open, root: string) -> ([5]u64, Error) {
	leaf, bound: posix.stat_t
	path: [4097]u8
	copy(path[:], root)
	if posix.lstat(cstring(&path[0]), &bound) != .OK ||
	   u32(transmute(posix._mode_t)bound.st_mode) != 0o040700 ||
	   u32(bound.st_uid) != u32(posix.geteuid()) ||
	   open.bound != (Page_Directory{u64(bound.st_dev), u64(bound.st_ino)}) {
		return {}, .Invalid
	}
	if posix.fstatat(open.dir, DB_NAME, &leaf, {.SYMLINK_NOFOLLOW}) != .OK ||
	   !sqlitefile.private_file(leaf) ||
	   open.leaf != (sqlitefile.Leaf{u64(leaf.st_dev), u64(leaf.st_ino)}) {
		return {}, .Invalid
	}
	if leaf.st_size < 100 || !page_no_wal(open.dir) {return {}, .Invalid}
	return {u64(leaf.st_size), u64(leaf.st_mtim.tv_sec), u64(leaf.st_mtim.tv_nsec),
		u64(leaf.st_ctim.tv_sec), u64(leaf.st_ctim.tv_nsec)}, .None
}

// Fixed-width framed digest of the authority and observed snapshot. It is a
// continuation check, with authorization enforced separately by the owner key.
@(private)
page_digest :: proc(open: ^Page_Open, stamp: ^Page_Stamp, owner: u64, limit: int, anchor: rs.Thread_Ref) -> rs.Page_Digest {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, transmute([]u8)string("noko/research/page/v1\x00"))
	for value in ([4]u64{open.bound.device, open.bound.inode, open.leaf.device, open.leaf.inode}) {
		encoded := u64be(value)
		sha2.update(&ctx, ([^]u8)(&encoded)[:size_of(encoded)])
	}
	sha2.update(&ctx, stamp.header[:])
	for value in stamp.stat {
		encoded := u64be(value)
		sha2.update(&ctx, ([^]u8)(&encoded)[:size_of(encoded)])
	}
	host := u64be(owner)
	sha2.update(&ctx, ([^]u8)(&host)[:size_of(host)])
	sha2.update(&ctx, transmute([]u8)string("all-topics/all-states/id-ascending\x00"))
	width := u64be(limit)
	sha2.update(&ctx, ([^]u8)(&width)[:size_of(width)])
	key := anchor
	sha2.update(&ctx, key.bytes[:])
	out: rs.Page_Digest
	sha2.final(&ctx, out[:])
	return out
}

@(private)
page_copy_blob :: proc(stmt: rawptr, col: i32, buffer: []u8) -> (int, Error) {
	if sqlite3_column_type(stmt, col) != 4 {return 0, .Corrupt}
	n := int(sqlite3_column_bytes(stmt, col))
	if n <= 0 || n > len(buffer) {return 0, .Corrupt}
	data := sqlite3_column_blob(stmt, col)
	if data == nil {return 0, .Resource}
	copy(buffer, ([^]u8)(data)[:n])
	return n, .None
}

@(private)
page_row :: proc(stmt: rawptr, row: ^rs.Page_Row) -> Error {
	owner := col_int(stmt, 0) or_return
	id: [rs.REF_BYTES]u8
	n := page_copy_blob(stmt, 1, id[:]) or_return
	ref, canonical := rs.page_ref_parse(string(id[:n]))
	if !canonical {return .Corrupt}
	row.ref, row.owner = ref, u64(owner)
	row.topic_len = page_copy_blob(stmt, 2, row.topic[:]) or_return
	if _, valid := rs.topic_normalize(string(row.topic[:row.topic_len])); !valid {return .Corrupt}
	status := col_int(stmt, 3) or_return
	failed := col_int(stmt, 4) or_return
	revision := col_int(stmt, 5) or_return
	if status < 0 || status > 1 || failed < 0 || failed > 1 || revision < 0 {return .Corrupt}
	row.status, row.failed, row.revision = rs.Status(status), failed == 1, u64(revision)
	return .None
}

@(private)
PAGE_COLUMNS :: "SELECT owner,CASE WHEN length(id)=36 THEN id END," +
	"CASE WHEN length(topic)<=70 THEN topic END,status,failed,revision FROM threads WHERE "
#assert(rs.REF_BYTES == 36 && rs.PAGE_TOPIC_BYTES == 70)

@(private)
PAGE_SQL_MUTANT :: #config(RESEARCH_PAGE_SQL_MUTANT, "")

when PAGE_SQL_MUTANT == "owner" {
	@(private) PAGE_OWNER :: "?1=?1"
} else {
	@(private) PAGE_OWNER :: "owner=?1"
}

when PAGE_SQL_MUTANT == "inclusive" {
	@(private) PAGE_AFTER :: " AND id>=?2"
} else {
	@(private) PAGE_AFTER :: " AND id>?2"
}

@(private)
PAGE_FIRST_SQL :: PAGE_COLUMNS + PAGE_OWNER + " ORDER BY id ASC LIMIT ?2"

@(private)
PAGE_NEXT_SQL :: PAGE_COLUMNS + PAGE_OWNER + PAGE_AFTER + " ORDER BY id ASC LIMIT ?3"

@(private)
page_anchor_exists :: proc(c: ^Conn, owner: u64, anchor: rs.Thread_Ref) -> (exists: bool, err: Error) {
	ref := anchor
	anchor_sql :: "SELECT 1 FROM threads WHERE owner=?1 AND id=?2"
	stmt := prepare(c.db, c.version == SCHEMA_VERSION ? anchor_sql + THREAD_VISIBLE : anchor_sql, owner_key(owner), ref_text(&ref)) or_return
	found, step_err := step(stmt)
	return found, page_finish_stmt(stmt, step_err)
}

@(private)
page_collect :: proc(stmt: rawptr, page: ^Page, builder: ^rs.Page_Builder) -> Error {
	for {
		found := step(stmt) or_return
		if !found {return .None}
		candidate: rs.Page_Row
		page_row(stmt, &candidate) or_return
		switch rs.page_add(builder, len(page.rows), &candidate) {
		case .Reject: return .Corrupt
		case .Lookahead: // validated without extending the allocation
		case .Emit: page.rows[builder.count - 1] = candidate
		}
	}
}

when ODIN_TEST {
	@(private, thread_local)
	page_read_barrier: proc()
}

@(private)
page_read :: proc(c: ^Conn, open: ^Page_Open, root: string, owner: u64, request: rs.Page_Request, page: ^Page) -> Error {
	stamp: Page_Stamp
	page_header(c.db, &stamp.header) or_return
	stamp.stat = page_stat(open, root) or_return
	when ODIN_TEST {if page_read_barrier != nil {page_read_barrier()}}
	ref: Maybe(rs.Thread_Ref)
	if cursor, ok := request.cursor.?; ok {
		present := page_anchor_exists(c, owner, cursor.anchor) or_return
		actual := page_digest(open, &stamp, owner, request.limit, cursor.anchor)
		if !rs.page_scope_matches(cursor, actual, present) {return .Stale_Page}
		ref = cursor.anchor
	}

	rows, alloc_err := make([]rs.Page_Row, request.limit, page.allocator)
	if alloc_err != nil {return .Resource}
	page.rows = rows
	first: cstring = c.version == SCHEMA_VERSION ? PAGE_COLUMNS + PAGE_OWNER + THREAD_VISIBLE + " ORDER BY id ASC LIMIT ?2" : PAGE_FIRST_SQL
	next: cstring = c.version == SCHEMA_VERSION ? PAGE_COLUMNS + PAGE_OWNER + PAGE_AFTER + THREAD_VISIBLE + " ORDER BY id ASC LIMIT ?3" : PAGE_NEXT_SQL
	stmt: rawptr
	bound := i64(request.limit + 1)
	if anchor, ok := ref.?; ok {
		stmt = prepare(c.db, next, owner_key(owner), ref_text(&anchor), bound) or_return
	} else {
		stmt = prepare(c.db, first, owner_key(owner), bound) or_return
	}
	builder := rs.Page_Builder{owner = owner, last = ref}
	err := page_collect(stmt, page, &builder)
	page_finish_stmt(stmt, err) or_return
	last := page_stat(open, root) or_return
	if last != stamp.stat {return .Invalid}
	page.used = builder.count
	if anchor, ok := rs.page_next(builder).?; ok {
		page.next = rs.page_cursor_token({anchor, page_digest(open, &stamp, owner, request.limit, anchor)})
	}
	return .None
}

// On success the caller owns the entire row allocation and releases it with
// page_release. On any error the result is empty.
read_page :: proc(root: string, bound: Page_Directory, owner: u64, request: rs.Page_Request,
                  allocator := context.allocator) -> (Page, Error) {
	if owner == 0 || !rs.page_limit_valid(request.limit) || strings.index_byte(root, 0) >= 0 {
		return {}, .Invalid
	}
	page := Page{allocator = allocator}
	c: Conn
	open := Page_Open{bound = bound, dir = -1}
	err := open_into(&c, root, false, false, &open)
	if err == .None {err = page_read(&c, &open, root, owner, request, &page)}
	if c.in_txn {
		end := exec(c.db, err == .None ? "COMMIT" : "ROLLBACK")
		if err == .None {err = end}
	}
	if c.db != nil {
		rc := sqlite3_close(c.db)
		if err == .None {err = rc_error(rc)}
	}
	if open.dir >= 0 && posix.close(open.dir) != .OK && err == .None {err = .Io}
	if err != .None {
		page_release(&page)
		return {}, err
	}
	return page, .None
}
