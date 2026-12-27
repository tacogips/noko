#+build darwin
package keylocal

// The owner-only Hako SQLite store of managed grants
// (docs/migration/noko-service-key-lifetime.md). Every operation pins the key
// directory, takes its lock, revalidates the files, runs bounded immediate
// transactions and commits the observed clock floor before it answers.
// Decisions belong to odin/servicekeys. The token never enters the store.

import sk ".."
import "core:crypto"
import "core:crypto/sha2"
import "core:mem"
import "core:sys/posix"
import "core:time"

ID_BYTES :: 16
TOKEN_BYTES :: 68 // "nk1_" and 64 lowercase hex digits
DELIVERY_BYTES :: TOKEN_BYTES + 1

Error :: enum u8 {
	None,
	Refused, // the request is not allowed by the current state
	Unsafe, // a path, owner, mode or identity check failed
	Busy,
	Corrupt,
	Unavailable,
	Uncertain, // a commit may or may not have happened, inspect before retry
}

// Injected failures for native tests. Production passes the zero value.
Fault :: enum u8 {
	None,
	Entropy,
	Short_Write,
	Commit_Pending,
	Commit_Activate,
	Commit_Revoke,
	Commit_List,
}

// Process boundaries for the crash driver build.
Cut :: enum u8 {
	None,
	Before_Pending,
	After_Pending,
	Before_Activate,
	After_Activate,
	Before_Revoke,
	After_Revoke,
}

Options :: struct {
	wall:  u64, // zero reads the system clock
	fault: Fault,
	die:   Cut,
}

State :: enum u8 {
	Pending,
	Active,
	Expired,
	Revoked,
}

Info :: struct {
	instance:   [ID_BYTES]u8,
	generation: u64,
	scopes:     sk.Scopes,
	issued:     u64,
	expires:    u64,
	state:      State,
}

@(private)
Row :: struct {
	id:     [ID_BYTES]u8,
	digest: [32]u8,
	grant:  sk.Grant,
}

@(private)
Session :: struct {
	dir:       i32,
	dir_meta:  Meta,
	db:        rawptr,
	db_meta:   Meta,
	in_txn:    bool,
	records:   int,
	ledger:    sk.Ledger,
	instance:  [ID_BYTES]u8,
}

@(private)
SCHEMA := [?]cstring {
	"CREATE TABLE meta (singleton INTEGER PRIMARY KEY CHECK(singleton=1), version INTEGER NOT NULL CHECK(version=1), instance BLOB NOT NULL CHECK(length(instance)=16), highest BLOB NOT NULL CHECK(length(highest)=8), host INTEGER NOT NULL CHECK(host BETWEEN 0 AND 2), floor INTEGER NOT NULL CHECK(floor>=0)) STRICT",
	"CREATE TABLE grants (id BLOB PRIMARY KEY CHECK(length(id)=16), digest BLOB NOT NULL UNIQUE CHECK(length(digest)=32), instance BLOB NOT NULL CHECK(length(instance)=16), generation BLOB NOT NULL CHECK(length(generation)=8), scopes INTEGER NOT NULL CHECK(scopes BETWEEN 1 AND 31), issued INTEGER NOT NULL CHECK(issued>0), expires INTEGER NOT NULL CHECK(expires>issued AND expires-issued<=86400), active INTEGER NOT NULL CHECK(active IN (0,1)), revoked INTEGER NOT NULL CHECK(revoked IN (0,1))) STRICT",
}

@(private)
SELECT_ROWS :: "SELECT id, digest, instance, generation, scopes, issued, expires, active, revoked FROM grants"
@(private)
SELECT_ROW :: "SELECT id, digest, instance, generation, scopes, issued, expires, active, revoked FROM grants WHERE id=?1"

@(private)
pack :: proc(v: u64) -> (out: [8]u8) {
	for i in 0 ..< 8 {out[i] = u8(v >> u64(56 - 8 * i))}
	return
}

@(private)
unpack :: proc(b: [8]u8) -> (v: u64) {
	for x in b {v = v << 8 | u64(x)}
	return
}

@(private)
words :: proc(b: [ID_BYTES]u8) -> [2]u64 {
	return transmute([2]u64)b
}

@(private)
scope_bits :: proc(s: sk.Scopes) -> i64 {
	return i64(transmute(u8)s)
}

// ---------------------------------------------------------------- session

@(private)
close_session :: proc(s: ^Session) {
	if s.db != nil {
		if s.in_txn {_ = sql_run(s.db, "ROLLBACK")}
		_ = sqlite3_close(s.db)
		s.db = nil
	}
	if s.dir >= 0 {
		posix.close(posix.FD(s.dir)) // releases the lock
		s.dir = -1
	}
	s.in_txn = false
}

// Check the database and journal by name. The descriptor used for the ACL and
// flush checks is closed before SQLite opens the file.
@(private)
check_files :: proc(s: ^Session) -> Error {
	if _, clean := dir_contents(s.dir); !clean {return .Unsafe}
	m, found, ok := named_meta(s.dir, "keys.db")
	if !ok {return .Unavailable}
	if !found {return .Unavailable}
	if !private_file(m, s.dir_meta.device) {return .Unsafe}
	journal, jfound, jok := named_meta(s.dir, "keys.db-journal")
	if !jok {return .Unavailable}
	if jfound && !private_file(journal, s.dir_meta.device) {return .Unsafe}
	fd := i32(posix.openat(posix.FD(s.dir), "keys.db", {.NOFOLLOW, .CLOEXEC, .NONBLOCK}, {}))
	if fd < 0 {return .Unsafe}
	defer posix.close(posix.FD(fd))
	opened, mok := fd_meta(fd)
	if !mok || opened.inode != m.inode || !acl_free_of(fd) || !sync_full(fd) {return .Unsafe}
	s.db_meta = m
	return .None
}

@(private)
open_database :: proc(s: ^Session, path: string) -> Error {
	full: [1100]u8
	n := copy(full[:], path)
	copy(full[n:], "/keys.db")
	if sqlite3_open_v2(cstring(&full[0]), &s.db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil) != SQLITE_OK {
		if s.db != nil {_ = sqlite3_close(s.db)}
		s.db = nil
		return .Unavailable
	}
	// The name still refers to the file that was checked.
	m, found, ok := named_meta(s.dir, "keys.db")
	if !ok || !found || m.inode != s.db_meta.inode || m.device != s.db_meta.device {return .Unsafe}
	for q in ([?]cstring{"PRAGMA synchronous=FULL", "PRAGMA fullfsync=ON", "PRAGMA trusted_schema=OFF"}) {
		sql_run(s.db, q) or_return
	}
	return .None
}

// Create the database inside a directory that is completely empty.
@(private)
initialize :: proc(s: ^Session, path: string, instance: [ID_BYTES]u8) -> Error {
	fd, made, ok := create_private(s.dir, "keys.db")
	if !ok {
		if fd >= 0 {posix.close(posix.FD(fd))}
		return .Unavailable
	}
	synced := sync_full(fd) && posix.fsync(posix.FD(s.dir)) == .OK
	posix.close(posix.FD(fd))
	s.db_meta = made
	err: Error = .Unavailable
	if synced {err = open_database(s, path)}
	if err == .None {err = create_schema(s, instance)}
	if err != .None {
		if s.db != nil {
			_ = sql_run(s.db, "ROLLBACK")
			_ = sqlite3_close(s.db)
			s.db = nil
		}
		unlink_owned(s.dir, "keys.db", made)
		return err
	}
	_ = sqlite3_close(s.db)
	s.db = nil
	return .None
}

@(private)
create_schema :: proc(s: ^Session, instance: [ID_BYTES]u8) -> Error {
	sql_run(s.db, "BEGIN IMMEDIATE") or_return
	sql_run(s.db, "PRAGMA application_id=1313559371") or_return // APPLICATION_ID
	for q in SCHEMA {sql_run(s.db, q) or_return}
	inst := instance
	zero := pack(0)
	sql_write_one(s.db, "INSERT INTO meta VALUES (1, 1, ?1, ?2, 0, 0)", {inst[:], zero[:]}) or_return
	return sql_run(s.db, "COMMIT")
}

// Pin, lock and validate. pinned, when set, holds the identities a listener saw
// at launch. A non-nil first allows initialization of an empty directory.
@(private)
open_session :: proc(s: ^Session, path: string, pinned: ^Store, first: ^[ID_BYTES]u8) -> Error {
	s^ = {}
	s.dir = -1
	dir, meta, ok := open_private_dir(path)
	if !ok {return .Unsafe}
	s.dir, s.dir_meta = dir, meta
	if pinned != nil && (meta.inode != pinned.dir_inode || meta.device != pinned.dir_device) {return .Unsafe}
	if !lock_dir(s.dir) {return .Busy}
	if first != nil {
		entries, clean := dir_contents(s.dir)
		if !clean {return .Unsafe}
		if entries == 0 {initialize(s, path, first^) or_return}
	}
	check_files(s) or_return
	if pinned != nil && (s.db_meta.inode != pinned.db_inode || s.db_meta.device != pinned.db_device) {return .Unsafe}
	return open_database(s, path)
}

// Open one immediate transaction and load the validated instance facts.
@(private)
begin :: proc(s: ^Session) -> Error {
	sql_run(s.db, "BEGIN IMMEDIATE") or_return
	s.in_txn = true
	app := sql_scalar(s.db, "PRAGMA application_id") or_return
	tables := sql_scalar(s.db, "SELECT count(*) FROM sqlite_master WHERE type='table' AND name IN ('meta','grants')") or_return
	foreign_objects := sql_scalar(s.db, "SELECT count(*) FROM sqlite_master WHERE type IN ('trigger','view') OR (type='table' AND name NOT IN ('meta','grants'))") or_return
	records := sql_scalar(s.db, "SELECT count(*) FROM grants") or_return
	if app != APPLICATION_ID || tables != 2 || foreign_objects != 0 || records < 0 || records > sk.MAX_RECORDS {return .Corrupt}
	s.records = int(records)
	stmt := sql_prepare(s.db, "SELECT version, instance, highest, host, floor FROM meta WHERE singleton=1", nil) or_return
	defer _ = sqlite3_finalize(stmt)
	if sqlite3_step(stmt) != SQLITE_ROW {return .Corrupt}
	highest: [8]u8
	version, vok := column_number(stmt, 0)
	host, hok := column_number(stmt, 3)
	floor, fok := column_number(stmt, 4)
	if !vok || version != 1 || !hok || host > u64(max(sk.Host)) || !fok {return .Corrupt}
	if !column_exact(stmt, 1, s.instance[:]) || !column_exact(stmt, 2, highest[:]) {return .Corrupt}
	s.ledger = sk.Ledger{floor = floor, highest = unpack(highest), host = sk.Host(host)}
	return .None
}

@(private)
commit :: proc(s: ^Session, fail: bool = false) -> Error {
	highest := pack(s.ledger.highest)
	sql_write_one(
		s.db,
		"UPDATE meta SET highest=?1, host=?2, floor=?3 WHERE singleton=1",
		{highest[:], i64(s.ledger.host), i64(s.ledger.floor)},
	) or_return
	if fail {return .Uncertain}
	if sql_run(s.db, "COMMIT") != .None {return .Uncertain}
	s.in_txn = false
	return .None
}

// Fold one sample into the ledger floor.
@(private)
sample :: proc(s: ^Session, opts: Options, service: u64) -> (trusted: bool) {
	wall := opts.wall
	if wall == 0 {wall = wall_seconds()}
	s.ledger.floor, trusted = sk.observe(s.ledger.floor, wall, service)
	return
}

@(private)
wall_seconds :: proc() -> u64 {
	ns := time.to_unix_nanoseconds(time.now())
	return ns <= 0 ? 0 : u64(ns / 1_000_000_000)
}

@(private)
read_row :: proc(stmt: rawptr) -> (r: Row, ok: bool) {
	instance: [ID_BYTES]u8
	generation: [8]u8
	if !column_exact(stmt, 0, r.id[:]) || !column_exact(stmt, 1, r.digest[:]) {return}
	if !column_exact(stmt, 2, instance[:]) || !column_exact(stmt, 3, generation[:]) {return}
	bits := column_number(stmt, 4) or_return
	issued := column_number(stmt, 5) or_return
	expires := column_number(stmt, 6) or_return
	active := column_number(stmt, 7) or_return
	revoked := column_number(stmt, 8) or_return
	if bits == 0 || bits > 31 || active > 1 || revoked > 1 || expires <= issued {return}
	r.grant = sk.Grant {
		instance   = words(instance),
		generation = unpack(generation),
		scopes     = transmute(sk.Scopes)u8(bits),
		issued     = issued,
		expires    = expires,
		active     = active == 1,
		revoked    = revoked == 1,
	}
	if _, family := sk.scopes_host(r.grant.scopes); !family || r.grant.generation == 0 {return}
	return r, true
}

@(private)
load_row :: proc(s: ^Session, id: [ID_BYTES]u8) -> (row: Row, found: bool, err: Error) {
	key := id
	stmt := sql_prepare(s.db, SELECT_ROW, {key[:]}) or_return
	defer _ = sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE {return {}, false, .None}
	if rc != SQLITE_ROW {return {}, false, sql_status(rc)}
	ok: bool
	row, ok = read_row(stmt)
	if !ok {return {}, false, .Corrupt}
	return row, true, .None
}

// ---------------------------------------------------------------- operator

@(private)
hex_encode :: proc(out, src: []u8) {
	digits := "0123456789abcdef"
	for b, i in src {
		out[2 * i] = digits[b >> 4]
		out[2 * i + 1] = digits[b & 15]
	}
}

@(private)
digest_of :: proc(token: []u8) -> (out: [32]u8) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, token)
	sha2.final(&ctx, out[:])
	mem.zero_explicit(&ctx, size_of(ctx))
	return
}

@(private)
die_at :: proc(opts: Options, cut: Cut) {
	if opts.die == cut {posix._exit(87)}
}

@(private)
Sink :: struct {
	dir:  i32,
	name: [256]u8,
}

// A missing name inside another owner-only directory.
@(private)
open_sink :: proc(out: string, keys: Meta) -> (sink: Sink, ok: bool) {
	sink.dir = -1
	if !path_ok(out) {return}
	slash := len(out) - 1
	for slash > 0 && out[slash] != '/' {slash -= 1}
	if slash == 0 {return}
	dir, meta, dok := open_private_dir(out[:slash])
	if !dok {return}
	copy(sink.name[:255], out[slash + 1:])
	_, found, nok := named_meta(dir, cstring(&sink.name[0]))
	if (meta.inode == keys.inode && meta.device == keys.device) || found || !nok {
		posix.close(posix.FD(dir))
		return
	}
	sink.dir = dir
	return sink, true
}

// Write the token and LF once to a new 0600 file and flush file and directory.
@(private)
deliver :: proc(sink: ^Sink, line: []u8, opts: Options) -> (made: Meta, ok: bool) {
	name := cstring(&sink.name[0])
	fd, meta, created := create_private(sink.dir, name)
	if !created {
		if fd >= 0 {posix.close(posix.FD(fd))}
		return {}, false
	}
	defer posix.close(posix.FD(fd))
	length := len(line)
	if opts.fault == .Short_Write {length /= 2}
	good := private_file(meta, meta.device) && acl_free_of(fd) && write_bytes(fd, line[:length]) && length == len(line)
	good = good && sync_full(fd) && posix.fsync(posix.FD(sink.dir)) == .OK
	if good {
		named, found, nok := named_meta(sink.dir, name)
		good = nok && found && named.inode == meta.inode && private_file(named, meta.device)
	}
	if !good {
		unlink_owned(sink.dir, name, meta)
		return {}, false
	}
	return meta, true
}

// Issue one grant. The token is written only to out.
issue :: proc(dir: string, instance: [ID_BYTES]u8, generation: u64, scopes: sk.Scopes, ttl: u64, out: string, opts := Options{}) -> (id: [ID_BYTES]u8, err: Error) {
	if _, family := sk.scopes_host(scopes); !family || generation == 0 || ttl < sk.TTL_MIN || ttl > sk.TTL_MAX {
		return {}, .Refused
	}
	// The sink is checked before the store is created or changed.
	keys_fd, keys_meta, keys_ok := open_private_dir(dir)
	if !keys_ok {return {}, .Unsafe}
	posix.close(posix.FD(keys_fd))
	sink, sink_ok := open_sink(out, keys_meta)
	if !sink_ok {return {}, .Unsafe}
	defer posix.close(posix.FD(sink.dir))

	inst := instance
	s: Session
	defer close_session(&s)
	open_session(&s, dir, nil, &inst) or_return

	line: [DELIVERY_BYTES]u8
	secret: [32]u8
	defer mem.zero_explicit(&line, size_of(line))
	defer mem.zero_explicit(&secret, size_of(secret))

	begin(&s) or_return
	trusted := sample(&s, opts, 0)
	if s.instance != instance {return {}, .Refused}
	grant, issued := sk.issue(s.ledger, words(instance), generation, scopes, ttl)
	count := sql_scalar(s.db, "SELECT count(*) FROM grants") or_return
	if !trusted || !issued || count >= sk.MAX_RECORDS {
		commit(&s) or_return
		return {}, .Refused
	}
	if opts.fault == .Entropy {return {}, .Unavailable}
	crypto.rand_bytes(id[:])
	crypto.rand_bytes(secret[:])
	copy(line[:], "nk1_")
	hex_encode(line[4:TOKEN_BYTES], secret[:])
	line[TOKEN_BYTES] = '\n'
	digest := digest_of(line[:TOKEN_BYTES])
	generation_bytes := pack(generation)
	row_id := id
	die_at(opts, .Before_Pending)
	// A collision of ID or digest violates a constraint and is refused.
	sql_write_one(
		s.db,
		"INSERT INTO grants VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, 0, 0)",
		{row_id[:], digest[:], inst[:], generation_bytes[:], scope_bits(grant.scopes), i64(grant.issued), i64(grant.expires)},
	) or_return
	commit(&s, opts.fault == .Commit_Pending) or_return
	die_at(opts, .After_Pending)

	made, delivered := deliver(&sink, line[:], opts)
	if !delivered {return {}, .Unavailable}
	die_at(opts, .Before_Activate)

	// Recheck everything in a second transaction before the grant can admit.
	if err = check_files(&s); err != .None {
		unlink_owned(sink.dir, cstring(&sink.name[0]), made)
		return {}, err
	}
	begin(&s) or_return
	trusted = sample(&s, opts, 0)
	row, found := load_row(&s, id) or_return
	next, activated := sk.activate(s.ledger, row.grant)
	if !trusted || !found || !activated || !next.active {
		commit(&s) or_return
		unlink_owned(sink.dir, cstring(&sink.name[0]), made)
		return {}, .Refused
	}
	sql_write_one(s.db, "UPDATE grants SET active=1 WHERE id=?1", {row_id[:]}) or_return
	commit(&s, opts.fault == .Commit_Activate) or_return
	die_at(opts, .After_Activate)
	return id, .None
}

// Public facts of one grant. Never the digest or the sink path.
inspect :: proc(dir: string, id: [ID_BYTES]u8, opts := Options{}) -> (info: Info, err: Error) {
	s: Session
	defer close_session(&s)
	open_session(&s, dir, nil, nil) or_return
	begin(&s) or_return
	_ = sample(&s, opts, 0)
	row, found := load_row(&s, id) or_return
	commit(&s) or_return
	if !found {return {}, .Refused}
	return grant_info(row.grant, s.ledger.floor), .None
}

@(private)
grant_info :: proc(g: sk.Grant, floor: u64) -> (info: Info) {
	info = Info{instance = transmute([ID_BYTES]u8)g.instance, generation = g.generation, scopes = g.scopes, issued = g.issued, expires = g.expires}
	switch {
	case g.revoked:
		info.state = .Revoked
	case floor >= g.expires:
		info.state = .Expired
	case !g.active:
		info.state = .Pending
	case:
		info.state = .Active
	}
	return
}

// Terminal revocation. An untrusted clock never blocks it.
revoke :: proc(dir: string, id: [ID_BYTES]u8, opts := Options{}) -> Error {
	s: Session
	defer close_session(&s)
	open_session(&s, dir, nil, nil) or_return
	begin(&s) or_return
	_ = sample(&s, opts, 0)
	row, found := load_row(&s, id) or_return
	_, ok := sk.revoke(row.grant)
	if !found || !ok {
		commit(&s) or_return
		return .Refused
	}
	key := id
	die_at(opts, .Before_Revoke)
	sql_write_one(s.db, "UPDATE grants SET revoked=1 WHERE id=?1", {key[:]}) or_return
	commit(&s, opts.fault == .Commit_Revoke) or_return
	die_at(opts, .After_Revoke)
	return .None
}
