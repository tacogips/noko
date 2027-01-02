#+build darwin
package providerstore

// Persistent local instance metadata in ROOT/NAME/providers.db. The profile is
// admitted by localconfig. Every access holds an exclusive advisory lock on
// the profile directory. Reads never create anything. The first accepted write
// builds a complete private database and renames it into place, so a rejected
// command leaves no file behind. No credential is ever read or stored.

import "core:mem"
import "core:sys/posix"
import pv ".."
import lc "../../localconfig"

DB_NAME :: "providers.db"
SOURCE_NAME :: "provider-observations"
MAX_SOURCE_BYTES :: 65536

@(private)
JOURNAL_NAME :: "providers.db-journal"
@(private)
STAGE_NAME :: "providers.db.new"
@(private)
STAGE_JOURNAL_NAME :: "providers.db.new-journal"

// Fault injection exists only in builds that define PROVIDERS_FAULTS.
FAULTS :: #config(PROVIDERS_FAULTS, false)

Fault :: enum u8 {
	None,
	Before_Commit,
	After_Commit,
}

when FAULTS {
	@(private)
	fault_next: Fault

	inject_fault :: proc(f: Fault) {
		fault_next = f
	}
}

@(private)
fault_hit :: proc(f: Fault) -> bool {
	when FAULTS {
		if fault_next == f {
			fault_next = .None
			return true
		}
	}
	return false
}

// A bounded passive lookup of trusted operator declarations. ok = false means
// the source could not be read and rejects the whole refresh.
Source :: struct {
	ctx:    rawptr,
	lookup: proc(ctx: rawptr, namespace, id: string, driver: pv.Driver) -> (pv.Availability, bool),
	now:    i64, // observation time in Unix seconds
}

// Fresh stores use the labeled schema, user_version 2. A store created before
// labels keeps user_version 1 with its exact table and refuses label writes.
@(private)
LEGACY_REGISTRATIONS :: "CREATE TABLE registrations (namespace TEXT NOT NULL, id TEXT NOT NULL, driver TEXT NOT NULL, env TEXT NOT NULL, PRIMARY KEY(namespace,id)) STRICT"
@(private)
SCHEMA := [4]cstring{
	"CREATE TABLE heads (namespace TEXT PRIMARY KEY, revision INTEGER NOT NULL CHECK(revision>0), registrations INTEGER NOT NULL, models INTEGER NOT NULL, observations INTEGER NOT NULL) STRICT",
	"CREATE TABLE registrations (namespace TEXT NOT NULL, id TEXT NOT NULL, driver TEXT NOT NULL, env TEXT NOT NULL, label TEXT NOT NULL, PRIMARY KEY(namespace,id)) STRICT",
	"CREATE TABLE models (namespace TEXT NOT NULL, id TEXT NOT NULL, position INTEGER NOT NULL, model TEXT NOT NULL, PRIMARY KEY(namespace,id,position), UNIQUE(namespace,id,model)) STRICT",
	"CREATE TABLE observations (namespace TEXT NOT NULL, id TEXT NOT NULL, driver TEXT NOT NULL, state INTEGER NOT NULL, observed_at INTEGER NOT NULL, PRIMARY KEY(namespace,id)) STRICT",
}
@(private)
SCHEMA_NAMES := [4]string{"heads", "registrations", "models", "observations"}
@(private)
APPLICATION_ID :: i64(1313887571)

@(private)
Dir :: struct {
	fd:     i32,
	device: u64,
	path:   [lc.MAX_PATH_BYTES + 1]u8,
	path_n: int,
}

@(private)
Entry :: struct {
	found:         bool,
	device, inode: u64,
}

@(private)
from_lc :: proc(r: lc.Reason) -> pv.Reason {
	switch r {
	case .None: return .None
	case .Bad_Locator: return .Bad_Locator
	case .Bad_Profile: return .Bad_Profile
	case .Missing: return .Missing
	case .Invalid, .Rollback: return .Invalid
	case .Unsafe: return .Unsafe
	case .Busy: return .Busy
	case .Bad_Key, .Bad_Value, .Bad_Revision, .Exists, .Stale, .Exhausted, .IO, .Uncertain: return .IO
	}
	return .IO
}

@(private)
acl_free_fd :: proc(fd: i32) -> bool {
	acl := sys_acl_get_fd(fd, 0x100) // ACL_TYPE_EXTENDED
	if acl != nil {
		sys_acl_free(acl)
		return false
	}
	return sys_errno()^ == i32(posix.Errno.ENOENT)
}

@(private)
dir_close :: proc(d: ^Dir) {
	if d.fd >= 0 {posix.close(posix.FD(d.fd))}
	d.fd = -1
}

// The directory path still names the pinned descriptor.
@(private)
dir_bound :: proc(d: ^Dir) -> bool {
	a, b: posix.stat_t
	if posix.fstat(posix.FD(d.fd), &a) != .OK || posix.lstat(cstring(&d.path[0]), &b) != .OK {return false}
	return a.st_dev == b.st_dev && a.st_ino == b.st_ino && u32(transmute(posix._mode_t)b.st_mode) == 0o040700 && b.st_uid == posix.geteuid()
}

@(private)
dir_open :: proc(loc: ^lc.Locator, d: ^Dir) -> pv.Reason {
	d.fd = -1
	// Admission of ROOT, the profile and its settings. Nothing is created.
	if _, r := lc.inspect(loc); r != .None {return from_lc(r)}
	full, ok := lc.join_path(d.path[:lc.MAX_PATH_BYTES], lc.locator_root(loc), lc.locator_name(loc), "")
	if !ok {return .Bad_Locator}
	d.path_n = len(full)
	d.fd = i32(posix.open(cstring(&d.path[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if d.fd < 0 {return .Unsafe}
	s: posix.stat_t
	if posix.fstat(posix.FD(d.fd), &s) != .OK || !acl_free_fd(d.fd) {
		dir_close(d)
		return .Unsafe
	}
	d.device = u64(u32(s.st_dev))
	for attempt in 0 ..< 400 {
		if sys_flock(d.fd, 2 | 4) == 0 {break} // LOCK_EX | LOCK_NB
		e := sys_errno()^
		if (e != 35 && e != i32(posix.Errno.EINTR)) || attempt == 399 { // 35 is Darwin EWOULDBLOCK
			dir_close(d)
			return .Busy
		}
		sys_usleep(5000)
	}
	if !dir_bound(d) {
		dir_close(d)
		return .Unsafe
	}
	return .None
}

// A private single-link 0600 regular file owned by this user, or absent.
@(private)
entry :: proc(d: ^Dir, name: cstring) -> (e: Entry, r: pv.Reason) {
	s: posix.stat_t
	if posix.fstatat(posix.FD(d.fd), name, &s, {.SYMLINK_NOFOLLOW}) != .OK {
		if sys_errno()^ == i32(posix.Errno.ENOENT) {return {}, .None}
		return {}, .IO
	}
	if u32(transmute(posix._mode_t)s.st_mode) != 0o100600 || s.st_nlink != 1 || s.st_uid != posix.geteuid() || u64(u32(s.st_dev)) != d.device {
		return {}, .Unsafe
	}
	fd := i32(posix.openat(posix.FD(d.fd), name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return {}, .Unsafe}
	private := acl_free_fd(fd)
	posix.close(posix.FD(fd))
	if !private {return {}, .Unsafe}
	return Entry{true, u64(u32(s.st_dev)), u64(s.st_ino)}, .None
}

// Admit the database and its sidecars. found = false means no write was ever
// accepted for this profile.
@(private)
admit_database :: proc(d: ^Dir, read_only := false) -> (db: Entry, r: pv.Reason) {
	for name in ([]cstring{"providers.db-wal", "providers.db-shm"}) {
		s: posix.stat_t
		if posix.fstatat(posix.FD(d.fd), name, &s, {.SYMLINK_NOFOLLOW}) == .OK {return {}, .Unsafe}
	}
	journal: Entry
	if journal, r = entry(d, JOURNAL_NAME); r != .None {return {}, r}
	// An observation must leave rollback recovery to the store owner.
	if read_only && journal.found {return {}, .Busy}
	if db, r = entry(d, DB_NAME); r != .None {return {}, r}
	if !db.found && journal.found {return {}, .Invalid}
	if db.found {
		s: posix.stat_t
		if posix.fstatat(posix.FD(d.fd), DB_NAME, &s, {.SYMLINK_NOFOLLOW}) != .OK || s.st_size == 0 {return {}, .Invalid}
	}
	return db, .None
}

@(private)
same_entry :: proc(d: ^Dir, name: cstring, want: Entry) -> bool {
	got, r := entry(d, name)
	return r == .None && got == want && dir_bound(d)
}

@(private)
db_open :: proc(d: ^Dir, name: string, read_only := false) -> (db: rawptr, r: pv.Reason) {
	path: [lc.MAX_PATH_BYTES + 64]u8
	n := copy(path[:], string(d.path[:d.path_n]))
	path[n] = '/'
	n += 1
	copy(path[n:], name)
	SQLITE_OPEN_READONLY_NOFOLLOW :: i32(0x00000001 | 0x01000000)
	flags := SQLITE_OPEN_READONLY_NOFOLLOW if read_only else OPEN_FLAGS
	if sqlite3_open_v2(cstring(&path[0]), &db, flags, nil) != SQLITE_OK {
		if db != nil {_ = sqlite3_close(db)}
		return nil, .IO
	}
	for setting in ([]cstring{"PRAGMA trusted_schema=OFF", "PRAGMA synchronous=FULL", "PRAGMA fullfsync=ON"}) {
		if r = exec(db, setting); r != .None {
			_ = sqlite3_close(db)
			return nil, r
		}
	}
	return db, .None
}

@(private)
scalar :: proc(db: rawptr, sql: cstring) -> (i64, pv.Reason) {
	s := stmt_open(db, sql)
	v: i64
	if next_row(&s) {
		v = col_int(&s, 0)
	} else if s.reason == .None {
		s.reason = .Invalid
	}
	return v, stmt_close(&s)
}

// The exact owned schema and nothing else.
@(private)
check_schema :: proc(db: rawptr) -> (labeled: bool, result: pv.Reason) {
	id, r := scalar(db, "PRAGMA application_id")
	if r != .None {return false, r}
	version: i64
	if version, r = scalar(db, "PRAGMA user_version"); r != .None {return false, r}
	objects: i64
	if objects, r = scalar(db, "SELECT count(*) FROM sqlite_master WHERE name NOT LIKE 'sqlite_autoindex_%'"); r != .None {return false, r}
	if id != APPLICATION_ID || (version != 1 && version != 2) || objects != len(SCHEMA) {return false, .Invalid}
	labeled = version == 2
	for name, i in SCHEMA_NAMES {
		s := stmt_open(db, "SELECT sql FROM sqlite_master WHERE type='table' AND name=?1")
		bind_text(&s, 1, name)
		want := string(SCHEMA[i])
		if !labeled && name == "registrations" {want = LEGACY_REGISTRATIONS}
		matches := false
		if next_row(&s) && sqlite3_column_type(s.handle, 0) == SQLITE_TEXT {
			data := sqlite3_column_text(s.handle, 0)
			n := int(sqlite3_column_bytes(s.handle, 0))
			matches = data != nil && string(([^]u8)(data)[:n]) == want
		}
		if r = stmt_close(&s); r != .None {return false, r}
		if !matches {return false, .Invalid}
	}
	return labeled, .None
}

@(private)
Counts :: struct {
	regs, models, obs: int,
}

@(private)
counts_of :: proc(s: ^pv.Snapshot) -> Counts {
	c := Counts{regs = s.reg_count, obs = s.obs_count}
	for i in 0 ..< s.reg_count {c.models += s.regs[i].custom.count}
	return c
}

@(private)
namespace_rows :: proc(db: rawptr, sql: cstring, namespace: string) -> (int, pv.Reason) {
	s := stmt_open(db, sql)
	bind_text(&s, 1, namespace)
	v: i64
	if next_row(&s) {v = col_int(&s, 0)}
	return int(v), stmt_close(&s)
}

// Copy one namespace into caller-owned storage and validate it completely.
@(private)
read_snapshot :: proc(db: rawptr, namespace: string, out: ^pv.Snapshot, has_labels: ^bool = nil) -> pv.Reason {
	out^ = {}
	labeled, schema := check_schema(db)
	if schema != .None {return schema}
	if has_labels != nil {has_labels^ = labeled}
	declared: Counts
	head := stmt_open(db, "SELECT revision, registrations, models, observations FROM heads WHERE namespace=?1")
	bind_text(&head, 1, namespace)
	if next_row(&head) {
		revision := col_int(&head, 0)
		if revision <= 0 {head.reason = .Invalid}
		out.revision = u64(revision)
		declared = {int(col_int(&head, 1)), int(col_int(&head, 2)), int(col_int(&head, 3))}
	}
	if r := stmt_close(&head); r != .None {return r}

	query: cstring = "SELECT id, driver, env FROM registrations WHERE namespace=?1 ORDER BY id"
	if labeled {query = "SELECT id, driver, env, label FROM registrations WHERE namespace=?1 ORDER BY id"}
	regs := stmt_open(db, query)
	bind_text(&regs, 1, namespace)
	for next_row(&regs) {
		if out.reg_count >= pv.MAX_REGISTRATIONS {
			regs.reason = .Invalid
			break
		}
		reg := &out.regs[out.reg_count]
		reg.id = col_text(&regs, 0)
		driver := col_text(&regs, 1)
		reg.env = col_text(&regs, 2)
		if labeled {reg.label = col_text(&regs, 3)}
		ok: bool
		reg.driver, ok = pv.driver_parse(pv.text_of(&driver))
		if !ok {regs.reason = .Invalid}
		out.reg_count += 1
	}
	if r := stmt_close(&regs); r != .None {return r}

	models := stmt_open(db, "SELECT id, position, model FROM models WHERE namespace=?1 ORDER BY id, position")
	bind_text(&models, 1, namespace)
	for next_row(&models) {
		id := col_text(&models, 0)
		position := col_int(&models, 1)
		model := col_text(&models, 2)
		i := pv.find_registration(out, pv.text_of(&id))
		if i < 0 {
			models.reason = .Invalid
			break
		}
		custom := &out.regs[i].custom
		if position != i64(custom.count) || custom.count >= pv.MAX_CUSTOM {
			models.reason = .Invalid
			break
		}
		custom.items[custom.count] = model
		custom.count += 1
	}
	if r := stmt_close(&models); r != .None {return r}

	obs := stmt_open(db, "SELECT id, driver, state, observed_at FROM observations WHERE namespace=?1 ORDER BY id")
	bind_text(&obs, 1, namespace)
	for next_row(&obs) {
		if out.obs_count >= pv.MAX_VIEW {
			obs.reason = .Invalid
			break
		}
		o := &out.obs[out.obs_count]
		o.id = col_text(&obs, 0)
		driver := col_text(&obs, 1)
		state := col_int(&obs, 2)
		o.at = col_int(&obs, 3)
		ok: bool
		o.driver, ok = pv.driver_parse(pv.text_of(&driver))
		if !ok || state <= i64(pv.Availability.None) || state > i64(pv.Availability.Failed) {
			obs.reason = .Invalid
			break
		}
		o.state = pv.Availability(state)
		out.obs_count += 1
	}
	if r := stmt_close(&obs); r != .None {return r}

	if declared != counts_of(out) || !pv.snapshot_valid(out) {return .Invalid}
	return .None
}

// Replace one namespace inside the caller's transaction. The head is
// compared and swapped and every row count is exact.
@(private)
write_snapshot :: proc(db: rawptr, namespace: string, cur, next: ^pv.Snapshot, labeled: bool) -> pv.Reason {
	old, new_counts := counts_of(cur), counts_of(next)
	head: Stmt
	if cur.revision == 0 {
		head = stmt_open(db, "INSERT INTO heads VALUES(?1,?2,?3,?4,?5)")
	} else {
		head = stmt_open(db, "UPDATE heads SET revision=?2, registrations=?3, models=?4, observations=?5 WHERE namespace=?1 AND revision=?6")
		bind_int(&head, 6, i64(cur.revision))
	}
	bind_text(&head, 1, namespace)
	bind_int(&head, 2, i64(next.revision))
	bind_int(&head, 3, i64(new_counts.regs))
	bind_int(&head, 4, i64(new_counts.models))
	bind_int(&head, 5, i64(new_counts.obs))
	if r := stmt_exec(&head, 1); r != .None {return r}

	deletes := [3]cstring{"DELETE FROM registrations WHERE namespace=?1", "DELETE FROM models WHERE namespace=?1", "DELETE FROM observations WHERE namespace=?1"}
	expected := [3]int{old.regs, old.models, old.obs}
	for sql, i in deletes {
		s := stmt_open(db, sql)
		bind_text(&s, 1, namespace)
		if r := stmt_exec(&s, expected[i]); r != .None {return r}
	}
	for i in 0 ..< next.reg_count {
		reg := &next.regs[i]
		insert: cstring = "INSERT INTO registrations VALUES(?1,?2,?3,?4)"
		if labeled {insert = "INSERT INTO registrations VALUES(?1,?2,?3,?4,?5)"}
		s := stmt_open(db, insert)
		bind_text(&s, 1, namespace)
		bind_text(&s, 2, pv.text_of(&reg.id))
		bind_text(&s, 3, pv.driver_id(reg.driver))
		bind_text(&s, 4, pv.text_of(&reg.env))
		if labeled {bind_text(&s, 5, pv.text_of(&reg.label))}
		if r := stmt_exec(&s, 1); r != .None {return r}
		for k in 0 ..< reg.custom.count {
			m := stmt_open(db, "INSERT INTO models VALUES(?1,?2,?3,?4)")
			bind_text(&m, 1, namespace)
			bind_text(&m, 2, pv.text_of(&reg.id))
			bind_int(&m, 3, i64(k))
			bind_text(&m, 4, pv.text_of(&reg.custom.items[k]))
			if r := stmt_exec(&m, 1); r != .None {return r}
		}
	}
	for i in 0 ..< next.obs_count {
		o := &next.obs[i]
		s := stmt_open(db, "INSERT INTO observations VALUES(?1,?2,?3,?4,?5)")
		bind_text(&s, 1, namespace)
		bind_text(&s, 2, pv.text_of(&o.id))
		bind_text(&s, 3, pv.driver_id(o.driver))
		bind_int(&s, 4, i64(o.state))
		bind_int(&s, 5, o.at)
		if r := stmt_exec(&s, 1); r != .None {return r}
	}
	return .None
}

// Read one namespace under the profile lock. read_only also rules out
// SQLite rollback recovery, for callers making a strictly passive observation.
load :: proc(loc: ^lc.Locator, namespace: string, out: ^pv.Snapshot, read_only := false) -> (result: pv.Reason) {
	out^ = {}
	defer if result != .None {out^ = {}}
	if !lc.valid_name(namespace) {return .Bad_Value}
	d: Dir
	if r := dir_open(loc, &d); r != .None {return r}
	defer dir_close(&d)
	found, r := admit_database(&d, read_only)
	if r != .None || !found.found {return r}
	db: rawptr
	if db, r = db_open(&d, DB_NAME, read_only); r != .None {return r}
	defer _ = sqlite3_close(db)
	if !same_entry(&d, DB_NAME, found) {return .Unsafe}
	return read_snapshot(db, namespace, out)
}

// Sample the selected entries. Any unreadable lookup rejects the refresh.
@(private)
sample :: proc(cur: ^pv.Snapshot, cmd: ^pv.Command, namespace: string, source: Source, reports: ^[pv.MAX_VIEW]pv.Observation) -> pv.Reason {
	if source.lookup == nil {return .Source}
	selected: [pv.MAX_VIEW]pv.Instance
	n := pv.selection(cur, pv.text_of(&cmd.id), &selected)
	for i in 0 ..< n {
		state, ok := source.lookup(source.ctx, namespace, selected[i].id, selected[i].driver)
		if !ok || state == .None {return .Source}
		id, _ := pv.text_make(selected[i].id)
		reports[i] = pv.Observation{id = id, driver = selected[i].driver, state = state, at = source.now}
	}
	cmd.reports = reports[:n]
	return .None
}

@(private)
Write_Request :: union {^pv.Command, ^pv.Replacement}

// Guards, sampling and the production decision over the locked head.
@(private)
evaluate :: proc(cur: ^pv.Snapshot, request: Write_Request, namespace: string, source: Source, reports: ^[pv.MAX_VIEW]pv.Observation, labeled: bool, next: ^pv.Snapshot) -> pv.Reason {
	switch cmd in request {
	case ^pv.Replacement:
		return pv.decide_replacement(cur, namespace, cmd, next)
	case ^pv.Command:
		if r := pv.precheck(cur, cmd); r != .None {return r}
		effective := cmd
		refresh: pv.Command
		if cmd.op == .Refresh {
			refresh = cmd^
			if r := sample(cur, &refresh, namespace, source, reports); r != .None {return r}
			effective = &refresh
		}
		if r := pv.decide(cur, effective, next); r != .None {return r}
		// An unlabeled store cannot keep the label, so nothing is written.
		if cmd.has_label && !labeled {return .Unsupported}
		return .None
	}
	return .Bad_Value
}

@(private)
commit :: proc(db: rawptr) -> pv.Reason {
	if fault_hit(.Before_Commit) {return .IO}
	if exec(db, "COMMIT") != .None {return .Uncertain}
	if fault_hit(.After_Commit) {return .Uncertain}
	return .None
}

// Build the first database completely, then rename it into place.
@(private)
create_database :: proc(d: ^Dir, namespace: string, cur, next: ^pv.Snapshot) -> pv.Reason {
	_ = posix.unlinkat(posix.FD(d.fd), STAGE_NAME, {})
	_ = posix.unlinkat(posix.FD(d.fd), STAGE_JOURNAL_NAME, {})
	fd := i32(posix.openat(posix.FD(d.fd), STAGE_NAME, {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600)))
	if fd < 0 {return .IO}
	moded := posix.fchmod(posix.FD(fd), transmute(posix.mode_t)u16(0o600)) == .OK
	posix.close(posix.FD(fd))
	published := false
	defer if !published {
		_ = posix.unlinkat(posix.FD(d.fd), STAGE_NAME, {})
		_ = posix.unlinkat(posix.FD(d.fd), STAGE_JOURNAL_NAME, {})
	}
	if !moded {return .IO}
	db, r := db_open(d, STAGE_NAME)
	if r != .None {return r}
	r = populate(db, namespace, cur, next)
	if sqlite3_close(db) != SQLITE_OK && r == .None {r = .IO}
	if r != .None {return r}
	if !dir_bound(d) {return .Unsafe}
	if sys_renameatx(d.fd, STAGE_NAME, d.fd, DB_NAME, 4) != 0 {return .IO} // RENAME_EXCL
	published = true
	if fault_hit(.After_Commit) || posix.fsync(posix.FD(d.fd)) != .OK {return .Uncertain}
	return .None
}

@(private)
populate :: proc(db: rawptr, namespace: string, cur, next: ^pv.Snapshot) -> pv.Reason {
	if r := exec(db, "BEGIN IMMEDIATE"); r != .None {return r}
	for statement in SCHEMA {
		if r := exec(db, statement); r != .None {return r}
	}
	if r := exec(db, "PRAGMA application_id=1313887571"); r != .None {return r}
	if r := exec(db, "PRAGMA user_version=2"); r != .None {return r}
	if r := write_snapshot(db, namespace, cur, next, true); r != .None {return r}
	// The staged file is not visible yet, so a failed commit is a plain failure.
	if fault_hit(.Before_Commit) || exec(db, "COMMIT") != .None {return .IO}
	return .None
}

// Apply one write. out receives the committed snapshot on success and is
// empty otherwise. A stale command is never retried against a newer head.
mutate :: proc(loc: ^lc.Locator, namespace: string, cmd: ^pv.Command, source: Source, out: ^pv.Snapshot, allocator := context.allocator) -> pv.Reason {
	out^ = {}
	if !lc.valid_name(namespace) || !pv.is_write(cmd.op) {return .Bad_Value}
	if cmd.op not_in cmd.grant {return .Forbidden}
	return write(loc, namespace, cmd, source, out, allocator)
}

// Replace an existing registration through the same guarded writer.
// On uncertainty reopen with load before deciding on any further write.
replace :: proc(loc: ^lc.Locator, namespace: string, request: ^pv.Replacement, out: ^pv.Snapshot, allocator := context.allocator) -> pv.Reason {
	out^ = {}
	if !lc.valid_name(namespace) {return .Bad_Value}
	if !pv.replacement_authorized(namespace, request) {return .Forbidden}
	return write(loc, namespace, request, {}, out, allocator)
}

@(private)
write :: proc(loc: ^lc.Locator, namespace: string, request: Write_Request, source: Source, out: ^pv.Snapshot, allocator: mem.Allocator) -> (result: pv.Reason) {
	defer if result != .None {out^ = {}}
	cur, err := new(pv.Snapshot, allocator)
	if err != nil {return .IO}
	defer free(cur, allocator)
	d: Dir
	if r := dir_open(loc, &d); r != .None {return r}
	defer dir_close(&d)
	found, r := admit_database(&d)
	if r != .None {return r}
	reports: [pv.MAX_VIEW]pv.Observation
	defer if cmd, ok := request.(^pv.Command); ok {cmd.reports = nil}
	if !found.found {
		if r = evaluate(cur, request, namespace, source, &reports, true, out); r != .None {return r}
		return create_database(&d, namespace, cur, out)
	}
	db: rawptr
	if db, r = db_open(&d, DB_NAME); r != .None {return r}
	defer _ = sqlite3_close(db)
	if !same_entry(&d, DB_NAME, found) {return .Unsafe}
	if r = exec(db, "BEGIN IMMEDIATE"); r != .None {return r}
	committed := false
	// Closing the connection also rolls back, this only makes it explicit.
	defer if !committed {_ = exec(db, "ROLLBACK")}
	labeled: bool
	if r = read_snapshot(db, namespace, cur, &labeled); r != .None {return r}
	if r = evaluate(cur, request, namespace, source, &reports, labeled, out); r != .None {return r}
	if r = write_snapshot(db, namespace, cur, out, labeled); r != .None {return r}
	if !same_entry(&d, DB_NAME, found) {return .Unsafe}
	r = commit(db)
	committed = r != .IO
	if r != .None {return r}
	if posix.fsync(posix.FD(d.fd)) != .OK {return .Uncertain}
	return .None
}

// The production source: ROOT/NAME/provider-observations, written by the
// operator, one "NAMESPACE ID DRIVER STATE" line per declaration. A missing
// file declares nothing, so every lookup is Unknown. The file is read at most
// once per refresh.
File_Source :: struct {
	loc:    ^lc.Locator,
	loaded: bool,
	ok:     bool,
	n:      int,
	buf:    [MAX_SOURCE_BYTES + 1]u8,
}

file_source :: proc(f: ^File_Source, now: i64) -> Source {
	return Source{ctx = f, lookup = file_lookup, now = now}
}

@(private)
file_read :: proc(f: ^File_Source) -> bool {
	// The caller already holds the profile lock, so no second lock is taken.
	path: [lc.MAX_PATH_BYTES + 1]u8
	_, ok := lc.join_path(path[:lc.MAX_PATH_BYTES], lc.locator_root(f.loc), lc.locator_name(f.loc), SOURCE_NAME)
	if !ok {return false}
	s: posix.stat_t
	if posix.lstat(cstring(&path[0]), &s) != .OK {
		return sys_errno()^ == i32(posix.Errno.ENOENT)
	}
	if u32(transmute(posix._mode_t)s.st_mode) != 0o100600 || s.st_nlink != 1 || s.st_uid != posix.geteuid() {return false}
	fd := posix.open(cstring(&path[0]), {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return false}
	defer posix.close(fd)
	if !acl_free_fd(i32(fd)) {return false}
	for f.n < len(f.buf) {
		n := posix.read(fd, raw_data(f.buf[f.n:]), uint(len(f.buf) - f.n))
		if n < 0 {return false}
		if n == 0 {break}
		f.n += int(n)
	}
	return f.n <= MAX_SOURCE_BYTES
}

// Strict parse of the whole image; the lookup result is for one key.
parse_source :: proc(text, namespace, id: string, driver: pv.Driver) -> (pv.Availability, bool) {
	rest := text
	found := pv.Availability.Unknown
	matched := false
	for len(rest) > 0 {
		end := 0
		for end < len(rest) && rest[end] != '\n' {end += 1}
		if end == len(rest) {return .None, false}
		line := rest[:end]
		rest = rest[end + 1:]
		fields: [4]string
		count, start := 0, 0
		for i in 0 ..= len(line) {
			if i == len(line) || line[i] == ' ' {
				if count == len(fields) || i == start {return .None, false}
				fields[count] = line[start:i]
				count += 1
				start = i + 1
			}
		}
		if count != 4 || !lc.valid_name(fields[0]) || !pv.valid_id(fields[1]) {return .None, false}
		line_driver, ok := pv.driver_parse(fields[2])
		if !ok {return .None, false}
		state: pv.Availability
		switch fields[3] {
		case "configured": state = .Configured
		case "unavailable": state = .Unavailable
		case "failed": state = .Failed
		case: return .None, false
		}
		if fields[0] == namespace && fields[1] == id && line_driver == driver {
			if matched {return .None, false}
			matched = true
			found = state
		}
	}
	return found, true
}

@(private)
file_lookup :: proc(ctx: rawptr, namespace, id: string, driver: pv.Driver) -> (pv.Availability, bool) {
	f := cast(^File_Source)ctx
	if !f.loaded {
		f.loaded = true
		f.ok = file_read(f)
	}
	if !f.ok {return .None, false}
	return parse_source(string(f.buf[:f.n]), namespace, id, driver)
}
