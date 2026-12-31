#+build darwin
package main

import "base:runtime"
import "core:c"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import tr "../../connectors/transport"
import relay "../../connectors/webhooky"
import sch "../../eventschedules"
import hook_policy "../../eventstore/policy"
import evs "../../eventsserve"
import hook "../../hookintake"
import sqlitefile "../../sqlitefile"

EES_RELAY_QUOTA :: 100_000

EES_RELAY_HELP :: "  Webhooky remote source operations: relay.stream (authenticated records) or\n" +
                  "  relay.verify (original signed HTTP frames, private registration required).\n" +
                  "  After a disconnect, upstream redelivery determines whether there is a gap.\n"

@(init)
@(private = "file")
ees_relay_register_stream :: proc "contextless" () {
	context = runtime.default_context()
	driver := ees_relay_driver()
	driver.open = ees_relay_stream_open
	ees_remote_register(.Relay_Stream, driver)
}

when ODIN_TEST {
	// Only the native loopback probe can supply test trust and routing.
	ees_relay_test_setup: ^tr.Test_Setup
}

@(private = "file")
ees_relay_stream_open :: proc(_: rawptr, host: ^Ees_Sources, reader: ^Ees_Reader, _: mem.Allocator) -> (rawptr, bool) {
	r := &reader.remote
	if _, valid := relay.credentials(r.descriptor.binding.endpoint, r.credentials[:r.secret_count]); !valid {
		return nil, false
	}
	options := Ees_Relay_Options{
		descriptor = r.descriptor,
		binding = reader.store.binding,
		base_fd = host.remote.base_fd,
		store = &reader.store,
	}
	// lifetime: the source owner joins exchanges and closes the session
	// before releasing the reader, store or test transport configuration.
	when ODIN_TEST {options.test = ees_relay_test_setup}
	return ees_relay_open(options, host.allocator)
}

// Used during strict v2 binding, including suppressed runs. Names are the
// resolved source names (defaults only when env is absent).
ees_relay_descriptor :: proc(doc: ^evs.Doc, node: int, d: evs.Remote_Descriptor) -> bool {
	if !ees_relay_descriptor_valid(d) || !evs.source_bool(doc, node, "network") do return false
	snake, has_snake := evs.member(doc, node, "fetch_uuid")
	camel, has_camel := evs.member(doc, node, "fetchUuid")
	if has_snake == has_camel do return false
	uuid := snake if has_snake else camel
	if doc.nodes[uuid].kind != .String || doc.nodes[uuid].text != d.fetch_uuid do return false
	plugin, has_plugin := evs.member(doc, node, "plugin")
	hook_node, has_hook := evs.member(doc, node, "hook")
	if has_plugin != has_hook do return false
	if has_plugin && (doc.nodes[plugin].kind != .String || doc.nodes[plugin].text != "webhooky" ||
	                  doc.nodes[hook_node].kind != .String || doc.nodes[hook_node].text != "relay") {
		return false
	}
	if env, present := evs.member(doc, node, "env"); present {
		if doc.nodes[env].kind != .Array || doc.nodes[env].count != len(relay.ENV_NAMES) do return false
		names: [len(relay.ENV_NAMES)]string
		i := 0
		for n := doc.nodes[env].first; n != 0; n = doc.nodes[n].sibling {
			if doc.nodes[n].kind != .String do return false
			names[i] = doc.nodes[n].text
			i += 1
		}
		if !relay.names_valid(names[:]) do return false
	}
	return d.binding.include_fetched == evs.source_bool(doc, node, "include_fetched")
}

@(private = "file")
ees_relay_descriptor_valid :: proc(d: evs.Remote_Descriptor) -> bool {
	if d.binding.adapter != .Webhooky || d.binding.id == "" || d.binding.account == "" ||
	   d.binding.channel != "" || len(d.channels) != 0 || !relay.uuid_valid(d.fetch_uuid) ||
	   !relay.names_valid(d.names) {
		return false
	}
	if _, ok := relay.origin_host(d.binding.endpoint); !ok do return false
	#partial switch d.operation {
	case .Relay_Stream:
		return d.scope == "" && d.frame_authority == "" && d.registration_sha256 == ""
	case .Relay_Verify:
		return hook_policy.valid_id(d.scope) && ees_relay_hex(d.registration_sha256) && relay.frame_authority_valid(d.frame_authority)
	case:
		return false
	}
}

@(private = "file")
ees_relay_name :: proc(s: string) -> bool {
	if s == "" || len(s) > 64 do return false
	for i in 0..<len(s) {
		ch := s[i]
		if !(ch >= 'a' && ch <= 'z' || ch >= 'A' && ch <= 'Z' || ch >= '0' && ch <= '9' || ch == '-' || ch == '_') {
			return false
		}
	}
	return true
}

@(private = "file")
ees_relay_hex :: proc(s: string) -> bool {
	if len(s) != 64 do return false
	for i in 0..<len(s) {
		if !(s[i] >= '0' && s[i] <= '9' || s[i] >= 'a' && s[i] <= 'f') do return false
	}
	return true
}

@(private)
Ees_Relay_State :: struct {
	a: mem.Allocator,
	options: Ees_Relay_Options,
	session: relay.Supervisor,
	registration: hook.Registration,
	reg_fd: i32,
	reg_info: posix.stat_t,
	reg_dir: i32,
	reg_dir_info: posix.stat_t,
	reg_path: [65]u8,
	db_path: [1024]u8,
	db_name: [71]u8,
	db_parent: posix.stat_t,
	db_leaf: sqlitefile.Leaf,
	// Worker-owned until its completion is collected. Only the exact accepted
	// observation may consume this evidence, on the serve owner thread.
	draft: relay.Evidence,
	draft_ticket: evs.Remote_Ticket,
	draft_digest: evs.Digest,
	recovered_promotion: bool,
	needs_reopen: bool,
	test: Ees_Relay_Test,
}

Ees_Relay_Transaction :: enum u8 { None, Prepare, Settled }

when !ODIN_TEST {
	Ees_Relay_Test :: struct {}
}

foreign import relay_lib "system:System"
foreign relay_lib {
	@(private = "file", link_name = "acl_get_fd_np")
	relay_acl_fd :: proc "c" (fd: i32, kind: i32) -> rawptr ---
	@(private = "file", link_name = "acl_get_link_np")
	relay_acl_link :: proc "c" (path: cstring, kind: i32) -> rawptr ---
	@(private = "file", link_name = "acl_free")
	relay_acl_free :: proc "c" (acl: rawptr) -> i32 ---
}

@(private = "file")
ees_relay_private_fd :: proc(fd: i32) -> bool {
	for {
		acl := relay_acl_fd(fd, 0x100)
		if acl != nil {
			_ = relay_acl_free(acl)
			return false
		}
		err := posix.errno()
		if err != .EINTR do return err == .ENOENT
	}
}

@(private = "file")
ees_relay_private_leaf :: proc(path: cstring) -> bool {
	for {
		acl := relay_acl_link(path, 0x100)
		if acl != nil {
			_ = relay_acl_free(acl)
			return false
		}
		err := posix.errno()
		if err != .EINTR do return err == .ENOENT && posix.access(path, {}) == .OK
	}
}

@(private = "file")
ees_relay_registration_current :: proc(s: ^Ees_Relay_State) -> bool {
	current: posix.stat_t
	return posix.fstatat(posix.FD(s.options.base_fd), "registrations", &current, {.SYMLINK_NOFOLLOW}) == .OK &&
	       ees_same_file(current, s.reg_dir_info) && sch.root_admitted(ees_meta(current)) &&
	       ees_relay_private_fd(s.reg_dir) && ees_relay_private_fd(s.reg_fd) &&
	       ees_file_stable(s.reg_dir, cstring(&s.reg_path[0]), s.reg_fd, s.reg_info)
}

@(private = "file")
ees_relay_registration_open :: proc(s: ^Ees_Relay_State) -> bool {
	opt := s.options
	dir, status := ees_source_open_path(opt.base_fd, "registrations", true)
	if status != .Ok do return false
	s.reg_dir = dir
	if posix.fstat(posix.FD(dir), &s.reg_dir_info) != .OK do return false
	hex := evs.digest_text(ees_relay_registration_id(opt.instance, opt.descriptor))
	copy(s.reg_path[:64], hex[:])
	leaf := string(s.reg_path[:64])
	fd, found := ees_source_open_path(dir, leaf, false)
	if found != .Ok do return false
	s.reg_fd = fd
	if posix.fstat(posix.FD(fd), &s.reg_info) != .OK || s.reg_info.st_size <= 0 ||
	   s.reg_info.st_size > hook.MAX_REGISTRATION_BYTES || !ees_relay_registration_current(s) {
		return false
	}
	raw: [hook.MAX_REGISTRATION_BYTES]u8
	defer mem.zero_explicit(&raw[0], len(raw))
	n := int(s.reg_info.st_size)
	got := 0
	for got < n {
		r := posix.read(posix.FD(fd), &raw[got], c.size_t(n-got))
		if r < 0 && posix.errno() == .EINTR do continue
		if r <= 0 do return false
		got += int(r)
	}
	if !ees_file_eof(fd) || !ees_relay_registration_current(s) do return false
	hash := evs.digest_text(evs.digest_bytes(raw[:n]))
	if string(hash[:]) != opt.descriptor.registration_sha256 do return false
	err: hook.Error
	s.registration, err = hook.decode_registration(raw[:n],
		{opt.instance, opt.descriptor.binding.id, opt.descriptor.scope}, s.session.client.allocator)
	return err == .None
}

// Call after non-suppressed source admission has pinned BASE and the source
// lock, before recovery or any exchange. The driver table alone cannot admit.
ees_relay_open :: proc(opt: Ees_Relay_Options, a: mem.Allocator) -> (rawptr, bool) {
	when !ODIN_TEST {
		if opt.test != nil || opt.test_deadline != nil || opt.test_seconds != nil do return nil, false
	} else {
		if opt.test_seconds != nil {
			if opt.test == nil || len(opt.test.grants) != 1 || opt.test.roots == nil ||
			   opt.descriptor.operation != .Relay_Verify {
				return nil, false
			}
			grant := opt.test.grants[0]
			if grant.host != "relay.test" || grant.address != ([4]u8{127, 0, 0, 1}) ||
			   grant.port == 0 || grant.plain || opt.descriptor.binding.endpoint != "https://relay.test" {
				return nil, false
			}
		}
	}
	if !ees_relay_descriptor_valid(opt.descriptor) || opt.store == nil ||
	   opt.store.lock < 0 || opt.binding != opt.store.binding || !ees_checkpoint_current(opt.store) {
		return nil, false
	}
	s, err := new(Ees_Relay_State, a)
	if err != nil do return nil, false
	s.a, s.options, s.reg_fd, s.reg_dir = a, opt, -1, -1
	ok := false
	defer if !ok {_ = ees_relay_close(s)}
	test: ^tr.Test_Setup
	when ODIN_TEST {test = opt.test}
	if !relay.supervisor_open(&s.session, opt.descriptor.binding.endpoint, opt.descriptor.fetch_uuid, test, a) {
		return nil, false
	}
	when ODIN_TEST {
		s.session.test_deadline = opt.test_deadline
		s.session.test_seconds = opt.test_seconds
	}
	if opt.descriptor.operation == .Relay_Verify {
		base: posix.stat_t
		if !hook_policy.valid_id(opt.instance) || opt.base_fd < 0 ||
		   posix.fstat(posix.FD(opt.base_fd), &base) != .OK || !sch.root_admitted(ees_meta(base)) ||
		   !ees_relay_private_fd(opt.base_fd) || !ees_relay_registration_open(s) || !ees_relay_db_init(s) {
			return nil, false
		}
	}
	ok = true
	return s, true
}

@(private = "file")
ees_relay_close :: proc(state: rawptr) -> bool {
	if state == nil do return true
	s := (^Ees_Relay_State)(state)
	relay.supervisor_close(&s.session)
	hook.registration_wipe(&s.registration)
	reg_ok := s.reg_fd < 0 || posix.close(posix.FD(s.reg_fd)) == .OK
	dir_ok := s.reg_dir < 0 || posix.close(posix.FD(s.reg_dir)) == .OK
	free(s, s.a)
	return reg_ok && dir_ok
}

@(private = "file")
ees_relay_current :: proc(state: rawptr) -> bool {
	if state == nil do return false
	s := (^Ees_Relay_State)(state)
	return !s.needs_reopen && ees_checkpoint_current(s.options.store) &&
	       (s.options.descriptor.operation == .Relay_Stream ||
	        (ees_relay_registration_current(s) && ees_relay_db_current(s)))
}

@(private = "file")
ees_relay_request_matches :: proc(s: ^Ees_Relay_State, request: evs.Remote_Request) -> bool {
	d := s.options.descriptor
	return request.ticket.binding == s.options.binding && request.descriptor.operation == d.operation &&
	       request.descriptor.binding == d.binding && request.descriptor.frame_authority == d.frame_authority &&
	       request.descriptor.fetch_uuid == d.fetch_uuid && request.descriptor.scope == d.scope &&
	       request.descriptor.registration_sha256 == d.registration_sha256
}

@(private = "file")
ees_relay_exchange :: proc(_: rawptr, request: evs.Remote_Request) -> evs.Remote_Observation {
	if request.state == nil do return {ticket = request.ticket, result = .Denied}
	s := (^Ees_Relay_State)(request.state)
	d := s.options.descriptor
	if s.needs_reopen || s.draft.key.len != 0 || !ees_relay_request_matches(s, request) {
		return {ticket = request.ticket, result = .Denied}
	}
	out := relay.supervisor_exchange(&s.session, request, &s.registration, &s.draft)
	if d.operation == .Relay_Verify && out.result == .Page {
		// Copy scalars only. No worker/request allocator is borrowed by state.
		s.draft_ticket = request.ticket
		s.draft_ticket.predecessor.token = ""
		s.draft_digest = evs.digest_fields({request.ticket.predecessor.token, out.token, out.events[0].envelope})
	} else {
		s.draft = {}
	}
	return out
}

ees_relay_notice :: proc(state: rawptr) -> string {
	if state == nil do return ""
	s := (^Ees_Relay_State)(state)
	switch relay.supervisor_notice(&s.session) {
	case .None: return ""
	case .Disconnected: return "noko: events serve: relay disconnected; an upstream delivery gap is possible\n"
	case .Clean_Close: return "noko: events serve: relay closed; an upstream delivery gap is possible\n"
	case .Deadline: return "noko: events serve: relay run deadline reached; an upstream delivery gap is possible\n"
	case .Policy: return "noko: events serve: relay admission refused\n"
	case .Unsafe_Output: return "noko: events serve: relay output refused\n"
	}
	return ""
}

// Compose these entries into the shared driver table. See ees_relay_open
// and ees_relay_prepare for the two owner-side typed handoffs.
ees_relay_driver :: proc() -> Ees_Remote_Driver {
	return {current = ees_relay_current, recover = ees_relay_recover, exchange = ees_relay_exchange,
		settled = ees_relay_settled, close = ees_relay_close, notice = ees_relay_notice}
}

foreign import relay_sql "../../../vendor/hako/.raven/libhako_sqlite.a"
foreign relay_sql {
	@(private = "file", link_name = "sqlite3_open_v2")
	relay_sql_open :: proc "c" (path: cstring, db: ^rawptr, flags: i32, vfs: cstring) -> i32 ---
	@(private, link_name = "sqlite3_close")
	relay_sql_close :: proc "c" (db: rawptr) -> i32 ---
	@(private = "file", link_name = "sqlite3_prepare_v2")
	relay_sql_prepare :: proc "c" (db: rawptr, sql: cstring, n: i32, stmt: ^rawptr, tail: ^cstring) -> i32 ---
	@(private = "file", link_name = "sqlite3_finalize")
	relay_sql_finalize :: proc "c" (stmt: rawptr) -> i32 ---
	@(private = "file", link_name = "sqlite3_step")
	relay_sql_step :: proc "c" (stmt: rawptr) -> i32 ---
	@(private = "file", link_name = "sqlite3_bind_int64")
	relay_sql_bind_int :: proc "c" (stmt: rawptr, i: i32, value: i64) -> i32 ---
	@(private = "file", link_name = "sqlite3_bind_text")
	relay_sql_bind_text :: proc "c" (stmt: rawptr, i: i32, value: rawptr, n: i32, destructor: rawptr) -> i32 ---
	@(private = "file", link_name = "sqlite3_column_type")
	relay_sql_type :: proc "c" (stmt: rawptr, i: i32) -> i32 ---
	@(private = "file", link_name = "sqlite3_column_text")
	relay_sql_text :: proc "c" (stmt: rawptr, i: i32) -> rawptr ---
	@(private = "file", link_name = "sqlite3_column_bytes")
	relay_sql_size :: proc "c" (stmt: rawptr, i: i32) -> i32 ---
	@(private = "file", link_name = "sqlite3_column_int64")
	relay_sql_int :: proc "c" (stmt: rawptr, i: i32) -> i64 ---
	@(private = "file", link_name = "sqlite3_limit")
	relay_sql_limit :: proc "c" (db: rawptr, category, limit: i32) -> i32 ---
	@(private = "file", link_name = "sqlite3_get_autocommit")
	relay_sql_autocommit :: proc "c" (db: rawptr) -> i32 ---
}

@(private = "file")
RELAY_SQL_ROW :: 100
@(private = "file")
RELAY_SQL_DONE :: 101

@(private = "file")
Relay_SQL_Value :: union {string, i64}

@(private = "file")
relay_prepare_sql :: proc(db: rawptr, sql: cstring, values: []Relay_SQL_Value) -> (rawptr, i32) {
	stmt: rawptr
	rc := relay_sql_prepare(db, sql, -1, &stmt, nil)
	if rc != 0 do return nil, rc
	empty: u8
	for value, ordinal in values {
		i := i32(ordinal+1)
		switch v in value {
		case i64:
			rc = relay_sql_bind_int(stmt, i, v)
		case string:
			data := rawptr(raw_data(v)) if len(v) != 0 else rawptr(&empty)
			rc = relay_sql_bind_text(stmt, i, data, i32(len(v)), rawptr(uintptr(max(uint))))
		case:
			rc = 21 // SQLITE_MISUSE
		}
		if rc != 0 {
			_ = relay_sql_finalize(stmt)
			return nil, rc
		}
	}
	return stmt, 0
}

@(private)
relay_exec :: proc(db: rawptr, sql: cstring, values: ..Relay_SQL_Value) -> i32 {
	stmt, rc := relay_prepare_sql(db, sql, values)
	if rc != 0 do return rc
	step := relay_sql_step(stmt)
	finish := relay_sql_finalize(stmt)
	if step != RELAY_SQL_DONE do return step
	return finish
}

// Borrows the statement until the next step/finalize, including for "".
@(private = "file")
relay_text :: proc(stmt: rawptr, i: i32, limit: int) -> (string, bool) {
	if relay_sql_type(stmt, i) != 3 do return "", false
	data := relay_sql_text(stmt, i)
	size := relay_sql_size(stmt, i)
	if data == nil || size < 0 || size > i32(limit) do return "", false
	return string(mem.byte_slice(data, int(size))), true
}

@(private = "file")
relay_expect :: proc(db: rawptr, sql: cstring, want: string) -> bool {
	stmt, rc := relay_prepare_sql(db, sql, {})
	if rc != 0 do return false
	ok := false
	if relay_sql_step(stmt) == RELAY_SQL_ROW {
		text, text_ok := relay_text(stmt, 0, 64)
		ok = text_ok && text == want && relay_sql_step(stmt) == RELAY_SQL_DONE
	}
	return relay_sql_finalize(stmt) == 0 && ok
}

// SQLite returns INTEGER for numeric pragmas and aggregates.
@(private)
relay_expect_int :: proc(db: rawptr, sql: cstring, want: i64) -> bool {
	stmt, rc := relay_prepare_sql(db, sql, {})
	if rc != 0 do return false
	ok := relay_sql_step(stmt) == RELAY_SQL_ROW && relay_sql_type(stmt, 0) == 1 &&
	      relay_sql_int(stmt, 0) == want && relay_sql_step(stmt) == RELAY_SQL_DONE
	return relay_sql_finalize(stmt) == 0 && ok
}

@(private = "file")
ees_relay_db_current :: proc(s: ^Ees_Relay_State) -> bool {
	store := s.options.store
	path: [CATALOG_PATH_BUF]u8
	parent, ok := catalog_run_fd_path(store.dir, &path)
	full := string(cstring(&s.db_path[0]))
	name := string(cstring(&s.db_name[0]))
	if !ok || len(full) != len(parent)+1+len(name) || full[:len(parent)] != parent ||
	   !ees_relay_private_fd(store.dir) {
		return false
	}
	parent_info: posix.stat_t
	if posix.fstat(posix.FD(store.dir), &parent_info) != .OK || !ees_same_file(s.db_parent, parent_info) ||
	   !sch.root_admitted(ees_meta(parent_info)) {
		return false
	}
	leaf, status := sqlitefile.admit(posix.FD(store.dir), cstring(&s.db_name[0]), false)
	if status != .Admitted || leaf != s.db_leaf || !ees_relay_private_leaf(cstring(&s.db_path[0])) do return false
	for suffix in ([?]string{"-wal", "-shm", "-journal"}) {
		side_name: [80]u8
		n := copy(side_name[:], name)
		copy(side_name[n:], suffix)
		st: posix.stat_t
		if posix.fstatat(posix.FD(store.dir), cstring(&side_name[0]), &st, {.SYMLINK_NOFOLLOW}) == .OK {
			if suffix != "-journal" || !sqlitefile.private_file(st) do return false
			side_path: [1024]u8
			copy(side_path[:], full)
			copy(side_path[len(full):], suffix)
			if !ees_relay_private_leaf(cstring(&side_path[0])) do return false
		} else if posix.errno() != .ENOENT {
			return false
		}
	}
	return true
}

@(private = "file")
ees_relay_non_wal :: proc(s: ^Ees_Relay_State, empty_allowed: bool) -> bool {
	fd := posix.openat(posix.FD(s.options.store.dir), cstring(&s.db_name[0]), EES_SOURCE_FLAGS, {})
	if fd < 0 do return false
	st: posix.stat_t
	valid := false
	if posix.fstat(fd, &st) == .OK && sqlitefile.private_file(st) &&
	   s.db_leaf == (sqlitefile.Leaf{u64(st.st_dev), u64(st.st_ino)}) {
		if st.st_size == 0 {
			valid = empty_allowed
		} else if st.st_size >= 100 {
			header: [20]u8
			n := 0
			for n < len(header) {
				got := posix.read(fd, &header[n], c.size_t(len(header)-n))
				if got < 0 && posix.errno() == .EINTR do continue
				if got <= 0 do break
				n += int(got)
			}
			valid = n == len(header) && string(header[:16]) == "SQLite format 3\x00" &&
			        header[18] == 1 && header[19] == 1
		}
	}
	return posix.close(fd) == .OK && valid
}

@(private)
ees_relay_db_open :: proc(s: ^Ees_Relay_State, initializing := false) -> rawptr {
	if !ees_relay_current(s) || !ees_relay_non_wal(s, initializing) do return nil
	db: rawptr
	rc := relay_sql_open(cstring(&s.db_path[0]), &db, 0x01000002, nil) // READWRITE | NOFOLLOW
	ok := false
	defer if !ok && db != nil {_ = relay_sql_close(db)}
	if rc != 0 || !ees_relay_db_current(s) do return nil
	_ = relay_sql_limit(db, 0, 2*evs.MAX_ENVELOPE_BYTES) // SQLITE_LIMIT_LENGTH
	for sql in ([?]cstring{"PRAGMA trusted_schema=OFF", "PRAGMA foreign_keys=ON",
	                       "PRAGMA synchronous=FULL", "PRAGMA fullfsync=ON"}) {
		if relay_exec(db, sql) != 0 do return nil
	}
	if !relay_expect(db, "PRAGMA journal_mode", "delete") ||
	   !relay_expect_int(db, "PRAGMA synchronous", 2) ||
	   !relay_expect_int(db, "PRAGMA fullfsync", 1) ||
	   !relay_expect_int(db, "PRAGMA foreign_keys", 1) ||
	   !relay_expect_int(db, "PRAGMA trusted_schema", 0) {
		return nil
	}
	ok = true
	return db
}

@(private = "file")
EES_RELAY_SCHEMA := [?]cstring{
	"CREATE TABLE authority(binding TEXT PRIMARY KEY CHECK(length(binding)=64)) WITHOUT ROWID, STRICT",
	"CREATE TABLE replay(key TEXT PRIMARY KEY CHECK(length(key) BETWEEN 1 AND 64), signed TEXT NOT NULL CHECK(length(signed)=64), canonical TEXT NOT NULL CHECK(length(canonical)=64), expires INTEGER NOT NULL CHECK(expires>0)) WITHOUT ROWID, STRICT",
	"CREATE INDEX replay_expiry ON replay(expires)",
	"CREATE TABLE pending(slot INTEGER PRIMARY KEY CHECK(slot=1), key TEXT NOT NULL REFERENCES replay(key), batch INTEGER NOT NULL CHECK(batch>=0 AND batch<9223372036854775807), prior TEXT NOT NULL, token TEXT NOT NULL CHECK(length(token) BETWEEN 1 AND 4096), wire TEXT NOT NULL, checksum TEXT NOT NULL CHECK(length(checksum)=64)) STRICT",
}

// SQLite schema text comes from the four fixed CREATE statements below.
// Reject altered triggers, views, table constraints or replay indexes.
@(private = "file")
ees_relay_schema_current :: proc(db: rawptr) -> bool {
	stmt, rc := relay_prepare_sql(db, "SELECT sql FROM sqlite_schema ORDER BY name", {})
	if rc != 0 do return false
	order := [?]int{0, 3, 1, 2} // authority, pending, replay, replay_expiry
	ok := true
	for i in order {
		if relay_sql_step(stmt) != RELAY_SQL_ROW {
			ok = false
			break
		}
		sql, valid := relay_text(stmt, 0, 2048)
		if !valid || sql != string(EES_RELAY_SCHEMA[i]) {
			ok = false
			break
		}
	}
	if ok do ok = relay_sql_step(stmt) == RELAY_SQL_DONE
	return relay_sql_finalize(stmt) == 0 && ok
}

@(private = "file")
ees_relay_db_binding :: proc(s: ^Ees_Relay_State) -> [64]u8 {
	reg := s.options.descriptor.registration_sha256
	binding := evs.digest_text(s.options.binding)
	return evs.digest_text(evs.digest_fields({"noko.webhooky.replay.v1", string(binding[:]), reg}))
}

@(private = "file")
ees_relay_db_init :: proc(s: ^Ees_Relay_State) -> bool {
	store := s.options.store
	parent_path: [CATALOG_PATH_BUF]u8
	parent, ok := catalog_run_fd_path(store.dir, &parent_path)
	key := string(cstring(&store.key[0]))
	if !ok || !ees_relay_hex(key) || len(parent)+1+len(key)+len(".relay-journal") >= len(s.db_path) ||
	   posix.fstat(posix.FD(store.dir), &s.db_parent) != .OK || !sch.root_admitted(ees_meta(s.db_parent)) ||
	   !ees_relay_private_fd(store.dir) {
		return false
	}
	n := copy(s.db_name[:], key)
	copy(s.db_name[n:], ".relay")
	n = copy(s.db_path[:], parent)
	s.db_path[n] = '/'
	copy(s.db_path[n+1:], s.db_name[:])
	name := cstring(&s.db_name[0])
	id, status := sqlitefile.admit(posix.FD(store.dir), name, false)
	fresh := status == .Absent
	if fresh && !s.options.existing_position {
		id, status = sqlitefile.admit(posix.FD(store.dir), name, true)
	}
	if status != .Admitted do return false
	s.db_leaf = id
	db := ees_relay_db_open(s, fresh)
	if db == nil do return false
	binding := ees_relay_db_binding(s)
	if fresh {
		ok = relay_exec(db, "BEGIN IMMEDIATE") == 0
		for sql in EES_RELAY_SCHEMA {
			if ok do ok = relay_exec(db, sql) == 0
		}
		if ok do ok = relay_exec(db, "INSERT INTO authority(binding) VALUES(?)", string(binding[:])) == 0
		if ok do ok = relay_db_authorized(s, db) && relay_exec(db, "COMMIT") == 0
		if !ok && relay_sql_autocommit(db) == 0 {_ = relay_exec(db, "ROLLBACK")}
	} else {
		ok = relay_db_authorized(s, db)
	}
	return relay_sql_close(db) == 0 && ok && ees_relay_db_current(s) && (!fresh || rd_sync(store.dir))
}

@(private = "file")
Ees_Relay_Pending :: struct {
	prior: evs.Remote_Position,
	token, wire: string,
	checksum: evs.Digest,
	key: hook.Replay_Key,
}

@(private = "file")
ees_relay_pending_free :: proc(p: ^Ees_Relay_Pending, a: mem.Allocator) {
	delete(p.prior.token, a)
	delete(p.token, a)
	delete(p.wire, a)
	p^ = {}
}

@(private = "file")
ees_relay_pending_hash :: proc(s: ^Ees_Relay_State, batch: i64, prior, token, wire, key, signed, canonical: string) -> evs.Digest {
	binding := ees_relay_db_binding(s)
	batch_bytes := evs.u64be(u64(batch))
	return evs.digest_fields({"noko.webhooky.pending.v1", string(binding[:]), string(batch_bytes[:]),
		prior, token, wire, key, signed, canonical})
}

@(private = "file")
ees_relay_read_pending :: proc(s: ^Ees_Relay_State, db: rawptr, a: mem.Allocator) ->
	(pending: Ees_Relay_Pending, found, ok: bool) {
	stmt, rc := relay_prepare_sql(db, "SELECT p.batch,p.prior,p.token,p.wire,p.checksum,p.key,r.signed,r.canonical FROM pending p LEFT JOIN replay r ON p.key=r.key", {})
	if rc != 0 do return
	p: Ees_Relay_Pending
	published := false
	defer if !published {ees_relay_pending_free(&p, a)}
	step := relay_sql_step(stmt)
	row_valid := false
	if step == RELAY_SQL_ROW && relay_sql_type(stmt, 0) == 1 {
		batch := relay_sql_int(stmt, 0)
		prior, prior_ok := relay_text(stmt, 1, evs.MAX_SOURCE_TOKEN)
		token, token_ok := relay_text(stmt, 2, evs.MAX_SOURCE_TOKEN)
		wire, wire_ok := relay_text(stmt, 3, evs.MAX_ENVELOPE_BYTES)
		sum, sum_ok := relay_text(stmt, 4, 64)
		key, key_ok := relay_text(stmt, 5, 64)
		signed, signed_ok := relay_text(stmt, 6, 64)
		canonical, canonical_ok := relay_text(stmt, 7, 64)
		if batch >= 0 && batch < max(i64) && prior_ok && (batch == 0) == (prior == "") &&
		   strings.index_byte(prior, 0) < 0 && token_ok && token != "" && strings.index_byte(token, 0) < 0 &&
		   wire_ok && wire != "" && sum_ok && key_ok && ees_relay_name(key) &&
		   signed_ok && ees_relay_hex(signed) && canonical_ok && ees_relay_hex(canonical) {
			digest := ees_relay_pending_hash(s, batch, prior, token, wire, key, signed, canonical)
			hex := evs.digest_text(digest)
			if sum == string(hex[:]) {
				p.prior.batch = batch
				p.checksum = digest
				p.key.len = u8(len(key))
				copy(p.key.buf[:], key)
				prior_err, token_err, wire_err: mem.Allocator_Error
				p.prior.token, prior_err = strings.clone(prior, a)
				p.token, token_err = strings.clone(token, a)
				p.wire, wire_err = strings.clone(wire, a)
				row_valid = prior_err == nil && token_err == nil && wire_err == nil && relay_sql_step(stmt) == RELAY_SQL_DONE
			}
		}
	}
	if relay_sql_finalize(stmt) != 0 do return
	if step == RELAY_SQL_DONE do return {}, false, true
	if !row_valid do return
	doc, valid := evs.parse(transmute([]u8)p.wire, a)
	if !valid do return
	defer evs.destroy(&doc)
	e, envelope_valid := evs.envelope_full(&doc)
	if !envelope_valid || e.source_id != s.options.descriptor.binding.id || e.event_id != p.token do return
	published = true
	return p, true, true
}

@(private = "file")
relay_db_authorized :: proc(s: ^Ees_Relay_State, db: rawptr) -> bool {
	binding := ees_relay_db_binding(s)
	return ees_relay_schema_current(db) && relay_expect(db, "SELECT binding FROM authority", string(binding[:]))
}

@(private = "file")
ees_relay_recover :: proc(state: rawptr, request: evs.Remote_Request) -> evs.Remote_Observation {
	return ees_relay_recover_at(state, request, true)
}

@(private)
ees_relay_recover_at :: proc(state: rawptr, request: evs.Remote_Request, allow_pending: bool) -> (out: evs.Remote_Observation) {
	out.ticket = request.ticket
	out.result = .Invalid
	if state == nil do return
	s := (^Ees_Relay_State)(state)
	if s.needs_reopen {
		out.result = .Unknown
		return
	}
	s.recovered_promotion = false
	if !ees_relay_current(state) || relay.request_cancelled(request) || !ees_relay_request_matches(s, request) do return
	if s.options.descriptor.operation == .Relay_Stream {
		out.result = .Idle
		return
	}
	db := ees_relay_db_open(s)
	if db == nil {
		s.needs_reopen = true
		out.result = .Unknown
		return
	}
	pending: Ees_Relay_Pending
	found, ok: bool
	if relay_db_authorized(s, db) {pending, found, ok = ees_relay_read_pending(s, db, request.allocator)}
	closed := relay_sql_close(db) == 0
	published := false
	defer if !published {ees_relay_pending_free(&pending, request.allocator)}
	if !closed {
		s.needs_reopen = true
		out.result = .Unknown
		return
	}
	if !ok || !ees_relay_current(s) || relay.request_cancelled(request) do return
	if !found {
		out.result = .Idle
		return
	}
	if !allow_pending do return
	if request.ticket.predecessor == (evs.Remote_Position{pending.prior.batch+1, pending.token}) {
		// Crash after cursor publication. The owner still has to prove the
		// exact settled witness before calling settled with this position.
		out.result = .Idle
		s.recovered_promotion = true
		return
	}
	if request.ticket.predecessor != pending.prior do return
	items, err := make([]evs.Remote_Event, 1, request.allocator)
	if err != nil {
		out.result = .Transient
		return
	}
	items[0].envelope = pending.wire
	out.result, out.token, out.events = .Page, pending.token, items
	pending.wire, pending.token = "", ""
	ees_relay_pending_free(&pending, request.allocator)
	published = true
	s.draft = {}
	return
}

// Check immediately after recover returned Idle. The owner's already
// published position exactly matches the retained handoff in this case.
ees_relay_recovered_promotion :: proc(state: rawptr) -> bool {
	return state != nil && (^Ees_Relay_State)(state).recovered_promotion
}

Ees_Relay_Prepare :: enum u8 { None, Publish, Duplicate, Hold, Denied, Unknown }

@(private = "file")
relay_replay_find :: proc(s: ^Ees_Relay_State, db: rawptr, key, signed, canonical: string) -> (rc: i32, found, same: bool) {
	stmt, err := relay_prepare_sql(db, "SELECT signed,canonical FROM replay WHERE key=?", {key})
	if err != 0 do return err, false, false
	step := relay_sql_step(stmt)
	if step == RELAY_SQL_ROW {
		x, xok := relay_text(stmt, 0, 64)
		y, yok := relay_text(stmt, 1, 64)
		compared_canonical := canonical
		when ODIN_TEST {
			fault := &s.test.canonical
			if xok && yok && x == signed && y == canonical && fault.hits == 0 && fault.key == s.draft.key {
				copy(fault.retained_signed[:], x)
				copy(fault.retained_canonical[:], y)
				copy(fault.offered_signed[:], signed)
				copy(fault.offered_canonical[:], canonical)
				fault.hits += 1
				compared_canonical = "" // cannot equal the validated retained digest
			}
		}
		same = xok && yok && x == signed && y == compared_canonical
		found = true
		step = relay_sql_step(stmt)
	}
	finish := relay_sql_finalize(stmt)
	return finish if step == RELAY_SQL_DONE else step, found, same
}

@(private = "file")
relay_replay_room :: proc(db: rawptr) -> (i32, bool) {
	stmt, rc := relay_prepare_sql(db, "SELECT count(*) FROM replay", {})
	if rc != 0 do return rc, false
	step := relay_sql_step(stmt)
	room := false
	if step == RELAY_SQL_ROW {
		used := relay_sql_int(stmt, 0)
		room = relay_sql_type(stmt, 0) == 1 && used >= 0 && used < EES_RELAY_QUOTA
		step = relay_sql_step(stmt)
	}
	finish := relay_sql_finalize(stmt)
	return finish if step == RELAY_SQL_DONE else step, room
}

@(private = "file")
relay_storage_result :: proc(rc: i32) -> Ees_Relay_Prepare {
	switch rc & 255 {
	case 5, 6, 7, 13: return .Hold // BUSY, LOCKED, NOMEM, FULL
	case 11, 19, 21, 26: return .Denied // CORRUPT, CONSTRAINT, MISUSE, NOTADB
	case: return .Unknown
	}
}

@(private = "file")
ees_relay_prepare_tx :: proc(s: ^Ees_Relay_State, db: rawptr, request: evs.Remote_Request,
                              observation: evs.Remote_Observation, inserted: ^bool) -> Ees_Relay_Prepare {
	if !relay_db_authorized(s, db) do return .Denied
	prior := request.ticket.predecessor
	key := hook.replay_key_view(&s.draft.key)
	signed := evs.digest_text(s.draft.signed)
	canonical := evs.digest_text(s.draft.canonical)
	wire := observation.events[0].envelope
	sum := ees_relay_pending_hash(s, prior.batch, prior.token, observation.token, wire,
		key, string(signed[:]), string(canonical[:]))
	existing, found, valid := ees_relay_read_pending(s, db, request.allocator)
	defer ees_relay_pending_free(&existing, request.allocator)
	if !valid do return .Denied
	if found {
		return .Publish if existing.checksum == sum && existing.prior == prior &&
		                   existing.token == observation.token && existing.wire == wire else .Denied
	}
	now := relay.supervisor_seconds(&s.session)
	when ODIN_TEST {
		s.test.prepare_clock_reads += 1
		s.test.prepare_seconds = now
	}
	if now <= 0 || now > max(i64)-relay.REPLAY_SECONDS ||
	   hook.recheck(&hook.Record{stamp = s.draft.stamp}, {now, true}, relay.SKEW, relay.request_cancelled(request)) != .None {
		return .Denied
	}
	rc := relay_exec(db, "DELETE FROM replay WHERE expires < ?", now)
	if rc != 0 do return relay_storage_result(rc)
	find_rc, seen, same := relay_replay_find(s, db, key, string(signed[:]), string(canonical[:]))
	if find_rc != 0 do return relay_storage_result(find_rc)
	// Roll back pruning if this was an old delivery or a collision.
	if seen do return .Duplicate if same else .Denied
	room_rc, room := relay_replay_room(db)
	if room_rc != 0 do return relay_storage_result(room_rc)
	if !room do return .Hold

	rc = relay_exec(db, "INSERT INTO replay VALUES(?,?,?,?)", key, string(signed[:]), string(canonical[:]), now+relay.REPLAY_SECONDS)
	if rc != 0 do return relay_storage_result(rc)
	digest := evs.digest_text(sum)
	rc = relay_exec(db, "INSERT INTO pending VALUES(1,?,?,?,?,?,?)", key, prior.batch, prior.token, observation.token, wire, string(digest[:]))
	if rc != 0 do return relay_storage_result(rc)
	inserted^ = true
	return .Publish
}

// Call after exact ticket/epoch/current-admission and candidate checks, before
// writing a fresh source checkpoint. Only .Publish permits publication.
// .Duplicate consumes a replay without publication. .Hold keeps this exact
// observation and ticket. .Unknown requires recover before another exchange.
ees_relay_prepare :: proc(state: rawptr, request: evs.Remote_Request, observation: evs.Remote_Observation) -> Ees_Relay_Prepare {
	if state == nil do return .Denied
	s := (^Ees_Relay_State)(state)
	when ODIN_TEST {s.test.prepare_calls += 1}
	if !ees_relay_current(state) || relay.request_cancelled(request) ||
	   !ees_relay_request_matches(s, request) ||
	   request.ticket != observation.ticket || observation.result != .Page || len(observation.events) != 1 {
		return .Denied
	}
	if request.ticket.generation == 0 ||
	   request.ticket.attempt == 0 || observation.events[0].route != {} ||
	   observation.token == "" || len(observation.token) > evs.MAX_SOURCE_TOKEN ||
	   observation.events[0].envelope == "" || len(observation.events[0].envelope) > evs.MAX_ENVELOPE_BYTES ||
	   !ees_checkpoint_current(s.options.store) {
		return .Denied
	}
	if s.options.descriptor.operation == .Relay_Stream do return .Publish
	ticket := request.ticket
	ticket.predecessor.token = ""
	prior := request.ticket.predecessor
	if s.draft.key.len == 0 || ticket != s.draft_ticket ||
	   prior.batch < 0 || prior.batch == max(i64) || (prior.batch == 0) != (prior.token == "") ||
	   evs.digest_fields({prior.token, observation.token, observation.events[0].envelope}) != s.draft_digest {
		return .Denied
	}
	db := ees_relay_db_open(s)
	if db == nil {
		s.needs_reopen = true
		return .Unknown
	}
	rc := relay_exec(db, "BEGIN IMMEDIATE")
	inserted: bool
	result := ees_relay_prepare_tx(s, db, request, observation, &inserted) if rc == 0 else relay_storage_result(rc)
	if result == .Publish {
		if relay.request_cancelled(request) || !ees_relay_current(s) || !ees_checkpoint_current(s.options.store) {
			result = .Denied
		} else {
			_, acknowledged := ees_relay_commit(s, db, .Prepare, s.draft.key, inserted)
			if !acknowledged do result = .Unknown
		}
	}
	if relay_sql_autocommit(db) == 0 && relay_exec(db, "ROLLBACK") != 0 do result = .Unknown
	if relay_sql_close(db) != 0 do result = .Unknown
	if result == .Publish && (!ees_relay_current(s) || !rd_sync(s.options.store.dir)) do result = .Unknown
	if result == .Unknown do s.needs_reopen = true
	if result == .Publish || result == .Duplicate do s.draft = {}
	return result
}

@(private = "file")
ees_relay_commit :: proc(s: ^Ees_Relay_State, db: rawptr, op: Ees_Relay_Transaction, key: hook.Replay_Key,
	changed: bool) -> (committed, acknowledged: bool) {
	when ODIN_TEST {
		fault := &s.test.commit
		targeted := changed && fault.op == op && fault.key == key && fault.hits == 0
		if targeted && fault.cut == .Old {
			fault.hits += 1
			return false, false
		}
	}
	if relay_exec(db, "COMMIT") != 0 do return false, false
	when ODIN_TEST {
		if targeted && fault.cut == .New {
			fault.hits += 1
			return true, false
		}
	}
	return true, true
}

@(private = "file")
ees_relay_settled :: proc(state: rawptr, position: evs.Remote_Position) -> bool {
	if state == nil do return false
	s := (^Ees_Relay_State)(state)
	when ODIN_TEST {s.test.settled_calls += 1}
	if !ees_relay_current(state) do return false
	if s.options.descriptor.operation == .Relay_Stream do return true
	if !ees_checkpoint_current(s.options.store) do return false
	db := ees_relay_db_open(s)
	if db == nil {
		s.needs_reopen = true
		return false
	}
	begun := relay_exec(db, "BEGIN IMMEDIATE") == 0
	ok := begun && relay_db_authorized(s, db)
	removed, unconfirmed: bool
	key: hook.Replay_Key
	if ok {
		pending, found, valid := ees_relay_read_pending(s, db, s.a)
		defer ees_relay_pending_free(&pending, s.a)
		ok = valid
		if valid && found {
			ok = s.options.store.state_info.st_ino != 0 && position == (evs.Remote_Position{pending.prior.batch+1, pending.token})
			if ok {
				ok = relay_exec(db, "DELETE FROM pending WHERE slot=1") == 0
				removed, unconfirmed, key = ok, !ok, pending.key
			}
		}
	}
	if ok && ees_relay_current(s) && ees_checkpoint_current(s.options.store) {
		committed, acknowledged := ees_relay_commit(s, db, .Settled, key, removed)
		if committed && removed do s.recovered_promotion = false
		unconfirmed = !acknowledged
	} else {
		ok = false
	}
	if relay_sql_autocommit(db) == 0 && relay_exec(db, "ROLLBACK") != 0 do unconfirmed = true
	if relay_sql_close(db) != 0 do unconfirmed = true
	if ok && !unconfirmed && (!ees_relay_current(s) || !rd_sync(s.options.store.dir)) do unconfirmed = true
	s.needs_reopen = unconfirmed || !begun
	return ok && !s.needs_reopen
}
