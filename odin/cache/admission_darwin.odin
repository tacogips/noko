#+build darwin
package cache

// Admission of one <id>.cache.sqlite. Existing files are inspected read only,
// or on a private copy when a WAL is involved, before any writable access.
// A nonzero rollback journal is refused and never discarded.

import policy "../cachepolicy"
import "core:c"
import "core:fmt"
import "core:strings"
import "core:sys/posix"

foreign import system "system:System"

@(private)
foreign system {
	flock :: proc "c" (fd: i32, operation: i32) -> i32 ---
	fsync :: proc "c" (fd: i32) -> i32 ---
	renameatx_np :: proc "c" (from_fd: i32, from: cstring, to_fd: i32, to: cstring, flags: u32) -> i32 ---
	unlinkat :: proc "c" (fd: i32, name: cstring, flags: i32) -> i32 ---
	arc4random_buf :: proc "c" (buf: rawptr, size: c.size_t) ---
}

@(private)
APPLICATION_ID :: 1_380_533_064
@(private)
COPY_LIMIT :: 256 * 1024 * 1024
@(private)
LOCK_NAME :: ".cache-open.lock"
@(private)
LOCK_EXCLUSIVE_NONBLOCK :: i32(2 | 4)
@(private)
RENAME_EXCL :: u32(4)
@(private)
AT_REMOVEDIR :: i32(0x80)

@(private)
Identity :: struct {
	device: i32,
	inode:  u64,
}

@(private)
SIDE_SUFFIXES := [3]string{"-wal", "-shm", "-journal"}
// A resolved root, a separator, the longest leaf of this package and the NUL.
@(private)
PATH_BYTES :: 4096 + 256

@(private)
File_Info :: struct {
	exists:   bool,
	identity: Identity,
	size:     i64,
	mode:     u32,
	links:    int,
	owned:    bool,
}

// What inspection accepted. An absent side file is part of it.
@(private)
Admitted :: struct {
	main:  File_Info,
	sides: [len(SIDE_SUFFIXES)]File_Info,
}

@(private)
Conn :: struct {
	db:     rawptr,
	dir:    posix.FD,
	lock:   posix.FD,
	in_txn: bool,
}

@(private)
mode_bits :: proc(st: posix.stat_t) -> u32 {
	return u32(transmute(posix._mode_t)st.st_mode)
}

@(private)
permissions :: proc(bits: u16) -> posix.mode_t {
	return transmute(posix.mode_t)bits
}

@(private)
info_of :: proc(st: posix.stat_t) -> File_Info {
	return File_Info {
		exists = true,
		identity = {i32(st.st_dev), u64(st.st_ino)},
		size = i64(st.st_size),
		mode = mode_bits(st),
		links = int(st.st_nlink),
		owned = u32(st.st_uid) == u32(posix.geteuid()),
	}
}

@(private)
inspect_name :: proc(dir: posix.FD, name: string) -> (File_Info, Error) {
	st: posix.stat_t
	if posix.fstatat(dir, strings.clone_to_cstring(name), &st, {.SYMLINK_NOFOLLOW}) != .OK {
		if posix.errno() == .ENOENT {
			return {}, .None
		}
		return {}, .Io
	}
	return info_of(st), .None
}

@(private)
regular_owned :: proc(f: File_Info) -> bool {
	return f.mode & 0o170000 == 0o100000 && f.owned && f.links == 1
}

@(private)
random_name :: proc(prefix: string) -> string {
	bytes: [8]u8
	arc4random_buf(&bytes[0], len(bytes))
	return fmt.aprintf("%s%x", prefix, transmute(u64)bytes)
}

@(private)
remove_name :: proc(dir: posix.FD, name: string, flags: i32 = 0) {
	_ = unlinkat(i32(dir), strings.clone_to_cstring(name), flags)
}

@(private)
close_conn :: proc(conn: ^Conn) {
	if conn.db != nil {
		if conn.in_txn {
			_, _ = execute(conn.db, "ROLLBACK")
			conn.in_txn = false
		}
		close_db(conn.db)
		conn.db = nil
	}
	if conn.lock >= 0 {
		posix.close(conn.lock)
		conn.lock = -1
	}
	if conn.dir >= 0 {
		posix.close(conn.dir)
		conn.dir = -1
	}
}

@(private)
make_directories :: proc(path: string) {
	for i in 1 ..< len(path) {
		if path[i] == '/' {
			_ = posix.mkdir(strings.clone_to_cstring(path[:i]), permissions(0o700))
		}
	}
	_ = posix.mkdir(strings.clone_to_cstring(path), permissions(0o700))
}

// Checked before a root reaches any system call: a NUL or an overlong name
// would otherwise act on a prefix of it.
@(private)
valid_root :: proc(root: string) -> bool {
	return len(root) >= 1 && len(root) <= 1024 && strings.index_byte(root, 0) < 0
}

// Pin the private owner directory and return its resolved path.
@(private)
pin_root :: proc(root: string) -> (dir: posix.FD, full: string, err: Error) {
	dir = -1
	if !valid_root(root) {
		return -1, "", .Invalid
	}
	name := strings.clone_to_cstring(root)
	dir = posix.open(name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dir < 0 {
		return -1, "", .Foreign_Database
	}
	defer if err != .None {
		posix.close(dir)
		dir = -1
	}
	held: posix.stat_t
	if posix.fstat(dir, &held) != .OK {
		return dir, "", .Io
	}
	if mode_bits(held) != 0o040700 || u32(held.st_uid) != u32(posix.geteuid()) {
		return dir, "", .Foreign_Database
	}
	// realpath would allocate its own result for a nil buffer.
	buffer := make([]u8, 4096)
	if len(buffer) != 4096 {
		return dir, "", .Io
	}
	resolved := posix.realpath(name, raw_data(buffer))
	if resolved == nil {
		return dir, "", .Io
	}
	current: posix.stat_t
	if posix.lstat(resolved, &current) != .OK || info_of(current).identity != info_of(held).identity {
		return dir, "", .Foreign_Database
	}
	return dir, string(resolved), .None
}

@(private)
take_lock :: proc(dir: posix.FD) -> (fd: posix.FD, err: Error) {
	fd = posix.openat(dir, LOCK_NAME, {.RDWR, .CREAT, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, permissions(0o600))
	if fd < 0 {
		return -1, .Foreign_Database
	}
	defer if err != .None {
		posix.close(fd)
		fd = -1
	}
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK {
		return fd, .Io
	}
	held := info_of(st)
	named := inspect_name(dir, LOCK_NAME) or_return
	if !regular_owned(held) || held.mode & 0o777 != 0o600 || named.identity != held.identity {
		return fd, .Foreign_Database
	}
	if flock(i32(fd), LOCK_EXCLUSIVE_NONBLOCK) != 0 {
		return fd, .Busy
	}
	return fd, .None
}

@(private)
admission_step :: proc(store: Store, at: Admission_Step, name: string) {
	when CACHE_FAULTS {
		if store.on_step != nil {
			store.on_step(store.step_data, at, name)
		}
	}
}

// SQLite is given a path while every check holds descriptors. Require that
// `full` still leads to the private directory held by `dir`, and `name` below it
// to the expected file. A check covers changes visible when it runs.
@(private)
path_bound :: proc(dir: posix.FD, full, name: string, want: Identity) -> Error {
	held, now: posix.stat_t
	if posix.fstat(dir, &held) != .OK {
		return .Io
	}
	buffer: [PATH_BYTES]u8
	if len(full) == 0 || len(full) + len(name) + 2 > len(buffer) {
		return .Io
	}
	end := copy(buffer[:], full)
	if posix.lstat(cstring(&buffer[0]), &now) != .OK {
		return .Foreign_Database
	}
	root := info_of(now)
	if root.identity != info_of(held).identity || root.mode != 0o040700 || !root.owned {
		return .Foreign_Database
	}
	buffer[end] = '/'
	copy(buffer[end + 1:], name)
	if posix.lstat(cstring(&buffer[0]), &now) != .OK {
		return .Foreign_Database
	}
	leaf := info_of(now)
	if leaf.identity != want || !regular_owned(leaf) {
		return .Foreign_Database
	}
	return .None
}

// Make the created seed durable, and only that file.
@(private)
sync_created :: proc(dir: posix.FD, name: string, made: Identity) -> Error {
	fd := posix.openat(dir, strings.clone_to_cstring(name), {.RDWR, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {
		return .Io
	}
	result := Error.None
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK {
		result = .Io
	} else if info_of(st).identity != made {
		result = .Foreign_Database
	} else if fsync(i32(fd)) != 0 {
		result = .Io
	}
	if posix.close(fd) != .OK && result == .None {
		result = .Io
	}
	return result
}

// Whether `name` is the private file this call created.
@(private)
created_here :: proc(dir: posix.FD, name: string, made: Identity) -> bool {
	now, err := inspect_name(dir, name)
	return err == .None && now.exists && now.identity == made && regular_owned(now) && now.mode & 0o777 == 0o600
}

// Publish an identity-only database without replacing any name. The stage is
// removed only while it is still the file created here and was not installed.
@(private)
publish_seed :: proc(store: Store, dir: posix.FD, full, leaf: string) -> Error {
	stage := random_name(".seed-")
	cstage := strings.clone_to_cstring(stage)
	fd := posix.openat(dir, cstage, {.RDWR, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, permissions(0o600))
	if fd < 0 {
		return .Io
	}
	st: posix.stat_t
	stated := posix.fstat(fd, &st) == .OK
	closed := posix.close(fd) == .OK
	// Without the identity of the stage its name is never touched again.
	if !stated {
		return .Io
	}
	made := info_of(st).identity
	staged := true
	defer if staged && created_here(dir, stage, made) {
		remove_name(dir, stage)
	}
	if !closed {
		return .Io
	}
	path_bound(dir, full, stage, made) or_return
	{
		db := open_db(strings.concatenate({full, "/", stage}), OPEN_READWRITE | OPEN_NOFOLLOW) or_return
		defer close_db(db)
		path_bound(dir, full, stage, made) or_return
		_ = execute(db, "PRAGMA auto_vacuum=FULL") or_return
		_ = execute(db, "PRAGMA application_id=1380533064") or_return
		_ = execute(db, "PRAGMA user_version=2") or_return
	}
	sync_created(dir, stage, made) or_return
	admission_step(store, .Seed_Synced, stage)
	if !created_here(dir, stage, made) {
		return .Foreign_Database
	}
	when CACHE_FAULTS {
		if store.fault == .Before_Publish {
			posix._exit(86)
		}
	}
	if renameatx_np(i32(dir), cstage, i32(dir), strings.clone_to_cstring(leaf), RENAME_EXCL) != 0 {
		// Another file holds the leaf: admission judges it, the stage goes.
		if posix.errno() != .EEXIST {
			return .Io
		}
	} else {
		staged = false
		installed := inspect_name(dir, leaf) or_return
		if installed.identity != made {
			return .Foreign_Database
		}
		admission_step(store, .Seed_Installed, stage)
	}
	return .None if fsync(i32(dir)) == 0 else .Io
}

// "name:type:not-null:primary;" for each column. `sql` is PRAGMA table_xinfo,
// which also lists the generated and hidden columns that table_info leaves out.
// No historical layout has one, so each is refused.
@(private)
table_shape :: proc(db: rawptr, sql: cstring) -> (shape: string, err: Error) {
	stmt := prepare(db, sql) or_return
	defer finalize(stmt)
	b := strings.builder_make()
	for {
		row := step(stmt) or_return
		if !row {
			break
		}
		name := column_string(stmt, 1) or_return
		kind := column_string(stmt, 2) or_return
		not_null := column_int(stmt, 3) or_return
		primary := column_int(stmt, 5) or_return
		hidden := column_int(stmt, 6) or_return
		if hidden != 0 {
			return "", .Foreign_Database
		}
		fmt.sbprintf(&b, "%s:%s:%d:%d;", name, strings.to_upper(kind), not_null, primary)
	}
	return strings.to_string(b), .None
}

// "partial:column:descending:collation;" for each key column of the selected
// index, in key order. Auxiliary index records are not key columns.
@(private)
index_keys :: proc(db: rawptr, sql: cstring) -> (shape: string, err: Error) {
	stmt := prepare(db, sql) or_return
	defer finalize(stmt)
	b := strings.builder_make()
	for {
		row := step(stmt) or_return
		if !row {
			break
		}
		partial := column_int(stmt, 0) or_return
		name := column_string(stmt, 1) or_return
		descending := column_int(stmt, 2) or_return
		collation := column_string(stmt, 3) or_return
		// Collation names are case-insensitive and reported as declared.
		fmt.sbprintf(&b, "%d:%s:%d:%s;", partial, name, descending, strings.to_upper(collation))
	}
	return strings.to_string(b), .None
}

@(private)
PRIMARY_KEYS :: "0:scope:0:BINARY;0:key:0:BINARY;"
@(private)
LRU_KEYS :: "0:access_seq:0:BINARY;0:scope:0:BINARY;0:key:0:BINARY;"
@(private)
EXPIRY_KEYS :: "0:fetched_ms:0:BINARY;"
@(private)
POLICY_SHAPE :: "id:INTEGER:0:1;ttl_seconds:INTEGER:1:0;max_bytes:INTEGER:1:0;sequence:INTEGER:1:0;"
@(private)
ENTRY_SHAPE :: "scope:TEXT:1:1;key:TEXT:1:2;payload_json:TEXT:1:0;fetched_ms:INTEGER:1:0;revision:TEXT:1:0;byte_count:INTEGER:1:0;access_seq:INTEGER:1:0;"
@(private)
PROTECTED_SHAPE :: "protected:INTEGER:1:0;"
@(private)
BINDING_SHAPE :: "scope:TEXT:1:1;key:TEXT:1:2;value:TEXT:1:0;"

// Every present column must collate as binary, however its layout spells that.
// SQLite's parsed schema answers, so no declaration text is interpreted here.
@(private)
binary_columns :: proc(db: rawptr, protected: bool) -> Error {
	columns := [?]cstring{"scope", "key", "payload_json", "fetched_ms", "revision", "byte_count", "access_seq", "protected"}
	present := len(columns) if protected else len(columns) - 1
	for column in columns[:present] {
		collation: cstring
		rc := sqlite3_table_column_metadata(db, "main", "cache_entries", column, nil, &collation, nil, nil, nil)
		if rc != SQLITE_OK {
			return rc_error(rc)
		}
		// lifetime: SQLite owns the name until the schema changes, so it is
		// compared before the connection is used again.
		if collation == nil || !strings.equal_fold(string(collation), "BINARY") {
			return .Foreign_Database
		}
	}
	return .None
}

// Every stored row holds what this package can have written: names and a
// revision within their limits, a protection flag of 0 or 1, and no rank or
// exchange revision ahead of the durable counter, which would be issued again.
// The values are read as SQLite's own views, so nothing is copied.
@(private)
inspect_rows :: proc(db: rawptr, protected: bool) -> Error {
	counter := query_int(db, "SELECT sequence FROM cache_policy WHERE id=1") or_return
	sql: cstring = "SELECT scope,key,revision,access_seq,protected FROM cache_entries" if protected else "SELECT scope,key,revision,access_seq,0 FROM cache_entries"
	stmt := prepare(db, sql) or_return
	defer finalize(stmt)
	for {
		found := step(stmt) or_return
		if !found {
			return .None
		}
		scope := column_view(stmt, 0) or_return
		key := column_view(stmt, 1) or_return
		revision := column_view(stmt, 2) or_return
		rank := column_int(stmt, 3) or_return
		flag := column_int(stmt, 4) or_return
		if !policy.valid_name(scope, 512) || !policy.valid_name(key, 1024) || !policy.valid_revision(revision) {
			return .Foreign_Database
		}
		if (flag != 0 && flag != 1) || !policy.counter_covers(counter, rank, revision) {
			return .Foreign_Database
		}
	}
}

// Accept the identity seed or an exact historical layout, returning its
// generation.
@(private)
inspect_layout :: proc(db: rawptr) -> (generation: i64, err: Error) {
	app := query_int(db, "PRAGMA application_id") or_return
	generation = query_int(db, "PRAGMA user_version") or_return
	if app != APPLICATION_ID || generation < 0 || generation > 2 {
		return 0, .Foreign_Database
	}
	// Eviction compares names as bytes, so they must be stored as UTF-8.
	encoding := query_text(db, "PRAGMA encoding") or_return
	if encoding != "UTF-8" {
		return 0, .Foreign_Database
	}
	objects, policies, entries, bindings: int
	{
		stmt := prepare(db, "SELECT type,name,tbl_name FROM sqlite_master") or_return
		defer finalize(stmt)
		for {
			row := step(stmt) or_return
			if !row {
				break
			}
			kind := column_string(stmt, 0) or_return
			name := column_string(stmt, 1) or_return
			table := column_string(stmt, 2) or_return
			objects += 1
			switch {
			case kind == "table" && name == "cache_policy":
				policies += 1
			case kind == "table" && name == "cache_entries":
				entries += 1
			case kind == "table" && name == "durable_bindings":
				bindings += 1
			case kind == "index" && (name == "cache_lru" || name == "cache_expiry") && table == "cache_entries":
			case kind == "index" && name == "sqlite_autoindex_cache_entries_1" && table == "cache_entries":
			case kind == "index" && name == "sqlite_autoindex_durable_bindings_1" && table == "durable_bindings":
			case:
				return 0, .Foreign_Database
			}
		}
	}
	if objects == 0 {
		return generation, .None
	}
	if policies != 1 || entries != 1 {
		return 0, .Foreign_Database
	}
	policy_shape := table_shape(db, "PRAGMA table_xinfo(cache_policy)") or_return
	entry_shape := table_shape(db, "PRAGMA table_xinfo(cache_entries)") or_return
	if policy_shape != POLICY_SHAPE || (entry_shape != ENTRY_SHAPE && entry_shape != ENTRY_SHAPE + PROTECTED_SHAPE) {
		return 0, .Foreign_Database
	}
	if bindings == 1 {
		binding_shape := table_shape(db, "PRAGMA table_xinfo(durable_bindings)") or_return
		if binding_shape != BINDING_SHAPE {
			return 0, .Foreign_Database
		}
	}
	// Names are compared by their column's collation, so every column must be
	// binary, and both indexes over them must agree.
	binary_columns(db, entry_shape != ENTRY_SHAPE) or_return
	primary := index_keys(db, `SELECT l.partial,x.name,x."desc",x.coll FROM pragma_index_list('cache_entries') AS l,pragma_index_xinfo(l.name) AS x WHERE l.origin='pk' AND x."key"=1 ORDER BY x.seqno`) or_return
	lru := index_keys(db, `SELECT l.partial,x.name,x."desc",x.coll FROM pragma_index_list('cache_entries') AS l,pragma_index_xinfo(l.name) AS x WHERE l.name='cache_lru' AND x."key"=1 ORDER BY x.seqno`) or_return
	if primary != PRIMARY_KEYS || (lru != "" && lru != LRU_KEYS) {
		return 0, .Foreign_Database
	}
	// Absent before an upgrade. A unique or partial one would constrain or miss
	// rows, so only the ordinary index of ensure_schema is accepted.
	indexed := query_int(db, "SELECT count(*) FROM sqlite_master WHERE name='cache_expiry'") or_return
	if indexed != 0 {
		expiry := index_keys(db, `SELECT l.partial,x.name,x."desc",x.coll FROM pragma_index_list('cache_entries') AS l,pragma_index_xinfo(l.name) AS x WHERE l.name='cache_expiry' AND l."unique"=0 AND x."key"=1 ORDER BY x.seqno`) or_return
		if expiry != EXPIRY_KEYS {
			return 0, .Foreign_Database
		}
	}
	rows := query_int(db, "SELECT count(*) FROM cache_policy") or_return
	good := query_int(db, "SELECT count(*) FROM cache_policy WHERE id=1 AND typeof(ttl_seconds)='integer' AND ttl_seconds BETWEEN 1 AND 31536000 AND typeof(max_bytes)='integer' AND max_bytes BETWEEN 1 AND 68719476736 AND typeof(sequence)='integer' AND sequence>=0") or_return
	if rows != 1 || good != 1 {
		return 0, .Foreign_Database
	}
	// Before anything composes, copies or changes a stored value.
	inspect_rows(db, entry_shape != ENTRY_SHAPE) or_return
	ambiguous := query_int(db, "SELECT EXISTS(SELECT 1 FROM cache_entries GROUP BY cache_nfc(scope),cache_nfc(key) HAVING count(*) > 1)") or_return
	if ambiguous != 0 {
		return 0, .Invalid
	}
	return generation, .None
}

// Close a descriptor of an inspection once and report whether that worked.
@(private)
release :: proc(fd: posix.FD, probe: ^Probe, site: Close_Site) -> bool {
	closed := posix.close(fd) == .OK
	when CACHE_FAULTS {
		if probe != nil {
			probe.releases[site] += 1
			if probe.fail_close == site {
				return false
			}
		}
	}
	return closed
}

@(private)
read_header :: proc(dir: posix.FD, name: string, buffer: []u8, probe: ^Probe) -> (n: int, err: Error) {
	fd := posix.openat(dir, strings.clone_to_cstring(name), {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {
		return 0, .Foreign_Database
	}
	got := posix.read(fd, raw_data(buffer), c.size_t(len(buffer)))
	if !release(fd, probe, .Header) || got < 0 {
		return 0, .Io
	}
	return int(got), .None
}

// Both descriptors are released once, and the first failure is the result.
@(private)
copy_file :: proc(source_dir: posix.FD, source: string, target_dir: posix.FD, target: string, budget: ^i64, probe: ^Probe) -> Error {
	buffer := make([]u8, 65536)
	if len(buffer) != 65536 {
		return .Io
	}
	input := posix.openat(source_dir, strings.clone_to_cstring(source), {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if input < 0 {
		return .Foreign_Database
	}
	output := posix.openat(target_dir, strings.clone_to_cstring(target), {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, permissions(0o600))
	if output < 0 {
		_ = release(input, probe, .Copy_Source)
		return .Io
	}
	result := copy_bytes(input, output, buffer, budget)
	if !release(output, probe, .Copy_Target) && result == .None {
		result = .Io
	}
	if !release(input, probe, .Copy_Source) && result == .None {
		result = .Io
	}
	return result
}

@(private)
copy_bytes :: proc(input, output: posix.FD, buffer: []u8, budget: ^i64) -> Error {
	for {
		n := int(posix.read(input, raw_data(buffer), c.size_t(len(buffer))))
		if n < 0 {
			return .Io
		}
		if n == 0 {
			return .None
		}
		budget^ -= i64(n)
		if budget^ < 0 {
			return .Foreign_Database
		}
		done := 0
		for done < n {
			remaining: int = n - done
			written := int(posix.write(output, raw_data(buffer[done:]), c.size_t(remaining)))
			if written <= 0 {
				return .Io
			}
			done += written
		}
	}
}

// Inspect a WAL database on an owned copy so the live files stay untouched.
@(private)
probe_copy :: proc(dir: posix.FD, full, leaf: string, has_wal: bool, probe: ^Probe) -> (err: Error) {
	stage := random_name(".probe-")
	if posix.mkdirat(dir, strings.clone_to_cstring(stage), permissions(0o700)) != .OK {
		return .Io
	}
	defer remove_name(dir, stage, AT_REMOVEDIR)
	target := posix.openat(dir, strings.clone_to_cstring(stage), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if target < 0 {
		return .Io
	}
	defer posix.close(target)
	defer for suffix in ([]string{"", "-wal", "-shm", "-journal"}) {
		remove_name(target, strings.concatenate({leaf, suffix}))
	}
	budget := i64(COPY_LIMIT)
	copy_file(dir, leaf, target, leaf, &budget, probe) or_return
	if has_wal {
		wal := strings.concatenate({leaf, "-wal"})
		copy_file(dir, wal, target, wal, &budget, probe) or_return
	}
	copied := inspect_name(target, leaf) or_return
	probe_root := strings.concatenate({full, "/", stage})
	path_bound(target, probe_root, leaf, copied.identity) or_return
	db := open_db(strings.concatenate({probe_root, "/", leaf}), OPEN_READWRITE | OPEN_NOFOLLOW) or_return
	defer close_db(db)
	path_bound(target, probe_root, leaf, copied.identity) or_return
	_ = inspect_layout(db) or_return
	return .None
}

@(private)
inspect_sides :: proc(dir: posix.FD, leaf: string) -> (sides: [len(SIDE_SUFFIXES)]File_Info, err: Error) {
	for suffix, i in SIDE_SUFFIXES {
		sides[i] = inspect_name(dir, strings.concatenate({leaf, suffix})) or_return
	}
	return sides, .None
}

// The names still hold exactly what was admitted: the same files with the same
// size, mode, links and owner, and nothing where nothing was.
@(private)
still_admitted :: proc(dir: posix.FD, leaf: string, admitted: Admitted) -> Error {
	main := inspect_name(dir, leaf) or_return
	sides := inspect_sides(dir, leaf) or_return
	if main != admitted.main {
		return .Foreign_Database
	}
	for side, i in sides {
		if side != admitted.sides[i] {
			return .Foreign_Database
		}
	}
	return .None
}

// Every check that must pass before the live files may change.
@(private)
admit_existing :: proc(dir: posix.FD, full, leaf: string, main: File_Info, probe: ^Probe) -> (admitted: Admitted, err: Error) {
	if !regular_owned(main) || main.size < 100 {
		return {}, .Foreign_Database
	}
	sides := inspect_sides(dir, leaf) or_return
	for side in sides {
		if side.exists && (!regular_owned(side) || side.mode & 0o777 != 0o600) {
			return {}, .Foreign_Database
		}
	}
	wal, journal := sides[0], sides[2]
	if journal.exists && journal.size > 0 {
		first: [1]u8
		n := read_header(dir, strings.concatenate({leaf, "-journal"}), first[:], probe) or_return
		if n != 1 || first[0] != 0 {
			return {}, .Foreign_Database
		}
	}
	header: [100]u8
	n := read_header(dir, leaf, header[:], probe) or_return
	if n != 100 || string(header[:16]) != "SQLite format 3\x00" {
		return {}, .Foreign_Database
	}
	path_bound(dir, full, leaf, main.identity) or_return
	if (header[18] == 2 && header[19] == 2) || (wal.exists && wal.size > 0) {
		probe_copy(dir, full, leaf, wal.exists, probe) or_return
	} else {
		db := open_db(strings.concatenate({full, "/", leaf}), OPEN_READONLY | OPEN_NOFOLLOW) or_return
		defer close_db(db)
		path_bound(dir, full, leaf, main.identity) or_return
		_ = inspect_layout(db) or_return
	}
	admitted = {main, sides}
	still_admitted(dir, leaf, admitted) or_return
	return admitted, .None
}

// Narrow the admitted database to owner access. The descriptor must be that very
// file before its mode is touched.
@(private)
tighten_admitted :: proc(dir: posix.FD, leaf: string, admitted: ^Admitted) -> Error {
	fd := posix.openat(dir, strings.clone_to_cstring(leaf), {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {
		return .Foreign_Database
	}
	result := Error.None
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK {
		result = .Io
	} else if info_of(st) != admitted.main {
		result = .Foreign_Database
	} else if posix.fchmod(fd, permissions(0o600)) != .OK {
		result = .Io
	}
	if posix.close(fd) != .OK && result == .None {
		result = .Io
	}
	if result == .None {
		admitted.main.mode = 0o100600
	}
	return result
}

@(private)
ensure_schema :: proc(db: rawptr) -> Error {
	statements := [?]cstring {
		"PRAGMA application_id=1380533064",
		"PRAGMA user_version=2",
		"CREATE TABLE IF NOT EXISTS cache_policy(id INTEGER PRIMARY KEY CHECK(id=1), ttl_seconds INTEGER NOT NULL, max_bytes INTEGER NOT NULL, sequence INTEGER NOT NULL)",
		"INSERT OR IGNORE INTO cache_policy VALUES(1,86400,268435456,0)",
		"CREATE TABLE IF NOT EXISTS cache_entries(scope TEXT NOT NULL,key TEXT NOT NULL,payload_json TEXT NOT NULL,fetched_ms INTEGER NOT NULL,revision TEXT NOT NULL,byte_count INTEGER NOT NULL,access_seq INTEGER NOT NULL,protected INTEGER NOT NULL DEFAULT 0,PRIMARY KEY(scope,key))",
	}
	for sql in statements {
		_ = execute(db, sql) or_return
	}
	has := query_int(db, "SELECT count(*) FROM pragma_table_info('cache_entries') WHERE name='protected'") or_return
	if has == 0 {
		_ = execute(db, "ALTER TABLE cache_entries ADD COLUMN protected INTEGER NOT NULL DEFAULT 0") or_return
	}
	_ = execute(db, "CREATE INDEX IF NOT EXISTS cache_lru ON cache_entries(access_seq,scope COLLATE BINARY,key COLLATE BINARY)") or_return
	_ = execute(db, "CREATE INDEX IF NOT EXISTS cache_expiry ON cache_entries(fetched_ms)") or_return
	return .None
}

// Return a connection holding the coordination lock inside an immediate
// transaction. existing_only never creates the root or a database.
@(private)
open_conn :: proc(store: Store, id: string, existing_only: bool, expected: Maybe(Identity)) -> (conn: Conn, err: Error) {
	conn.dir = -1
	conn.lock = -1
	if !policy.valid_id(id, existing_only) || !valid_root(store.root) {
		return conn, .Invalid
	}
	defer if err != .None {
		close_conn(&conn)
	}
	if !existing_only {
		make_directories(store.root)
	}
	dir, full := pin_root(store.root) or_return
	conn.dir = dir
	conn.lock = take_lock(dir) or_return
	leaf := strings.concatenate({id, ".cache.sqlite"})
	main := inspect_name(dir, leaf) or_return
	if !main.exists {
		if existing_only {
			return conn, .Foreign_Database
		}
		sides := inspect_sides(dir, leaf) or_return
		for side in sides {
			if side.exists {
				return conn, .Foreign_Database
			}
		}
		publish_seed(store, dir, full, leaf) or_return
		main = inspect_name(dir, leaf) or_return
	}
	if want, ok := expected.?; ok && main.identity != want {
		return conn, .Foreign_Database
	}
	admitted := admit_existing(dir, full, leaf, main, store.probe) or_return
	admission_step(store, .Inspected, leaf)
	still_admitted(dir, leaf, admitted) or_return
	// Those checks use the held directory. A root moved since inspection is
	// refused before its file's mode is touched.
	path_bound(dir, full, leaf, admitted.main.identity) or_return
	tighten_admitted(dir, leaf, &admitted) or_return
	admission_step(store, .Writable_Open, leaf)
	// The side files steer recovery, so they are checked again right before it.
	still_admitted(dir, leaf, admitted) or_return
	path_bound(dir, full, leaf, main.identity) or_return
	conn.db = open_db(strings.concatenate({full, "/", leaf}), OPEN_READWRITE | OPEN_NOFOLLOW) or_return
	when CACHE_FAULTS {
		if store.probe != nil && !register_nfc(conn.db, store.probe) {
			return conn, .Io
		}
	}
	path_bound(dir, full, leaf, main.identity) or_return
	mode := query_text(conn.db, "PRAGMA journal_mode=DELETE") or_return
	if mode != "delete" {
		return conn, .Foreign_Database
	}
	settings := [?]cstring{"PRAGMA trusted_schema=OFF", "PRAGMA secure_delete=ON", "PRAGMA synchronous=FULL", "PRAGMA fullfsync=ON"}
	for sql in settings {
		_ = execute(conn.db, sql) or_return
	}
	// The mode is stored in the file, and setting it is a write even when it does
	// not change. A store that already has it opens beside a reader.
	if (query_int(conn.db, "PRAGMA auto_vacuum") or_return) != AUTO_VACUUM_FULL {
		_ = execute(conn.db, "PRAGMA auto_vacuum=FULL") or_return
	}
	_ = execute(conn.db, "BEGIN IMMEDIATE") or_return
	conn.in_txn = true
	path_bound(dir, full, leaf, main.identity) or_return
	_ = inspect_layout(conn.db) or_return
	ensure_schema(conn.db) or_return
	return conn, .None
}

// The single publication point. A refused operation rolls back on close, and so
// does one whose arena saw a failed allocation: what it built is incomplete.
@(private)
publish :: proc(store: Store, conn: ^Conn, arena: ^Arena, err: Error) -> Error {
	err := err
	if arena.latch.failed {
		err = .Io
	}
	if !policy.commit_allowed(err != .None) {
		return err
	}
	when CACHE_FAULTS {
		if store.fault == .Before_Commit {
			posix._exit(86)
		}
	}
	if _, commit := execute(conn.db, "COMMIT"); commit != .None {
		when CACHE_FAULTS {
			if probe := arena.probe; probe != nil {
				probe.commit_refused = true
				probe.commit_active = sqlite3_get_autocommit(conn.db) == 0
				probe.commit_changes = int(sqlite3_total_changes(conn.db))
			}
		}
		return commit
	}
	conn.in_txn = false
	return err
}

@(private)
AUTO_VACUUM_FULL :: 1
