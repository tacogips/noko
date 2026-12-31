#+build darwin
package gmail

// Local durable collection store over Hako's pinned SQLite archive. The
// archive comes from the locked task build:hako-sqlite and the system libsqlite
// is never linked. One database file lives under a private root that the host
// names. Each commit is one immediate transaction that compares the generation
// before it writes. Columns are copied before a statement steps.

import "core:mem"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import "core:unicode/utf8"

foreign import sqlite "../../../vendor/hako/.raven/libhako_sqlite.a"
foreign sqlite {
	@(private)
	sqlite3_open_v2 :: proc "c" (name: cstring, db: ^rawptr, flags: i32, vfs: cstring) -> i32 ---
	@(private)
	sqlite3_close :: proc "c" (db: rawptr) -> i32 ---
	@(private)
	sqlite3_exec :: proc "c" (db: rawptr, sql: cstring, cb: rawptr, arg: rawptr, err: ^cstring) -> i32 ---
	@(private)
	sqlite3_busy_timeout :: proc "c" (db: rawptr, ms: i32) -> i32 ---
	@(private)
	sqlite3_prepare_v2 :: proc "c" (db: rawptr, sql: cstring, n: i32, stmt: ^rawptr, tail: ^cstring) -> i32 ---
	@(private)
	sqlite3_step :: proc "c" (stmt: rawptr) -> i32 ---
	@(private)
	sqlite3_finalize :: proc "c" (stmt: rawptr) -> i32 ---
	@(private)
	sqlite3_reset :: proc "c" (stmt: rawptr) -> i32 ---
	@(private)
	sqlite3_bind_int64 :: proc "c" (stmt: rawptr, index: i32, value: i64) -> i32 ---
	@(private)
	sqlite3_bind_text :: proc "c" (stmt: rawptr, index: i32, value: rawptr, n: i32, destructor: rawptr) -> i32 ---
	@(private)
	sqlite3_column_text :: proc "c" (stmt: rawptr, col: i32) -> rawptr ---
	@(private)
	sqlite3_column_bytes :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
	@(private)
	sqlite3_column_int64 :: proc "c" (stmt: rawptr, col: i32) -> i64 ---
	@(private)
	sqlite3_changes :: proc "c" (db: rawptr) -> i32 ---
}

@(private)
SQLITE_OK :: 0
@(private)
SQLITE_ROW :: 100
@(private)
SQLITE_DONE :: 101
@(private)
OPEN_READONLY :: 0x1
@(private)
OPEN_READWRITE :: 0x2
@(private)
OPEN_CREATE :: 0x4
@(private)
OPEN_NOFOLLOW :: 0x01000000
@(private)
SCHEMA_VERSION :: 1
// The longest wait for a lock that another holder has.
@(private)
BUSY_WAIT :: 2 * time.Second
@(private)
EMPTY: [1]u8

Store :: struct {
	db: rawptr,
	// Set only by tests, to write between two reads of one load.
	// lifetime: owned by the test for as long as it uses the store.
	after_rows:      proc(data: rawptr),
	after_rows_data: rawptr,
}

// Whether anything stands at path. known is false when that could not be
// learned: only present false with known true says that nothing is there.
store_present :: proc(path: string) -> (present, known: bool) {
	cpath, err := strings.clone_to_cstring(path, context.temp_allocator)
	if err != nil || cpath == nil {return false, false}
	info: posix.stat_t
	if posix.stat(cpath, &info) == .OK {return true, true}
	return false, posix.errno() == .ENOENT
}

// Open the database file. Read-only opens never create or repair anything.
store_open :: proc(path: string, write: bool) -> (Store, Status) {
	return store_open_flags(path, OPEN_READWRITE | OPEN_CREATE if write else OPEN_READONLY, write)
}

@(private)
store_open_collection :: proc(env: ^Env, initialize: bool, deadline: time.Duration) -> (Store, Status) {
	path := store_path(env)
	if env.live == nil {return store_open(path, true)}
	if !collection_live(env) {return {}, .Cancelled}
	// The host opens the namespace without symlinks and creates a private
	// file only for Collect. Resume never creates a schema.
	return store_open_flags(path, OPEN_READWRITE | OPEN_NOFOLLOW, initialize, env, deadline)
}

@(private)
store_open_flags :: proc(path: string, flags: i32, initialize: bool, env: ^Env = nil, deadline: time.Duration = 0) -> (Store, Status) {
	if len(path) == 0 || strings.contains_rune(path, 0) {return {}, .Storage}
	cpath, cerr := strings.clone_to_cstring(path, context.temp_allocator)
	if cerr != nil || cpath == nil {return {}, .Storage}
	s: Store
	if sqlite3_open_v2(cpath, &s.db, flags, nil) != SQLITE_OK {
		store_close(&s)
		return {}, .Storage
	}
	if sqlite3_busy_timeout(s.db, i32(BUSY_WAIT / time.Millisecond)) != SQLITE_OK {
		store_close(&s)
		return {}, .Storage
	}
	if env != nil && commit_wait(&s, env, deadline) {
		store_close(&s)
		return {}, .Timeout
	}
	if initialize {
		st := initialize_schema(&s, env, deadline)
		if st != .Ok {
			store_close(&s)
			return {}, st
		}
	}
	return s, .Ok
}

@(private)
initialize_schema :: proc(s: ^Store, env: ^Env, deadline: time.Duration) -> Status {
	if env == nil {return .Ok if exec(s, SCHEMA) else .Storage}
	if st := collection_begin_write(s, env, deadline); st != .Ok {return st}
	if !exec(s, SCHEMA) {return tx_finish(s, .Storage)}
	return tx_finish(s, .Ok if collection_live(env) else .Cancelled)
}

@(private)
store_close_checked :: proc(s: ^Store) -> bool {
	if s.db != nil && sqlite3_close(s.db) != SQLITE_OK {return false}
	s.db = nil
	return true
}

store_close :: proc(s: ^Store) {
	_ = store_close_checked(s)
}

@(private)
SCHEMA :: `
CREATE TABLE IF NOT EXISTS heads(key TEXT PRIMARY KEY, bound TEXT NOT NULL, version INTEGER NOT NULL, gen INTEGER NOT NULL, cursor TEXT NOT NULL, done INTEGER NOT NULL, calls INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS rows(key TEXT NOT NULL, id TEXT NOT NULL, thread TEXT NOT NULL, snippet TEXT NOT NULL, PRIMARY KEY(key, id));
CREATE TABLE IF NOT EXISTS attachments(key TEXT NOT NULL, message TEXT NOT NULL, att TEXT NOT NULL, part TEXT NOT NULL, filename TEXT NOT NULL, mime TEXT NOT NULL, size INTEGER NOT NULL, status TEXT NOT NULL, category TEXT NOT NULL, summary TEXT NOT NULL, PRIMARY KEY(key, message, att));
CREATE TABLE IF NOT EXISTS cursors(key TEXT NOT NULL, tok TEXT NOT NULL, PRIMARY KEY(key, tok));
CREATE TABLE IF NOT EXISTS budgets(key TEXT PRIMARY KEY, requests INTEGER NOT NULL, bytes INTEGER NOT NULL, refs INTEGER NOT NULL, epoch INTEGER NOT NULL, pend_requests INTEGER NOT NULL, pend_bytes INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS mailboxes(account TEXT PRIMARY KEY, address TEXT NOT NULL);
`

// Runs fixed SQL, without any allocation. Transaction commands go through here:
// SQLite takes SQL that could not be copied for empty SQL and reports success,
// which would leave a transaction open or never start one.
@(private)
command :: proc(s: ^Store, sql: cstring) -> bool {
	return sqlite3_exec(s.db, sql, nil, nil, nil) == SQLITE_OK
}

// Runs SQL that is built at run time.
@(private)
exec :: proc(s: ^Store, sql: string) -> bool {
	c, err := strings.clone_to_cstring(sql, context.temp_allocator)
	if err != nil || c == nil {return false}
	return command(s, c)
}

@(private)
Stmt :: struct {
	h: rawptr,
}

// Statements prepared and page attachments read by insert_page, on this thread.
// Tests read them.
@(private, thread_local)
statements_prepared: int
@(private, thread_local)
attachments_visited: int

@(private)
prepare :: proc(s: ^Store, sql: string) -> (st: Stmt, ok: bool) {
	when ODIN_TEST {statements_prepared += 1}
	c, err := strings.clone_to_cstring(sql, context.temp_allocator)
	if err != nil || c == nil {return {}, false}
	// SQL without a statement is accepted and leaves no handle.
	if sqlite3_prepare_v2(s.db, c, -1, &st.h, nil) != SQLITE_OK || st.h == nil {return {}, false}
	return st, true
}

@(private)
bind_text :: proc(st: Stmt, index: i32, v: string) -> bool {
	p: rawptr = &EMPTY[0]
	if len(v) > 0 {p = raw_data(v)}
	return sqlite3_bind_text(st.h, index, p, i32(len(v)), rawptr(~uintptr(0))) == SQLITE_OK
}

@(private)
bind_int :: proc(st: Stmt, index: i32, v: u64) -> bool {
	return sqlite3_bind_int64(st.h, index, i64(v)) == SQLITE_OK
}

@(private)
col_text :: proc(st: Stmt, col: i32, a: mem.Allocator) -> string {
	n := int(sqlite3_column_bytes(st.h, col))
	p := sqlite3_column_text(st.h, col)
	if n == 0 || p == nil {return ""}
	return strings.clone(string(([^]u8)(p)[:n]), a)
}

// A column that must be kept: false when the copy had no memory.
@(private)
col_kept :: proc(st: Stmt, col: i32, a: mem.Allocator, out: ^string) -> bool {
	out^ = col_text(st, col, a)
	return len(out^) == int(sqlite3_column_bytes(st.h, col))
}

// The bytes of a TEXT column, borrowed until the statement steps or ends. False
// when they are longer than limit or could not be read. The caller asks the
// stored type first.
@(private)
col_view :: proc(st: Stmt, col: i32, limit: int) -> (string, bool) {
	n := int(sqlite3_column_bytes(st.h, col))
	if n > limit {return "", false}
	if n == 0 {return "", true}
	p := sqlite3_column_text(st.h, col)
	if p == nil {return "", false}
	return string(([^]u8)(p)[:n]), true
}

// Key binds principal, account, operation, query, page size and version. It is
// empty when there is no memory for it, so a cut key never names another
// collection.
collection_key :: proc(principal: string, req: Request, allocator: mem.Allocator) -> string {
	number: [20]u8
	first := strconv.write_int(number[:], i64(req.first), 10)
	key, err := strings.concatenate({"v1\x1f", principal, "\x1f", req.account, "\x1fmessages\x1f", req.q, "\x1f", first}, allocator)
	return key if err == nil else ""
}

// store_bind_mailbox binds an account name to the mailbox address that was seen
// first and compares every later one with it, so mail of two users never mixes.
// The first writer wins, also between two processes. Denied means another
// address. The address is compared and stored in lower case.
store_bind_mailbox :: proc(s: ^Store, account, address: string) -> Status {
	lower, lerr := strings.to_lower(address, context.temp_allocator)
	if lerr != nil {return .Storage}
	return store_bind_lower(s, account, lower)
}

// store_bind_mailbox for an address that the caller already put in lower case,
// so that the bytes it checked are the bytes that are stored.
@(private)
store_bind_lower :: proc(s: ^Store, account, lower: string) -> Status {
	w, wok := prepare(s, "INSERT OR IGNORE INTO mailboxes(account,address) VALUES(?1,?2)")
	if !wok {return .Storage}
	written := bind_text(w, 1, account) && bind_text(w, 2, lower) && sqlite3_step(w.h) == SQLITE_DONE
	sqlite3_finalize(w.h)
	if !written {return .Storage}
	r, rok := prepare(s, "SELECT address FROM mailboxes WHERE account=?1")
	if !rok {return .Storage}
	defer sqlite3_finalize(r.h)
	if !bind_text(r, 1, account) || sqlite3_step(r.h) != SQLITE_ROW {return .Storage}
	// A lost copy says nothing about which mailbox is bound.
	stored: string
	if !col_kept(r, 0, context.temp_allocator, &stored) {return .Storage}
	same := stored == lower
	when MUTANT == "mailbox_unbound" {
		same = true
	}
	return .Ok if same else .Denied
}

// Check again after obtaining the write lock and before publishing a
// workflow checkpoint. Direct callers keep the ordinary SQLite path.
@(private)
collection_bind :: proc(s: ^Store, account, lower: string, env: ^Env, deadline: time.Duration) -> Status {
	if env.live == nil {return store_bind_lower(s, account, lower)}
	if st := collection_begin_write(s, env, deadline, true); st != .Ok {return st}
	st := store_bind_lower(s, account, lower)
	if st == .Ok && !collection_lease_live(env) {st = .Cancelled}
	return tx_finish(s, st)
}

@(private)
collection_create :: proc(s: ^Store, key: string, env: ^Env, deadline: time.Duration) -> Status {
	if env.live == nil {return store_create(s, key)}
	if st := collection_begin_write(s, env, deadline); st != .Ok {return st}
	st := store_create(s, key)
	if st == .Ok && !collection_live(env) {st = .Cancelled}
	return tx_finish(s, st)
}

@(private)
collection_begin_write :: proc(s: ^Store, env: ^Env, deadline: time.Duration, lease := false) -> Status {
	if env != nil && env.live != nil {
		if commit_wait(s, env, deadline) {return .Timeout}
		if !collection_live(env) || (lease && !collection_lease_live(env)) {return .Cancelled}
	}
	if !command(s, "BEGIN IMMEDIATE") {return .Storage}
	if env != nil && env.live != nil &&
	   (!collection_live(env) || (lease && !collection_lease_live(env))) {
		return tx_finish(s, .Cancelled)
	}
	return .Ok
}

// store_create makes a fresh head. Returns Invalid when one already exists.
store_create :: proc(s: ^Store, key: string) -> Status {
	st, ok := prepare(s, "INSERT OR IGNORE INTO heads(key,bound,version,gen,cursor,done,calls) VALUES(?1,?1,?2,0,'',0,0)")
	if !ok {return .Storage}
	defer sqlite3_finalize(st.h)
	if !bind_text(st, 1, key) || !bind_int(st, 2, SCHEMA_VERSION) {return .Storage}
	if sqlite3_step(st.h) != SQLITE_DONE {return .Storage}
	if sqlite3_changes(s.db) != 1 {return .Invalid}
	return .Ok
}

// store_load rebuilds the collection of one key. found is false when the key
// has no head. A bound or version mismatch is Storage, never a silent restart.
// Head, rows, attachments and cursors are read in one transaction, so they all
// belong to one committed generation. Nothing is published unless that
// transaction ends cleanly.
store_load :: proc(s: ^Store, key: string, allocator: mem.Allocator) -> (c: Collection, found: bool, status: Status) {
	if !command(s, "BEGIN") {return {}, false, .Storage}
	loaded := collection_make(allocator)
	there, st := load_snapshot(s, key, &loaded, allocator)
	// Every statement is finalized by now, so the transaction can end.
	if !command(s, "COMMIT") {
		command(s, "ROLLBACK")
		st = .Storage
	}
	if st != .Ok || !there {
		collection_destroy(&loaded)
		return {}, false, st
	}
	return loaded, true, .Ok
}

// Fills c inside the caller's transaction. The caller destroys c on failure.
@(private)
load_snapshot :: proc(s: ^Store, key: string, c: ^Collection, allocator: mem.Allocator) -> (found: bool, status: Status) {
	// The last column says that every number and text has the stored type, and
	// that the numbers are in range. A BLOB cursor reads as text but never
	// compares equal to it.
	h, ok := prepare(s, "SELECT bound,version,gen,cursor,done,calls,typeof(bound)='text' AND typeof(version)='integer' AND typeof(gen)='integer' AND typeof(done)='integer' AND typeof(calls)='integer' AND typeof(cursor)='text' AND gen>=0 AND calls>=0 AND done IN (0,1) FROM heads WHERE key=?1")
	if !ok {return false, .Storage}
	defer sqlite3_finalize(h.h)
	if !bind_text(h, 1, key) {return false, .Storage}
	rc := sqlite3_step(h.h)
	if rc == SQLITE_DONE {return false, .Ok}
	if rc != SQLITE_ROW || sqlite3_column_int64(h.h, 6) != 1 {return false, .Storage}
	// Everything is bounded before it is copied.
	bound, bound_ok := col_view(h, 0, len(key))
	if !bound_ok || bound != key || sqlite3_column_int64(h.h, 1) != SCHEMA_VERSION {return false, .Storage}
	c.gen = u64(sqlite3_column_int64(h.h, 2))
	if c.gen > MAX_PAGES {return false, .Storage}
	cursor, cursor_ok := col_view(h, 3, MAX_TEXT)
	if !cursor_ok {return false, .Storage}
	copied: bool
	if c.cursor, copied = clone_checked(cursor, allocator); !copied {return false, .Storage}
	c.done = sqlite3_column_int64(h.h, 4) == 1
	c.calls = u64(sqlite3_column_int64(h.h, 5))
	// The head before the first page, a head with a page to read, or the end.
	// Any other shape would skip pages or start over.
	switch {
	case c.gen == 0:
		if c.done || c.cursor != "" {return false, .Storage}
	case c.done:
		if c.cursor != "" {return false, .Storage}
	case c.cursor == "":
		return false, .Storage
	}
	if st := load_rows(s, key, c, allocator); st != .Ok {return false, st}
	if s.after_rows != nil {s.after_rows(s.after_rows_data)}
	if st := load_attachments(s, key, c, allocator); st != .Ok {return false, st}
	if st := load_cursors(s, key, c, allocator); st != .Ok {return false, st}
	return true, .Ok
}

// Reads the committed rows. c.gen is already set. A row that no commit could
// have written is Storage: another type, an id that is not valid or not after
// the one before it, a snippet that is too long or not UTF-8, more rows than
// one collection may reference, or a row before the first page. A decoded id
// can repeat although the stored values differ, so the order is judged here.
@(private)
load_rows :: proc(s: ^Store, key: string, c: ^Collection, allocator: mem.Allocator) -> Status {
	r, ok := prepare(s, "SELECT id,thread,snippet,typeof(id)='text' AND typeof(thread)='text' AND typeof(snippet)='text' FROM rows WHERE key=?1 ORDER BY id")
	if !ok {return .Storage}
	defer sqlite3_finalize(r.h)
	if !bind_text(r, 1, key) {return .Storage}
	for {
		step := sqlite3_step(r.h)
		if step == SQLITE_DONE {return .Ok}
		if step != SQLITE_ROW || sqlite3_column_int64(r.h, 3) != 1 {return .Storage}
		if c.gen == 0 || len(c.rows) >= MAX_REFS {return .Storage}
		id, id_ok := col_view(r, 0, MAX_ID)
		thread, thread_ok := col_view(r, 1, MAX_ID)
		snippet, snippet_ok := col_view(r, 2, MAX_METADATA)
		if !id_ok || !thread_ok || !snippet_ok {return .Storage}
		if !valid_id(id) || !valid_id(thread) || !utf8.valid_string(snippet) {return .Storage}
		if len(c.rows) > 0 && c.rows[len(c.rows) - 1].id >= id {return .Storage}
		// Appended first, so that collection_destroy releases a partial row.
		if _, err := append(&c.rows, Item{}); err != nil {return .Storage}
		it := &c.rows[len(c.rows) - 1]
		id_kept, thread_kept, snippet_kept: bool
		it.id, id_kept = clone_checked(id, allocator)
		it.thread, thread_kept = clone_checked(thread, allocator)
		it.snippet, snippet_kept = clone_checked(snippet, allocator)
		if !id_kept || !thread_kept || !snippet_kept {return .Storage}
	}
}

// Reads the consumed cursors. A collection has one for every page but the first
// and at most MAX_PAGES pages. Their contents are judged by history_sound, so
// that replay can still load a malformed history.
@(private)
load_cursors :: proc(s: ^Store, key: string, c: ^Collection, allocator: mem.Allocator) -> Status {
	t, ok := prepare(s, "SELECT tok,typeof(tok)='text' FROM cursors WHERE key=?1 ORDER BY tok")
	if !ok {return .Storage}
	defer sqlite3_finalize(t.h)
	if !bind_text(t, 1, key) {return .Storage}
	for {
		step := sqlite3_step(t.h)
		if step == SQLITE_DONE {return .Ok}
		if step != SQLITE_ROW || sqlite3_column_int64(t.h, 1) != 1 {return .Storage}
		if len(c.cursors) >= MAX_PAGES - 1 {return .Storage}
		tok, tok_ok := col_view(t, 0, MAX_TEXT)
		if !tok_ok {return .Storage}
		if _, err := append(&c.cursors, ""); err != nil {return .Storage}
		kept: bool
		if c.cursors[len(c.cursors) - 1], kept = clone_checked(tok, allocator); !kept {return .Storage}
	}
}

// read_part and attachment_extract write no field longer than these.
@(private = "file")
MAX_STATUS :: 32
@(private = "file")
MAX_SUMMARY :: MAX_SUMMARY_SCALARS * utf8.UTF_MAX

// read_attachment fills at from one stored row. False when a text is longer
// than read_part and attachment_extract write, is not UTF-8, the key is empty or
// there is no memory. The fields kept so far stay with at, which the collection
// owns. message is the id of the parent row, checked by the caller.
@(private = "file")
read_attachment :: proc(a: Stmt, at: ^Attachment, message: string, allocator: mem.Allocator) -> bool {
	Field :: struct {
		col:   i32,
		limit: int,
		out:   ^string,
	}
	fields := [?]Field {
		{1, MAX_ATTACHMENT_ID, &at.key},
		{2, MAX_PART_ID, &at.part},
		{3, MAX_FILENAME, &at.filename},
		{4, MAX_MIME, &at.mime},
		{7, MAX_CATEGORY, &at.category},
		{8, MAX_SUMMARY, &at.summary},
	}
	kept: bool
	if at.message, kept = clone_checked(message, allocator); !kept {return false}
	for f in fields {
		text, ok := col_view(a, f.col, f.limit)
		if !ok || !utf8.valid_string(text) {return false}
		// The writer bounds a summary in scalars, not in bytes. A text of at
		// most that many bytes always fits.
		if f.out == &at.summary && len(text) > MAX_SUMMARY_SCALARS && utf8.rune_count_in_string(text) > MAX_SUMMARY_SCALARS {return false}
		if f.out^, kept = clone_checked(text, allocator); !kept {return false}
	}
	return true
}

// load_attachments reads the committed attachment projections in storage
// order, after the rows. A row that does not parse, has no parent among the
// rows, does not follow the pair before it or is one more than the committed
// pages can hold is Storage, never a silent skip.
@(private)
load_attachments :: proc(s: ^Store, key: string, c: ^Collection, allocator: mem.Allocator) -> Status {
	a, ok := prepare(s, "SELECT message,att,part,filename,mime,size,status,category,summary,typeof(message)='text' AND typeof(att)='text' AND typeof(part)='text' AND typeof(filename)='text' AND typeof(mime)='text' AND typeof(size)='integer' AND typeof(status)='text' AND typeof(category)='text' AND typeof(summary)='text' FROM attachments WHERE key=?1 ORDER BY message,att")
	if !ok {return .Storage}
	defer sqlite3_finalize(a.h)
	if !bind_text(a, 1, key) {return .Storage}
	parent := 0
	// load_snapshot bounds gen, so this cannot overflow.
	most := int(c.gen) * MAX_PAGE_ATTACHMENTS
	for {
		step := sqlite3_step(a.h)
		if step == SQLITE_DONE {return .Ok}
		// Text and fractions would convert to a number.
		if step != SQLITE_ROW || sqlite3_column_int64(a.h, 9) != 1 {return .Storage}
		if len(c.attachments) >= most {return .Storage}
		name, named := col_view(a, 6, MAX_STATUS)
		status, sok := part_status_parse(name)
		size := sqlite3_column_int64(a.h, 5)
		if !named || !sok || size < 0 || size > MAX_COUNT {return .Storage}
		message, message_ok := col_view(a, 0, MAX_ID)
		if !message_ok {return .Storage}
		// Both lists are sorted bytewise, so the parent is only ever ahead.
		for parent < len(c.rows) && c.rows[parent].id < message {parent += 1}
		if parent == len(c.rows) || c.rows[parent].id != message {return .Storage}
		att_key, key_ok := col_view(a, 1, MAX_ATTACHMENT_ID)
		if !key_ok || len(att_key) == 0 {return .Storage}
		if n := len(c.attachments); n > 0 {
			last := c.attachments[n - 1]
			if last.message == message && last.key >= att_key {return .Storage}
		}
		if _, err := append(&c.attachments, Attachment{size = int(size), status = status}); err != nil {return .Storage}
		if !read_attachment(a, &c.attachments[len(c.attachments) - 1], c.rows[parent].id, allocator) {return .Storage}
	}
}

// insert_page writes the rows of one page and the attachments of the rows it
// added, in one pass over both in the order of the message id. by_id is
// item_order and by_message is attachment_order of the page. Each INSERT is
// prepared once, when first used, and finalized before the return. It returns
// false on any failure and the caller rolls back.
@(private)
insert_page :: proc(s: ^Store, key: string, pg: Page, by_id, by_message: []int) -> bool {
	row, part: Stmt
	// A nil statement is finalized as a no-op.
	defer sqlite3_finalize(row.h)
	defer sqlite3_finalize(part.h)
	next := 0
	for i in by_id {
		it := pg.items[i]
		if row.h == nil {
			made: bool
			row, made = prepare(s, "INSERT OR IGNORE INTO rows(key,id,thread,snippet) VALUES(?1,?2,?3,?4)")
			if !made {return false}
		}
		if !(bind_text(row, 1, key) && bind_text(row, 2, it.id) && bind_text(row, 3, it.thread) && bind_text(row, 4, it.snippet)) ||
		   sqlite3_step(row.h) != SQLITE_DONE {
			return false
		}
		// One change means this page added the row, so its attachments belong
		// to the same transaction. An older row keeps its first projection.
		inserted := sqlite3_changes(s.db) == 1
		if sqlite3_reset(row.h) != SQLITE_OK {return false}
		if !inserted {continue}
		for next < len(by_message) && pg.attachments[by_message[next]].message < it.id {
			when ODIN_TEST {attachments_visited += 1}
			next += 1
		}
		for next < len(by_message) && pg.attachments[by_message[next]].message == it.id {
			when ODIN_TEST {attachments_visited += 1}
			if part.h == nil {
				made: bool
				part, made = prepare(s, "INSERT OR IGNORE INTO attachments(key,message,att,part,filename,mime,size,status,category,summary) VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10)")
				if !made {return false}
			}
			if !insert_attachment(s, part, key, pg.attachments[by_message[next]]) {return false}
			next += 1
		}
	}
	return true
}

// Every field is bound again, so nothing of the row before remains.
@(private = "file")
insert_attachment :: proc(s: ^Store, r: Stmt, key: string, a: Attachment) -> bool {
	bound :=
		bind_text(r, 1, key) &&
		bind_text(r, 2, a.message) &&
		bind_text(r, 3, a.key) &&
		bind_text(r, 4, a.part) &&
		bind_text(r, 5, a.filename) &&
		bind_text(r, 6, a.mime) &&
		bind_int(r, 7, u64(a.size)) &&
		bind_text(r, 8, part_status_name(a.status)) &&
		bind_text(r, 9, a.category) &&
		bind_text(r, 10, a.summary)
	return bound && sqlite3_step(r.h) == SQLITE_DONE && sqlite3_reset(r.h) == SQLITE_OK
}

// store_commit_page publishes one page in one immediate transaction. before is
// the generation read at load. after is the collection state the pure
// transition produced. A moved generation, another continuation than the page
// was read from or a finished head is Stale and writes nothing.
// It also says whether the outcome is uncertain. Uncertain means a failed
// COMMIT or a failed ROLLBACK, so the page may or may not be durable. The
// caller must reopen and reconcile before any further work and must never infer
// a rollback from the failure alone.
// With env, the page is committed only before deadline on the clock of
// monotonic, and no wait for a lock lasts past it. A late page is rolled back
// as Timeout. A deadline of 0 is none.
store_commit_page :: proc(s: ^Store, key: string, before: u64, pg: Page, after: ^Collection, env: ^Env = nil, deadline: time.Duration = 0) -> (status: Status, uncertain: bool) {
	// Ordered before the lock is taken. The page stays borrowed and unchanged.
	by_id, ids_sorted := item_order(pg.items)
	by_message, parts_sorted := attachment_order(pg.attachments)
	if !ids_sorted || !parts_sorted {return .Storage, false}
	// The handle serves the ledger again afterwards.
	defer sqlite3_busy_timeout(s.db, i32(BUSY_WAIT / time.Millisecond))
	if commit_wait(s, env, deadline) {return .Timeout, false}
	if !command(s, "BEGIN IMMEDIATE") {
		return .Timeout if env != nil && expired(env, deadline) else .Storage, false
	}
	fail :: proc(s: ^Store, st: Status) -> (Status, bool) {
		return st, !command(s, "ROLLBACK")
	}
	// The column is signed. A larger count would be stored as a negative one and
	// the head could never be loaded again.
	if env != nil && !collection_lease_live(env) {return fail(s, .Cancelled)}
	if after.calls > u64(max(i64)) {return fail(s, .Storage)}
	h, hok := prepare(s, "UPDATE heads SET gen=gen+1,cursor=?2,done=?3,calls=?4 WHERE key=?1 AND gen=?5 AND cursor=?6 AND done=0")
	if !hok {return fail(s, .Storage)}
	good := bind_text(h, 1, key) && bind_text(h, 2, after.cursor) && bind_int(h, 3, u64(1) if after.done else u64(0)) && bind_int(h, 4, after.calls) && bind_int(h, 5, before) && bind_text(h, 6, pg.cursor)
	if !good || sqlite3_step(h.h) != SQLITE_DONE {
		sqlite3_finalize(h.h)
		return fail(s, .Storage)
	}
	sqlite3_finalize(h.h)
	if sqlite3_changes(s.db) != 1 {return fail(s, .Stale)}
	if !insert_page(s, key, pg, by_id, by_message) {return fail(s, .Storage)}
	if len(pg.cursor) > 0 {
		t, tok := prepare(s, "INSERT OR IGNORE INTO cursors(key,tok) VALUES(?1,?2)")
		if !tok {return fail(s, .Storage)}
		if !(bind_text(t, 1, key) && bind_text(t, 2, pg.cursor)) || sqlite3_step(t.h) != SQLITE_DONE {
			sqlite3_finalize(t.h)
			return fail(s, .Storage)
		}
		sqlite3_finalize(t.h)
	}
	// The writes above and the wait to begin take time too.
	if commit_wait(s, env, deadline) {return fail(s, .Timeout)}
	if env != nil && !collection_lease_live(env) {return fail(s, .Cancelled)}
	if !command(s, "COMMIT") {
		command(s, "ROLLBACK")
		return .Storage, true
	}
	return .Ok, false
}

// Lets SQLite wait for another holder no longer than what is left of the run,
// by one reading of the clock. late: the deadline has passed.
@(private)
commit_wait :: proc(s: ^Store, env: ^Env, deadline: time.Duration) -> (late: bool) {
	wait := BUSY_WAIT
	if env != nil && deadline != 0 {
		left := deadline - monotonic(env)
		if left < 0 || (left == 0 && env.live != nil) {return true}
		wait = min(left, BUSY_WAIT)
	}
	sqlite3_busy_timeout(s.db, i32(wait / time.Millisecond))
	return false
}

// store_reconcile decides what an uncertain commit did. It runs on a freshly
// opened handle. after is the collection that the page was meant to produce. Ok
// means the durable collection, read as one snapshot, is exactly that: head,
// rows, attachments and consumed cursors. Another writer can reach the same
// generation and continuation with other rows, so the head alone proves nothing.
// Storage means the head is still at before, so nothing landed and a resume
// repeats the read. Anything else is Stale. An unreadable or absent head is
// Storage and infers nothing.
store_reconcile :: proc(s: ^Store, key: string, before: u64, after: ^Collection) -> Status {
	st, _ := reconcile_head(s, key, before, after)
	return st
}

// store_reconcile, and whether the same snapshot proved the head to be still at
// before. A head that could not be read proves nothing.
@(private)
reconcile_head :: proc(s: ^Store, key: string, before: u64, after: ^Collection) -> (status: Status, unchanged: bool) {
	durable, found, st := store_load(s, key, context.allocator)
	if st != .Ok || !found {return .Storage, false}
	defer collection_destroy(&durable)
	if durable.gen == before {return .Storage, true}
	if durable.gen > before && durable.gen - before == 1 && same_collection(&durable, after) {return .Ok, false}
	return .Stale, false
}

// Durable request and byte budgets of one collection. They live beside the
// head and never move with the committed prefix. A reservation is written and
// committed before its request leaves. A reply settles it. A reservation that
// survives a crash is charged in full when the next run begins, so interruption
// can only raise the recorded use. The epoch moves on each recovery, which
// keeps a late settle from charging twice.
Ledger :: struct {
	store:  ^Store, // borrowed for the run
	key:    string, // borrowed for the run
	gen:    u64, // generation the head must hold at each dispatch
	epoch:  u64,
	held:   int, // bytes reserved by the open reservation
	open:   bool,
	active: bool,
}

// Fixed arity binding. Slot one is always the key and the numbers follow it.
@(private)
exec_bound :: proc(s: ^Store, sql: string, key: string, nums: []u64) -> (changes: i32, ok: bool) {
	st, pok := prepare(s, sql)
	if !pok {return 0, false}
	defer sqlite3_finalize(st.h)
	if !bind_text(st, 1, key) {return 0, false}
	for n, i in nums {
		if !bind_int(st, i32(i) + 2, n) {return 0, false}
	}
	if sqlite3_step(st.h) != SQLITE_DONE {return 0, false}
	return sqlite3_changes(s.db), true
}

// Budget row as stored. A counter that is not an integer or is outside its
// ceiling, or a reservation that is neither none nor one that fits what is left,
// means a corrupt row.
@(private)
Usage :: struct {
	requests:      u64,
	bytes:         u64,
	refs:          u64,
	epoch:         u64,
	pend_requests: u64,
	pend_bytes:    u64,
}

@(private)
usage_read :: proc(s: ^Store, key: string) -> (u: Usage, st: Status) {
	// Text and fractions would convert to usable numbers, so the types are asked.
	h, ok := prepare(s, "SELECT requests,bytes,refs,epoch,pend_requests,pend_bytes,typeof(requests)='integer' AND typeof(bytes)='integer' AND typeof(refs)='integer' AND typeof(epoch)='integer' AND typeof(pend_requests)='integer' AND typeof(pend_bytes)='integer' FROM budgets WHERE key=?1")
	if !ok {return {}, .Storage}
	defer sqlite3_finalize(h.h)
	if !bind_text(h, 1, key) || sqlite3_step(h.h) != SQLITE_ROW || sqlite3_column_int64(h.h, 6) != 1 {return {}, .Storage}
	vals: [6]i64
	for i in 0 ..< 6 {
		vals[i] = sqlite3_column_int64(h.h, i32(i))
		if vals[i] < 0 {return {}, .Storage}
	}
	u = Usage{u64(vals[0]), u64(vals[1]), u64(vals[2]), u64(vals[3]), u64(vals[4]), u64(vals[5])}
	if u.requests > MAX_REQUESTS || u.bytes > MAX_RESPONSE_TOTAL || u.refs > MAX_REFS * 2 {return {}, .Storage}
	// ledger_reserve writes one request and some of the bytes that are left.
	idle := u.pend_requests == 0 && u.pend_bytes == 0
	reserved := u.pend_requests == 1 && u.pend_bytes > 0 && u.requests < MAX_REQUESTS && u.pend_bytes <= MAX_RESPONSE_TOTAL - u.bytes
	if !idle && !reserved {return {}, .Storage}
	return u, .Ok
}

@(private)
tx_finish :: proc(s: ^Store, st: Status) -> Status {
	if st != .Ok {
		return st if command(s, "ROLLBACK") else .Storage
	}
	if !command(s, "COMMIT") {
		command(s, "ROLLBACK")
		return .Storage
	}
	return .Ok
}

// ledger_begin creates the row when absent and charges any reservation that a
// crashed run left open. gen is the generation just loaded. It must run on a
// write handle before the first dispatch of the run. l borrows s and key only
// after the commit succeeds. Every failure leaves l zero.
ledger_begin :: proc(l: ^Ledger, s: ^Store, key: string, gen: u64, env: ^Env = nil, deadline: time.Duration = 0) -> Status {
	l^ = {}
	if st := collection_begin_write(s, env, deadline); st != .Ok {return st}
	_, ok := exec_bound(s, "INSERT OR IGNORE INTO budgets(key,requests,bytes,refs,epoch,pend_requests,pend_bytes) VALUES(?1,0,0,0,0,0,0)", key, nil)
	if !ok {return tx_finish(s, .Storage)}
	// The row is judged as it was found, before anything is added to it.
	u, ust := usage_read(s, key)
	if ust != .Ok {return tx_finish(s, ust)}
	epoch := u.epoch
	// Charge the full reservation. It fits, or the row was refused above.
	if u.pend_requests != 0 {
		// An epoch that cannot move would let the dead holder settle again.
		if epoch >= u64(max(i64)) {return tx_finish(s, .Storage)}
		changes, charged := exec_bound(s, "UPDATE budgets SET requests=requests+pend_requests,bytes=bytes+pend_bytes,epoch=epoch+1,pend_requests=0,pend_bytes=0 WHERE key=?1", key, nil)
		if !charged || changes != 1 {return tx_finish(s, .Storage)}
		epoch += 1
	}
	if env != nil && env.live != nil && !collection_live(env) {return tx_finish(s, .Cancelled)}
	if st := tx_finish(s, .Ok); st != .Ok {return st}
	l^ = Ledger{store = s, key = key, gen = gen, epoch = epoch, active = true}
	return .Ok
}

// ledger_reserve runs before each dispatch. It verifies that the head still
// holds the expected generation, checks the request and byte ceilings and
// commits a reservation of up to want bytes. It returns the byte limit the
// read may use. Refusals write nothing. An exact request is refused as Limit
// when the remaining bytes cannot cover all of want, so a read that needs its
// whole envelope never leaves with a shorter allowance.
ledger_reserve :: proc(l: ^Ledger, want: int, exact := false, env: ^Env = nil, deadline: time.Duration = 0) -> (granted: int, st: Status) {
	if !l.active {return want, .Ok}
	if l.open || want <= 0 {return 0, .Storage}
	s := l.store
	if bst := collection_begin_write(s, env, deadline, true); bst != .Ok {return 0, bst}
	g, gok := prepare(s, "SELECT gen,done FROM heads WHERE key=?1")
	if !gok {return 0, tx_finish(s, .Storage)}
	if !bind_text(g, 1, l.key) || sqlite3_step(g.h) != SQLITE_ROW {
		sqlite3_finalize(g.h)
		return 0, tx_finish(s, .Storage)
	}
	head_gen := u64(sqlite3_column_int64(g.h, 0))
	head_done := sqlite3_column_int64(g.h, 1) == 1
	sqlite3_finalize(g.h)
	if head_gen != l.gen {return 0, tx_finish(s, .Stale)}
	if head_done {return 0, tx_finish(s, .Complete)}
	u, ust := usage_read(s, l.key)
	if ust != .Ok {return 0, tx_finish(s, ust)}
	// Another live holder or an unrecovered reservation blocks the dispatch.
	if u.epoch != l.epoch || u.pend_requests != 0 {return 0, tx_finish(s, .Stale)}
	if u.requests >= MAX_REQUESTS || u.bytes >= MAX_RESPONSE_TOTAL || u.refs > MAX_REFS {return 0, tx_finish(s, .Limit)}
	remaining := int(MAX_RESPONSE_TOTAL - u.bytes)
	if exact && want > remaining {return 0, tx_finish(s, .Limit)}
	granted = min(want, remaining)
	changes, ok := exec_bound(s, "UPDATE budgets SET pend_requests=1,pend_bytes=?2 WHERE key=?1 AND epoch=?3 AND pend_requests=0", l.key, []u64{u64(granted), l.epoch})
	if !ok {return 0, tx_finish(s, .Storage)}
	if changes != 1 {return 0, tx_finish(s, .Stale)}
	if env != nil && !collection_lease_live(env) {return 0, tx_finish(s, .Cancelled)}
	if st = tx_finish(s, .Ok); st != .Ok {return 0, st}
	l.held = granted
	l.open = true
	return granted, .Ok
}

// ledger_settle closes the open reservation. A reply charges the bytes it
// carried. A failed read charges the whole reservation because the provider
// may have sent anything. Stale means a recovery already charged it.
ledger_settle :: proc(l: ^Ledger, received: int, failed: bool) -> Status {
	if !l.active {return .Ok}
	if !l.open {return .Storage}
	l.open = false
	charged := u64(l.held) if failed else u64(max(received, 0))
	changes, ok := exec_bound(
		l.store,
		"UPDATE budgets SET requests=MIN(requests+1,?4),bytes=MIN(bytes+?2,?5),pend_requests=0,pend_bytes=0 WHERE key=?1 AND epoch=?3 AND pend_requests=1",
		l.key,
		[]u64{charged, l.epoch, MAX_REQUESTS, MAX_RESPONSE_TOTAL},
	)
	if !ok {return .Storage}
	if changes != 1 {return .Stale}
	return .Ok
}

// ledger_release drops the open reservation of a request that never left. No
// request and no byte is charged. It only clears a reservation of the epoch of
// this ledger: Stale means a recovery charged it, and whatever is pending now
// belongs to another holder.
ledger_release :: proc(l: ^Ledger) -> Status {
	if !l.active {return .Ok}
	if !l.open {return .Storage}
	l.open = false
	changes, ok := exec_bound(l.store, "UPDATE budgets SET pend_requests=0,pend_bytes=0 WHERE key=?1 AND epoch=?2 AND pend_requests=1", l.key, []u64{l.epoch})
	if !ok {return .Storage}
	if changes != 1 {return .Stale}
	return .Ok
}

// ledger_refs charges references of one list response, repeats included, as
// soon as the response is projected. The charge is kept even when it exceeds
// the ceiling, and that case reports Limit.
ledger_refs :: proc(l: ^Ledger, n: int) -> Status {
	if !l.active {return .Ok}
	s := l.store
	if !command(s, "BEGIN IMMEDIATE") {return .Storage}
	changes, ok := exec_bound(s, "UPDATE budgets SET refs=refs+?2 WHERE key=?1 AND epoch=?3", l.key, []u64{u64(max(n, 0)), l.epoch})
	if !ok {return tx_finish(s, .Storage)}
	if changes != 1 {return tx_finish(s, .Stale)}
	u, ust := usage_read(s, l.key)
	if ust != .Ok {return tx_finish(s, ust)}
	st: Status = .Limit if u.refs > MAX_REFS else .Ok
	if cst := tx_finish(s, .Ok); cst != .Ok {return cst}
	return st
}
