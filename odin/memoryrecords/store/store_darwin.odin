#+build darwin
package memoryrecordstore

// Workflow memory records in one private SQLite database per memory ID. Every
// operation validates, decides and takes effect in one immediate transaction.
// Output is rendered before commit and returned only after commit, so a
// refusal or a failed commit yields no result.

import mr ".."
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"

// Empty in every shipped build. Test builds name one injected failure.
FAULT :: #config(RECORDS_FAULT, "")

APPLICATION_ID :: 0x4e4b5243
SCHEMA_VERSION :: 1

Error :: enum u8 {
	None,
	Invalid,
	Not_Found,
	Unsafe,
	Foreign,
	Owner,
	Link,
	Exhausted,
	Limit,
	Resource,
	Busy,
	Io,
	Corrupt,
	Conflict,
	Scope,
}

@(private)
Object :: struct {
	name: string,
	sql:  cstring,
}

@(private)
SCHEMA := [6]Object {
	{"access", "CREATE TABLE access (seq INTEGER PRIMARY KEY, record_id INTEGER NOT NULL REFERENCES records(id), referenced_at TEXT NOT NULL) STRICT"},
	{"heads", "CREATE TABLE heads (record_id INTEGER PRIMARY KEY REFERENCES records(id), current INTEGER NOT NULL CHECK(current>0), last INTEGER NOT NULL CHECK(last>=current), revision INTEGER NOT NULL CHECK(revision>0), FOREIGN KEY(record_id,current) REFERENCES versions(record_id,version)) STRICT"},
	{"identity", "CREATE TABLE identity (singleton INTEGER PRIMARY KEY CHECK(singleton=1), memory_id TEXT NOT NULL, last_id INTEGER NOT NULL CHECK(last_id>=0)) STRICT"},
	{"records", "CREATE TABLE records (id INTEGER PRIMARY KEY CHECK(id>0), workflow TEXT NOT NULL, node TEXT, registered_at TEXT NOT NULL, payload TEXT NOT NULL, tags TEXT NOT NULL, related TEXT NOT NULL, files TEXT NOT NULL) STRICT"},
	{"versions", "CREATE TABLE versions (record_id INTEGER NOT NULL REFERENCES records(id), version INTEGER NOT NULL CHECK(version>0), parent INTEGER CHECK(parent>0 AND parent<version), record TEXT NOT NULL, PRIMARY KEY(record_id,version), FOREIGN KEY(record_id,parent) REFERENCES versions(record_id,version)) STRICT"},
	{"records_scope", "CREATE INDEX records_scope ON records(workflow, registered_at DESC, id DESC)"},
}

// Creation order. Referenced tables come first.
@(private)
CREATE_ORDER := [6]int{2, 3, 4, 1, 0, 5}

destroy_output :: proc(out: []u8, allocator := context.allocator) {
	delete(out, allocator)
}

// What a command does when its database does not exist. Explicit and ambient
// roots both follow this table.
Absent_Action :: enum u8 {
	Create,
	Unresolved_Link,
	Describe,
	Empty_Query,
	Not_Found,
}

absent_action :: proc(verb: mr.Verb, has_links: bool) -> Absent_Action {
	switch verb {
	case .Save:
		return .Unresolved_Link if has_links else .Create
	case .Metadata:
		return .Describe
	case .Load, .Search, .Tags, .Related_Ids:
		return .Empty_Query
	case .Update, .History, .Show_Version, .Restore_Version, .Undo, .Redo, .Retire_History:
		return .Not_Found
	}
	return .Not_Found
}

// The private root used when a request names none, relative to HOME.
AMBIENT_SUFFIX :: "/.noko/nokoapp/memory"

@(private, rodata)
AMBIENT_PARTS := [3]cstring{".noko", "nokoapp", "memory"}

// Serve one command. The returned line is owned by the caller and released
// with destroy_output.
execute :: proc(cmd: ^mr.Command, allocator := context.allocator) -> (out: []u8, err: Error) {
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {
		return nil, .Resource
	}
	defer virtual.arena_destroy(&arena)
	scratch := virtual.arena_allocator(&arena)
	if !mr.valid_command(cmd, scratch) {
		return nil, .Invalid
	}
	sink := Sink{allocator = allocator}
	if failed := serve(cmd, &sink, scratch); failed != .None {
		delete(sink.out, allocator)
		return nil, failed
	}
	return sink.out, .None
}

// Serve one command against <home>/.noko/nokoapp/memory. cmd.root is ignored.
// Only a save without links creates missing directories. retire-history is
// refused before any access.
execute_ambient :: proc(cmd: ^mr.Command, home: string, allocator := context.allocator) -> (out: []u8, err: Error) {
	if cmd.verb == .Retire_History {
		return nil, .Invalid
	}
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {
		return nil, .Resource
	}
	defer virtual.arena_destroy(&arena)
	scratch := virtual.arena_allocator(&arena)
	if len(home) < 2 || home[0] != '/' || home[len(home) - 1] == '/' || strings.index_byte(home, 0) >= 0 ||
	   len(home) + len(AMBIENT_SUFFIX) > mr.MAX_ROOT_BYTES {
		return nil, .Unsafe
	}
	root, aerr := strings.concatenate({home, AMBIENT_SUFFIX}, scratch)
	if aerr != nil {
		return nil, .Resource
	}
	resolved := cmd^
	resolved.root = root
	if !mr.valid_command(&resolved, scratch) {
		return nil, .Invalid
	}
	sink := Sink{allocator = allocator}
	if failed := serve_ambient(&resolved, home, &sink, scratch); failed != .None {
		delete(sink.out, allocator)
		return nil, failed
	}
	return sink.out, .None
}

// The caller-owned result. It is filled before commit, so no allocation can
// fail between a committed change and its report.
@(private)
Sink :: struct {
	allocator: mem.Allocator,
	out:       []u8,
}

@(private)
stage :: proc(sink: ^Sink, line: string) -> Error {
	out, err := make([]u8, len(line), sink.allocator)
	if err != nil {
		return .Resource
	}
	copy(out, line)
	sink.out = out
	return .None
}

@(private)
serve :: proc(cmd: ^mr.Command, sink: ^Sink, a: mem.Allocator) -> Error {
	file := name_of(cmd.memory_id, ".sqlite")
	db_name := string(file.buf[:file.n])
	if len(cmd.root) + 1 + len(db_name) > MAX_PATH {
		return .Unsafe
	}
	dir := open_root(cmd.root) or_return
	defer posix.close(dir)
	return serve_locked(cmd, dir, &file, sink, a)
}

@(private)
serve_ambient :: proc(cmd: ^mr.Command, home: string, sink: ^Sink, a: mem.Allocator) -> Error {
	file := name_of(cmd.memory_id, ".sqlite")
	if len(cmd.root) + 1 + file.n > MAX_PATH {
		return .Unsafe
	}
	action := absent_action(cmd.verb, len(cmd.related) > 0)
	dir, present := open_ambient(home, action == .Create) or_return
	if !present {
		return serve_absent(cmd, action, sink, a)
	}
	defer posix.close(dir)
	lock_dir(dir) or_return
	return serve_locked(cmd, dir, &file, sink, a)
}

// Answer for a database that does not exist, without creating anything. The
// caller handles Create because it holds the locked directory.
@(private)
serve_absent :: proc(cmd: ^mr.Command, action: Absent_Action, sink: ^Sink, a: mem.Allocator) -> Error {
	line: string
	switch action {
	case .Unresolved_Link:
		return .Link
	case .Not_Found:
		return .Not_Found
	case .Describe:
		file := name_of(cmd.memory_id, ".sqlite")
		line = describe(cmd, string(file.buf[:file.n]), a) or_return
	case .Empty_Query:
		line = render_query(cmd, nil, a) or_return
	case .Create:
		return .Io
	}
	return stage(sink, line)
}

// The shared body over one private locked directory.
@(private)
serve_locked :: proc(cmd: ^mr.Command, dir: posix.FD, file: ^Name, sink: ^Sink, a: mem.Allocator) -> Error {
	db_name := string(file.buf[:file.n])
	check_sidecars(dir, db_name) or_return
	id, found := stat_private(dir, file) or_return
	if !found {
		action := absent_action(cmd.verb, len(cmd.related) > 0)
		if action == .Create {
			return create(cmd, dir, file, sink, a)
		}
		return serve_absent(cmd, action, sink, a)
	}
	check_header(dir, file) or_return
	reads := cmd.verb == .History || cmd.verb == .Show_Version
	db := open_db(cmd.root, db_name, a, SQLITE_OPEN_READONLY if reads else SQLITE_OPEN_READWRITE) or_return
	// Closing rolls back anything that did not commit.
	defer sqlite3_close(db)
	after, still := stat_private(dir, file) or_return
	if !still || after != id {
		return .Unsafe
	}
	configure(db) or_return
	exec(db, "BEGIN" if reads else "BEGIN IMMEDIATE") or_return
	validate(db, cmd.memory_id, a) or_return
	line := dispatch(db, cmd, db_name, a) or_return
	stage(sink, line) or_return
	return commit(db)
}

@(private)
open_db :: proc(root, name: string, a: mem.Allocator, access: i32 = SQLITE_OPEN_READWRITE) -> (db: rawptr, err: Error) {
	if sqlite3_libversion_number() < 3037000 {
		return nil, .Foreign
	}
	path, aerr := strings.concatenate({root, "/", name}, a)
	if aerr != nil {
		return nil, .Resource
	}
	cpath, cerr := strings.clone_to_cstring(path, a)
	if cerr != nil {
		return nil, .Resource
	}
	rc := sqlite3_open_v2(cpath, &db, access | SQLITE_OPEN_NOFOLLOW, nil)
	if rc != SQLITE_OK {
		if db != nil {
			_ = sqlite3_close(db)
		}
		return nil, rc_error(rc)
	}
	return db, .None
}

@(private)
configure :: proc(db: rawptr) -> Error {
	if sqlite3_compileoption_used("OMIT_LOAD_EXTENSION") != 1 {
		extension: i32
		if sqlite3_db_config(db, 1005, i32(0), &extension) != SQLITE_OK || extension != 0 {
			return .Io
		}
	}
	defensive: i32
	if sqlite3_db_config(db, 1010, i32(1), &defensive) != SQLITE_OK || defensive != 1 {
		return .Io
	}
	if sqlite3_limit(db, 0, VALUE_LIMIT) < 0 || sqlite3_busy_timeout(db, 5000) != SQLITE_OK {
		return .Io
	}
	for s in ([4]cstring{"PRAGMA foreign_keys=ON", "PRAGMA trusted_schema=OFF", "PRAGMA synchronous=FULL", "PRAGMA fullfsync=ON"}) {
		exec(db, s) or_return
	}
	keys := scalar(db, "PRAGMA foreign_keys") or_return
	trusted := scalar(db, "PRAGMA trusted_schema") or_return
	return .None if keys == 1 && trusted == 0 else .Corrupt
}

@(private)
commit :: proc(db: rawptr) -> Error {
	if FAULT == "exit_before_commit" {
		os.exit(86)
	}
	if FAULT == "commit" {
		return .Io
	}
	return exec(db, "COMMIT")
}

// The exact schema, versions and identity, read inside the serving transaction.
@(private)
validate :: proc(db: rawptr, memory_id: string, a: mem.Allocator) -> Error {
	app := scalar(db, "PRAGMA application_id") or_return
	version := scalar(db, "PRAGMA user_version") or_return
	if app != APPLICATION_ID || version != SCHEMA_VERSION {
		return .Foreign
	}
	{
		stmt := prepare(db, "PRAGMA journal_mode") or_return
		defer finish(stmt)
		done := next_row(stmt) or_return
		mode: string
		if !done {
			mode = col_text(stmt, 0, a) or_return
		}
		if mode != "delete" {
			return .Foreign
		}
	}
	{
		stmt := prepare(db, "SELECT type, name, sql FROM sqlite_master") or_return
		defer finish(stmt)
		seen := 0
		for {
			done := next_row(stmt) or_return
			if done {
				break
			}
			kind := col_text(stmt, 0, a) or_return
			name := col_text(stmt, 1, a) or_return
			if col_is_null(stmt, 2) {
				if kind != "index" || name != "sqlite_autoindex_versions_1" {
					return .Foreign
				}
				seen += 1
				continue
			}
			sql := col_text(stmt, 2, a) or_return
			known := false
			for object in SCHEMA {
				if object.name == name && string(object.sql) == sql {
					known = true
				}
			}
			if !known {
				return .Foreign
			}
			seen += 1
		}
		if seen != len(SCHEMA) + 1 {
			return .Foreign
		}
	}
	rows := scalar(db, "SELECT count(*) FROM identity") or_return
	if rows != 1 {
		return .Corrupt
	}
	stmt := prepare(db, "SELECT memory_id FROM identity WHERE singleton=1") or_return
	defer finish(stmt)
	done := next_row(stmt) or_return
	if done {
		return .Corrupt
	}
	stored := col_text(stmt, 0, a) or_return
	return .None if stored == memory_id else .Foreign
}

// Build a complete private sibling, then publish it without replacing.
@(private)
create :: proc(cmd: ^mr.Command, dir: posix.FD, file: ^Name, sink: ^Sink, a: mem.Allocator) -> Error {
	final := string(file.buf[:file.n])
	suffix := fmt.aprintf(".new-%d-%d", int(posix.getpid()), time.time_to_unix_nano(time.now()), allocator = a)
	scratch := name_of(final, suffix)
	journal := name_of(final, suffix, "-journal")
	fd := posix.openat(dir, name_c(&scratch), {.RDWR, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
	if fd < 0 {
		return .Io
	}
	mode_set := posix.fchmod(fd, transmute(posix.mode_t)u16(0o600)) == .OK
	posix.close(fd)
	published := false
	defer if !published {
		_ = rec_unlinkat(i32(dir), name_c(&scratch), 0)
		_ = rec_unlinkat(i32(dir), name_c(&journal), 0)
	}
	if !mode_set {
		return .Io
	}
	initialize(cmd, string(scratch.buf[:scratch.n]), sink, a) or_return
	if FAULT == "exit_before_publish" {
		os.exit(86)
	}
	if FAULT == "publish" {
		return .Io
	}
	if rec_rename_excl(i32(dir), name_c(&scratch), i32(dir), name_c(file), RENAME_EXCL) != 0 {
		return .Io
	}
	published = true
	// A failed directory flush after publication reports Io although the file
	// may be visible. The outcome is then indeterminate to the caller.
	return .None if posix.fsync(dir) == .OK else .Io
}

@(private)
initialize :: proc(cmd: ^mr.Command, name: string, sink: ^Sink, a: mem.Allocator) -> Error {
	db := open_db(cmd.root, name, a) or_return
	defer sqlite3_close(db)
	configure(db) or_return
	exec(db, "BEGIN IMMEDIATE") or_return
	for i in CREATE_ORDER {
		exec(db, SCHEMA[i].sql) or_return
	}
	exec(db, "PRAGMA application_id=1313559107") or_return
	exec(db, "PRAGMA user_version=1") or_return
	write_one(db, "INSERT INTO identity(singleton, memory_id, last_id) VALUES(1, ?1, 0)", cmd.memory_id) or_return
	line := save(db, cmd, a) or_return
	stage(sink, line) or_return
	return commit(db)
}

@(private)
dispatch :: proc(db: rawptr, cmd: ^mr.Command, db_name: string, a: mem.Allocator) -> (line: string, err: Error) {
	switch cmd.verb {
	case .Save:
		return save(db, cmd, a)
	case .Update:
		return update(db, cmd, a)
	case .Load, .Search, .Tags, .Related_Ids:
		return select_page(db, cmd, a)
	case .History:
		return history_page(db, cmd, a)
	case .Show_Version:
		return show_version(db, cmd, a)
	case .Restore_Version, .Undo, .Redo:
		return move_version(db, cmd, a)
	case .Retire_History:
		return retire_history(db, cmd, a)
	case .Metadata:
		return describe(cmd, db_name, a)
	}
	return "", .Invalid
}

@(private)
describe :: proc(cmd: ^mr.Command, db_name: string, a: mem.Allocator) -> (line: string, err: Error) {
	b := builder(a, 8192) or_return
	strings.write_string(&b, `{"databasePath":`)
	path, aerr := strings.concatenate({cmd.root, "/", db_name}, a)
	if aerr != nil {
		return "", .Resource
	}
	mr.write_string(&b, path)
	strings.write_string(&b, `,"memoryId":`)
	mr.write_string(&b, cmd.memory_id)
	strings.write_string(&b, "}\n")
	return built(&b)
}

// A fixed capacity builder. built refuses a truncated result.
@(private)
builder :: proc(a: mem.Allocator, limit: int) -> (b: strings.Builder, err: Error) {
	buf, aerr := make([]u8, limit + 1, a)
	if aerr != nil {
		return {}, .Resource
	}
	return strings.builder_from_bytes(buf), .None
}

@(private)
built :: proc(b: ^strings.Builder) -> (string, Error) {
	if strings.builder_len(b^) >= strings.builder_cap(b^) {
		return "", .Limit
	}
	return strings.to_string(b^), .None
}

@(private)
now_text :: proc(a: mem.Allocator) -> (text: string, err: Error) {
	now := time.now()
	year, month, day := time.date(now)
	hour, minute, second := time.clock_from_time(now)
	micro := (time.time_to_unix_nano(now) % 1_000_000_000) / 1000
	text = fmt.aprintf("%04d-%02d-%02dT%02d:%02d:%02d.%06dZ", year, int(month), day, hour, minute, second, micro, allocator = a)
	if !mr.valid_timestamp(text) {
		return "", .Io
	}
	return text, .None
}

// The stored column texts of one record.
@(private)
Columns :: struct {
	tags:    string,
	related: string,
	files:   string,
}

@(private)
encode_columns :: proc(r: mr.Record, a: mem.Allocator) -> (out: Columns, err: Error) {
	tags := builder(a, mr.MAX_ROW_BYTES) or_return
	mr.write_strings(&tags, r.tags)
	out.tags = built(&tags) or_return
	related := builder(a, 4096) or_return
	mr.write_ids(&related, r.related)
	out.related = built(&related) or_return
	files := builder(a, mr.MAX_ROW_BYTES) or_return
	mr.write_strings(&files, r.files)
	out.files = built(&files) or_return
	if mr.row_bytes(r.payload, out.tags, out.related, out.files, r.node, r.registered_at) > mr.MAX_ROW_BYTES {
		return {}, .Limit
	}
	return out, .None
}

@(private)
snapshot_text :: proc(r: mr.Record, a: mem.Allocator) -> (text: string, err: Error) {
	b := builder(a, mr.MAX_ROW_BYTES + 8192) or_return
	mr.write_sorted_record(&b, r)
	return built(&b)
}

@(private)
write_line :: proc(r: mr.Record, a: mem.Allocator) -> (line: string, err: Error) {
	b := builder(a, mr.MAX_ROW_BYTES + 8192) or_return
	mr.write_record(&b, r)
	strings.write_byte(&b, '\n')
	return built(&b)
}

@(private)
links_resolve :: proc(db: rawptr, cmd: ^mr.Command, a: mem.Allocator) -> (ok: bool, err: Error) {
	for id in cmd.related {
		stmt := query(db, "SELECT workflow FROM records WHERE id=?1", id) or_return
		defer finish(stmt)
		done := next_row(stmt) or_return
		workflow: string
		if !done {
			workflow = col_text(stmt, 0, a) or_return
		}
		if !mr.link_resolves(!done, workflow, cmd.workflow) {
			return false, .None
		}
	}
	return true, .None
}

@(private)
write_error :: proc(status: mr.Write_Status) -> Error {
	switch status {
	case .Accept:
		return .None
	case .Not_Owner:
		return .Owner
	case .Bad_Link:
		return .Link
	case .Exhausted:
		return .Exhausted
	case .Corrupt:
		return .Corrupt
	}
	return .Corrupt
}

@(private)
save :: proc(db: rawptr, cmd: ^mr.Command, a: mem.Allocator) -> (line: string, err: Error) {
	last := scalar(db, "SELECT last_id FROM identity WHERE singleton=1") or_return
	linked := links_resolve(db, cmd, a) or_return
	id, write := mr.decide_save(last, linked)
	write_error(write.status) or_return
	registered_at := now_text(a) or_return
	r := mr.Record {
		id            = id,
		memory_id     = cmd.memory_id,
		workflow      = cmd.workflow,
		node          = cmd.node,
		has_node      = cmd.has_node,
		registered_at = registered_at,
		tags          = cmd.tags,
		related       = cmd.related,
		files         = mr.resolve_files(.Replace, nil, cmd.files),
		payload       = cmd.payload,
	}
	columns := encode_columns(r, a) or_return
	node: Value
	if r.has_node {
		node = r.node
	}
	write_one(db, "INSERT INTO records(id, workflow, node, registered_at, payload, tags, related, files) VALUES(?1,?2,?3,?4,?5,?6,?7,?8)",
		r.id, r.workflow, node, r.registered_at, r.payload, columns.tags, columns.related, columns.files) or_return
	snapshot := snapshot_text(r, a) or_return
	write_one(db, "INSERT INTO versions(record_id, version, parent, record) VALUES(?1,?2,NULL,?3)", r.id, write.head.current, snapshot) or_return
	write_one(db, "INSERT INTO heads(record_id, current, last, revision) VALUES(?1,?2,?3,?4)", r.id, write.head.current, write.head.last, write.head.revision) or_return
	write_one(db, "UPDATE identity SET last_id=?1 WHERE singleton=1 AND last_id=?2", r.id, last) or_return
	return write_line(r, a)
}

@(private)
canonical_text :: proc(s: string, a: mem.Allocator) -> Error {
	canonical, cerr := mr.canonicalize(s, a)
	if cerr == .Resource {
		return .Resource
	}
	return .None if cerr == .None && canonical == s else .Corrupt
}

@(private)
stored_strings :: proc(s: string, a: mem.Allocator, files: bool) -> (list: []string, err: Error) {
	canonical_text(s, a) or_return
	doc, perr := mr.parse_json(s, a)
	if perr != .None {
		return nil, .Corrupt
	}
	// The document lives in the scratch arena with the borrowed entries.
	out, lerr := mr.string_list(&doc, a)
	if lerr != .None || len(out) > mr.MAX_ITEMS {
		return nil, .Corrupt
	}
	for v in out {
		if !(mr.valid_file(v) if files else mr.valid_text(v)) {
			return nil, .Corrupt
		}
	}
	return out, .None
}

@(private)
stored_ids :: proc(s: string, a: mem.Allocator) -> (list: []i64, err: Error) {
	canonical_text(s, a) or_return
	doc, perr := mr.parse_json(s, a)
	if perr != .None {
		return nil, .Corrupt
	}
	out, lerr := mr.id_list(&doc, a)
	if lerr != .None || len(out) > mr.MAX_ITEMS {
		return nil, .Corrupt
	}
	return out, .None
}

// Load one record and apply the write codec to every stored field.
@(private)
load_record :: proc(db: rawptr, memory_id: string, id: i64, a: mem.Allocator) -> (r: mr.Record, found: bool, err: Error) {
	stmt := query(db, "SELECT workflow, node, registered_at, payload, tags, related, files FROM records WHERE id=?1", id) or_return
	defer finish(stmt)
	done := next_row(stmt) or_return
	if done {
		return {}, false, .None
	}
	r.id = id
	r.memory_id = memory_id
	r.workflow = col_text(stmt, 0, a) or_return
	if !col_is_null(stmt, 1) {
		r.node = col_text(stmt, 1, a) or_return
		r.has_node = true
	}
	r.registered_at = col_text(stmt, 2, a) or_return
	r.payload = col_text(stmt, 3, a) or_return
	r.tags = stored_strings(col_text(stmt, 4, a) or_return, a, false) or_return
	r.related = stored_ids(col_text(stmt, 5, a) or_return, a) or_return
	r.files = stored_strings(col_text(stmt, 6, a) or_return, a, true) or_return
	canonical_text(r.payload, a) or_return
	if !mr.valid_text(r.workflow) || (r.has_node && !mr.valid_text(r.node)) || !mr.valid_timestamp(r.registered_at) {
		return {}, false, .Corrupt
	}
	return r, true, .None
}

// The head must name a snapshot equal to the visible record and no retained
// version may exceed the high water mark.
@(private)
load_head :: proc(db: rawptr, r: mr.Record, a: mem.Allocator) -> (head: mr.Head, err: Error) {
	{
		stmt := query(db, "SELECT current, last, revision FROM heads WHERE record_id=?1", r.id) or_return
		defer finish(stmt)
		done := next_row(stmt) or_return
		if done {
			return {}, .Corrupt
		}
		head.current = col_int(stmt, 0) or_return
		head.last = col_int(stmt, 1) or_return
		head.revision = col_int(stmt, 2) or_return
	}
	if head.current < 1 || head.current > head.last || head.revision < 1 {
		return {}, .Corrupt
	}
	{
		stmt := query(db, "SELECT count(*) FROM versions WHERE record_id=?1 AND version>?2", r.id, head.last) or_return
		defer finish(stmt)
		done := next_row(stmt) or_return
		if done {
			return {}, .Corrupt
		}
		above := col_int(stmt, 0) or_return
		if above != 0 {
			return {}, .Corrupt
		}
	}
	stmt := query(db, "SELECT record FROM versions WHERE record_id=?1 AND version=?2", r.id, head.current) or_return
	defer finish(stmt)
	done := next_row(stmt) or_return
	if done {
		return {}, .Corrupt
	}
	stored := col_text(stmt, 0, a) or_return
	visible := snapshot_text(r, a) or_return
	return head, .None if stored == visible else .Corrupt
}

@(private)
update :: proc(db: rawptr, cmd: ^mr.Command, a: mem.Allocator) -> (line: string, err: Error) {
	old, found := load_record(db, cmd.memory_id, cmd.record_id, a) or_return
	if !found {
		return "", .Not_Found
	}
	head := load_head(db, old, a) or_return
	owned := mr.owns(old.workflow, old.node, old.has_node, cmd.workflow, cmd.node, cmd.has_node)
	linked := links_resolve(db, cmd, a) or_return
	write := mr.decide_update(head, owned, linked)
	write_error(write.status) or_return
	r := old
	r.tags = cmd.tags
	r.related = cmd.related
	r.files = mr.resolve_files(cmd.files_mode, old.files, cmd.files)
	r.payload = cmd.payload
	columns := encode_columns(r, a) or_return
	write_one(db, "UPDATE records SET payload=?1, tags=?2, related=?3, files=?4 WHERE id=?5",
		r.payload, columns.tags, columns.related, columns.files, r.id) or_return
	snapshot := snapshot_text(r, a) or_return
	write_one(db, "INSERT INTO versions(record_id, version, parent, record) VALUES(?1,?2,?3,?4)", r.id, write.head.current, write.parent, snapshot) or_return
	write_one(db, "UPDATE heads SET current=?1, last=?2, revision=?3 WHERE record_id=?4 AND current=?5 AND last=?6 AND revision=?7",
		write.head.current, write.head.last, write.head.revision, r.id, head.current, head.last, head.revision) or_return
	return write_line(r, a)
}

@(private)
PAGE_QUERY :: cstring("SELECT id, coalesce(length(CAST(node AS BLOB)),0), length(CAST(registered_at AS BLOB)), length(CAST(payload AS BLOB)), length(CAST(tags AS BLOB)), length(CAST(related AS BLOB)), length(CAST(files AS BLOB)) FROM records INDEXED BY records_scope WHERE workflow=?1 AND (?2=0 OR id=?2) ORDER BY registered_at DESC, id DESC LIMIT ?3")

// Charge each candidate from stored sizes before reading its content. All
// statements share the serving transaction, so a page is never torn.
@(private)
select_page :: proc(db: rawptr, cmd: ^mr.Command, a: mem.Allocator) -> (line: string, err: Error) {
	page, perr := make([]mr.Record, cmd.limit, a)
	if perr != nil {
		return "", .Resource
	}
	count := 0
	scan := mr.default_scan()
	{
		stmt := query(db, PAGE_QUERY, cmd.workflow, cmd.record_id, i64(mr.MAX_SCAN_ROWS + 1)) or_return
		defer finish(stmt)
		previous: mr.Record
		for count < cmd.limit {
			done := next_row(stmt) or_return
			if done {
				break
			}
			id := col_int(stmt, 0) or_return
			size: i64
			for col in i32(1) ..= 6 {
				n := col_int(stmt, col) or_return
				if n < 0 || n > VALUE_LIMIT {
					return "", .Limit
				}
				size += n
			}
			if !mr.charge(&scan, size) {
				return "", .Limit
			}
			r, found := load_record(db, cmd.memory_id, id, a) or_return
			if !found || r.workflow != cmd.workflow {
				return "", .Corrupt
			}
			if previous.id != 0 && !mr.precedes(previous.registered_at, previous.id, r.registered_at, r.id) {
				return "", .Corrupt
			}
			previous = r
			switch mr.admit(cmd, r.tags, r.related, r.payload) {
			case .Skip:
				continue
			case .Oversized:
				return "", .Limit
			case .Select:
			}
			_ = load_head(db, r, a) or_return
			mr.note_selected(&scan, size)
			page[count] = r
			count += 1
		}
	}
	line = render_query(cmd, page[:count], a) or_return
	if count > 0 {
		at := now_text(a) or_return
		for r in page[:count] {
			if FAULT == "access" && r.id == page[count - 1].id {
				return "", .Io
			}
			write_one(db, "INSERT INTO access(record_id, referenced_at) VALUES(?1,?2)", r.id, at) or_return
		}
	}
	return line, .None
}

@(private)
render_query :: proc(cmd: ^mr.Command, page: []mr.Record, a: mem.Allocator) -> (line: string, err: Error) {
	b := builder(a, mr.MAX_OUTPUT_BYTES) or_return
	#partial switch cmd.verb {
	case .Load, .Search:
		strings.write_string(&b, `{"records":[`)
		for r, i in page {
			if i > 0 {
				strings.write_byte(&b, ',')
			}
			mr.write_sorted_record(&b, r)
		}
		strings.write_byte(&b, ']')
	case .Tags:
		total := 0
		for r in page {
			total += len(r.tags)
		}
		all, aerr := make([]string, total, a)
		if aerr != nil {
			return "", .Resource
		}
		n := 0
		for r in page {
			n += copy(all[n:], r.tags)
		}
		unique_tags, ok := mr.distinct_strings(all, a)
		if !ok {
			return "", .Resource
		}
		strings.write_string(&b, `{"tags":`)
		mr.write_strings(&b, unique_tags)
	case .Related_Ids:
		total := 0
		for r in page {
			total += len(r.related)
		}
		all, aerr := make([]i64, total, a)
		if aerr != nil {
			return "", .Resource
		}
		n := 0
		for r in page {
			n += copy(all[n:], r.related)
		}
		unique_ids, ok := mr.distinct_ids(all, a)
		if !ok {
			return "", .Resource
		}
		strings.write_string(&b, `{"relatedIds":`)
		mr.write_ids(&b, unique_ids)
	case:
		return "", .Invalid
	}
	strings.write_string(&b, "}\n")
	return built(&b)
}
