#+test
#+build darwin
package meshstore

// Native store tests on private directories under the isolated TMPDIR, which
// must be a resolved path. Run with one test thread. Fault tests need
// -define:MESH_FAULTS=true.

import rules "../meshrules"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

SNAPSHOT :: `{"node_id":"remote","role":"sub","cpu_utilization":0.1,"memory_free_mib":256,"disk_free_mib":1024,"active_drones":0,"max_drones":1,"delegatable_tags":["rust"],"capability_tags":["auth:cursor"],"toolchains":[],"ai_quotas":[],"workflow_catalog_digest":"d\u0041","active_tasks":[],"epoch":18446744073709551615}`

@(private)
cpath :: proc(root: string, rest: string) -> cstring {
	return strings.clone_to_cstring(fmt.tprintf("%s%s", root, rest), context.temp_allocator)
}

@(private)
make_root :: proc(t: ^testing.T) -> string {
	base := posix.getenv("TMPDIR")
	if base == nil {
		testing.fail_now(t, "TMPDIR is required")
	}
	buf: [700]u8
	n := copy(buf[:len(buf) - 1], fmt.tprintf("%s/mesh-store.XXXXXX", strings.trim_right(string(base), "/")))
	if posix.mkdtemp(raw_data(buf[:])) == nil {
		testing.fail_now(t, "cannot create the private test directory")
	}
	return strings.clone(string(buf[:n]), context.temp_allocator)
}

// Removes only the names these tests create.
@(private = "file")
drop_root :: proc(root: string) {
	for name in ([]string{"/mesh/mesh.sqlite", "/mesh/mesh.sqlite-journal", "/mesh/second"}) {
		posix.unlink(cpath(root, name))
	}
	posix.rmdir(cpath(root, "/mesh"))
	posix.rmdir(cpath(root, ""))
}

// A root whose path is also kept outside the temporary allocator, so cleanup is
// checked even when that allocator no longer holds root.
@(private)
Fixture :: struct {
	root:  string, // temporary allocator
	saved: [700]u8, // the same path, NUL terminated
}

@(private)
make_fixture :: proc(t: ^testing.T, f: ^Fixture) {
	f.root = make_root(t)
	n := copy(f.saved[:len(f.saved) - 1], f.root)
	testing.expect_value(t, n, len(f.root))
	st: posix.stat_t
	testing.expect(t, posix.lstat(cstring(&f.saved[0]), &st) == .OK)
}

@(private)
drop_fixture :: proc(t: ^testing.T, f: ^Fixture) {
	drop_root(f.root)
	st: posix.stat_t
	gone := posix.lstat(cstring(&f.saved[0]), &st) != .OK && posix.errno() == .ENOENT
	testing.expect(t, gone, "the fixture directory was left behind")
}

@(private)
config :: proc(env: string, role: rules.Role) -> Config_Input {
	return Config_Input {
		env_id = env,
		role = role,
		has_listen = role == .Sub,
		listen = role == .Sub ? "100.64.0.1:4444" : "",
		socket = "/synthetic/tailscaled.sock",
	}
}

@(private)
seed :: proc(t: ^testing.T, root: string, sql: cstring, args: ..Arg) {
	c, present, err := open_conn(root, .Write)
	testing.expect_value(t, err, Error.None)
	if !present {
		testing.fail_now(t, "no store to seed")
	}
	defer close_conn(&c)
	testing.expect_value(t, change(c.db, sql, ..args), Error.None)
	testing.expect_value(t, commit(&c), Error.None)
}

// A raw connection without any admission, for damaging a fixture.
@(private)
damage :: proc(t: ^testing.T, root: string, sql: cstring) {
	db: rawptr
	rc := sqlite3_open_v2(cpath(root, "/mesh/mesh.sqlite"), &db, SQLITE_OPEN_READWRITE, nil)
	testing.expect_value(t, rc, i32(SQLITE_OK))
	testing.expect_value(t, exec(db, sql), Error.None)
	_ = sqlite3_close(db)
}

// Row counts of every relation, read through the store's own admission.
@(private)
counts :: proc(t: ^testing.T, root: string) -> (out: [8]i64) {
	c, present, err := open_conn(root, .Read)
	testing.expect_value(t, err, Error.None)
	if !present {
		return
	}
	defer close_conn(&c)
	queries := [8]cstring {
		"SELECT count(*) FROM mesh_config",
		"SELECT count(*) FROM peers",
		"SELECT count(*) FROM mesh_peer_addrs",
		"SELECT count(*) FROM peer_bindings",
		"SELECT count(*) FROM delegate_policy",
		"SELECT count(*) FROM telemetry_cache",
		"SELECT count(*) FROM outbox",
		"SELECT count(*) FROM dead_letters",
	}
	for sql, i in queries {
		value, failed := scalar(c.db, sql)
		testing.expect_value(t, failed, Error.None)
		out[i] = value
	}
	return
}

// One peer with a binding, policy, cache and both queue kinds, plus rows of
// another environment that no scoped operation may touch.
@(private)
populate :: proc(t: ^testing.T, root: string) {
	_, e1 := initialize(root, config("local", .Main), false)
	testing.expect_value(t, e1, Error.None)
	r2, e2 := peer_add(root, "remote", "nodekey:abc", .Sub, true, "100.64.0.2:4444")
	testing.expect_value(t, e2, Error.None)
	testing.expect_value(t, r2, rules.Refusal.None)
	_, e3 := policy_set(root, "remote", {"rust", "auth:cursor"})
	testing.expect_value(t, e3, Error.None)
	seed(t, root, "INSERT INTO peer_bindings VALUES('remote','nodekey:abc','opaque')")
	seed(t, root, "INSERT INTO telemetry_cache VALUES('remote',?1,1000)", SNAPSHOT)
	seed(t, root, "INSERT INTO delegate_policy VALUES('other','[\"x\"]')")
	seed(t, root, "INSERT INTO outbox VALUES('o1','remote',x'00')")
	seed(t, root, "INSERT INTO dead_letters VALUES('d1','remote',x'00')")
	seed(t, root, "INSERT INTO dead_letters VALUES('d2','remote',x'01')")
	seed(t, root, "INSERT INTO dead_letters VALUES('d3','other',x'02')")
}

POPULATED :: [8]i64{1, 1, 1, 1, 2, 1, 1, 3}

@(test)
lifecycle_reopen_and_scoped_deletion :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	populate(t, root)
	testing.expect_value(t, counts(t, root), POPULATED)

	list, err := read_peers(root)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, len(list.rows), 1)
	if len(list.rows) == 1 {
		p := list.rows[0]
		testing.expect_value(t, p.env_id, "remote")
		testing.expect_value(t, p.addr, "100.64.0.2:4444")
		testing.expect_value(t, p.received_at_ms, i64(1000))
		testing.expect_value(t, p.dead_letters, i64(2))
		testing.expect(t, p.has_telemetry && p.active_drones == 0)
	}
	peers_destroy(&list)

	entries, terr := read_telemetry(root, false, "")
	testing.expect_value(t, terr, Error.None)
	testing.expect_value(t, len(entries.rows), 1)
	if len(entries.rows) == 1 {
		s := entries.rows[0].snapshot
		testing.expect_value(t, s.catalog_digest, "dA")
		testing.expect_value(t, s.epoch, max(u64))
	}
	telemetry_destroy(&entries)

	// A repeat keeps bindings and may clear the address.
	refusal, aerr := peer_add(root, "remote", "nodekey:abc", .Sub, true, "[fd7a:115c:a1e0::2]:1")
	testing.expect_value(t, aerr, Error.None)
	testing.expect_value(t, refusal, rules.Refusal.None)
	testing.expect_value(t, counts(t, root), POPULATED)

	testing.expect_value(t, peer_remove(root, "remote"), Error.None)
	testing.expect_value(t, counts(t, root), [8]i64{1, 0, 0, 0, 1, 0, 1, 3})
	testing.expect_value(t, peer_remove(root, "remote"), Error.None)
	testing.expect_value(t, counts(t, root), [8]i64{1, 0, 0, 0, 1, 0, 1, 3})
}

@(test)
refusals_preserve_every_row_and_reset_clears :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	populate(t, root)

	inits := [?]struct {
		input: Config_Input,
		want:  rules.Refusal,
	}{{config("local", .Sub), .Role_Change}, {config("other", .Main), .Env_Change}}
	for c in inits {
		refusal, err := initialize(root, c.input, false)
		testing.expect_value(t, err, Error.None)
		testing.expect_value(t, refusal, c.want)
	}
	adds := [?]struct {
		env, id: string,
		role:    rules.Role,
		addr:    bool,
		want:    rules.Refusal,
	} {
		{"local", "p", .Sub, true, .Same_Env},
		{"second", "p", .Main, true, .Same_Role},
		{"second", "p", .Sub, false, .Addr_Required},
		{"remote", "p", .Sub, true, .Env_Conflict},
		{"second", "nodekey:abc", .Sub, true, .Peer_Id_Conflict},
	}
	for c in adds {
		refusal, err := peer_add(root, c.env, c.id, c.role, c.addr, "100.64.0.3:1")
		testing.expect_value(t, err, Error.None)
		testing.expect_value(t, refusal, c.want)
	}
	missing, merr := policy_set(root, "second", {"rust"})
	testing.expect_value(t, merr, Error.None)
	testing.expect_value(t, missing, rules.Refusal.Not_Enrolled)
	testing.expect_value(t, counts(t, root), POPULATED)

	seed(t, root, "UPDATE peer_bindings SET peer_id='held'")
	bound, berr := peer_add(root, "second", "held", .Sub, true, "100.64.0.3:1")
	testing.expect_value(t, berr, Error.None)
	testing.expect_value(t, bound, rules.Refusal.Binding_Conflict)

	// Reset confirms deletion even for an unchanged identity.
	cleared, cerr := initialize(root, config("local", .Main), true)
	testing.expect_value(t, cerr, Error.None)
	testing.expect_value(t, cleared, rules.Refusal.None)
	testing.expect_value(t, counts(t, root), [8]i64{1, 0, 0, 0, 0, 0, 0, 0})
}

@(test)
missing_store_reads_are_empty_and_create_nothing :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	list, err := read_peers(root)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, len(list.rows), 0)
	peers_destroy(&list)
	policy, found, perr := read_policy(root, "remote")
	testing.expect_value(t, perr, Error.None)
	testing.expect(t, !found)
	policy_destroy(&policy)
	testing.expect_value(t, peer_remove(root, "remote"), Error.None)
	refusal, aerr := peer_add(root, "remote", "p", .Sub, true, "100.64.0.2:1")
	testing.expect_value(t, aerr, Error.None)
	testing.expect_value(t, refusal, rules.Refusal.Not_Initialized)
	st: posix.stat_t
	testing.expect(t, posix.stat(cpath(root, "/mesh"), &st) != .OK)
}

@(test)
unsafe_paths_are_refused :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	_, err := initialize(root, config("local", .Main), false)
	testing.expect_value(t, err, Error.None)
	for bad in ([]string{"", "relative", "/", "//x", "/a/../b"}) {
		_, e := initialize(bad, config("local", .Main), false)
		testing.expect_value(t, e, Error.Invalid)
	}

	posix.chmod(cpath(root, ""), transmute(posix.mode_t)u16(0o755))
	_, public := initialize(root, config("local", .Main), false)
	testing.expect_value(t, public, Error.Unsafe)
	posix.chmod(cpath(root, ""), transmute(posix.mode_t)u16(0o700))

	posix.chmod(cpath(root, "/mesh/mesh.sqlite"), transmute(posix.mode_t)u16(0o644))
	_, mode := initialize(root, config("local", .Main), false)
	testing.expect_value(t, mode, Error.Unsafe)
	posix.chmod(cpath(root, "/mesh/mesh.sqlite"), transmute(posix.mode_t)u16(0o600))

	testing.expect_value(t, posix.link(cpath(root, "/mesh/mesh.sqlite"), cpath(root, "/mesh/second")), posix.result.OK)
	_, linked := initialize(root, config("local", .Main), false)
	testing.expect_value(t, linked, Error.Unsafe)
	posix.unlink(cpath(root, "/mesh/second"))

	// A linked journal is unsafe and any WAL sidecar is unsupported.
	sidecars := [?]struct {
		name: string,
		want: Error,
	} {
		{"/mesh/mesh.sqlite-journal", .Unsafe},
		{"/mesh/mesh.sqlite-wal", .Unsupported},
		{"/mesh/mesh.sqlite-shm", .Unsupported},
	}
	for c in sidecars {
		testing.expect_value(t, posix.symlink(cpath(root, ""), cpath(root, c.name)), posix.result.OK)
		_, sidecar := initialize(root, config("local", .Main), false)
		testing.expect_value(t, sidecar, c.want)
		posix.unlink(cpath(root, c.name))
	}
	_, restored := initialize(root, config("local", .Main), false)
	testing.expect_value(t, restored, Error.None)

	// A stat that fails for another reason than absence refuses the store before
	// SQLite opens it, and keeps nothing.
	defer failing_sidecar = ""
	for c in sidecars {
		failing_sidecar = c.name[len("/mesh/"):]
		dirs_held, dirs_closed, dbs_held, dbs_closed = 0, 0, 0, 0
		_, uncertain := initialize(root, config("local", .Main), false)
		testing.expect_value(t, uncertain, Error.IO)
		testing.expect_value(t, dbs_held, 0)
		testing.expect_value(t, dirs_held, 1)
		testing.expect_value(t, dirs_closed, 1)
		failing_sidecar = ""
		_, retried := initialize(root, config("local", .Main), false)
		testing.expect_value(t, retried, Error.None)
		testing.expect_value(t, dbs_held, 1)
		testing.expect_value(t, dbs_closed, 1)
	}

	alias :=fmt.tprintf("%s.alias", root)
	testing.expect_value(t, posix.symlink(cpath(root, ""), cpath(alias, "")), posix.result.OK)
	_, aliased := initialize(alias, config("local", .Main), false)
	testing.expect_value(t, aliased, Error.Unsafe)
	posix.unlink(cpath(alias, ""))
}

@(test)
unknown_layouts_and_damaged_rows_fail_closed :: proc(t: ^testing.T) {
	cases := [?]struct {
		sql:  cstring,
		want: Error,
	} {
		{"PRAGMA user_version=8", .Unsupported},
		{"PRAGMA application_id=7", .Unsupported},
		{"DROP TABLE outbox", .Corrupt},
		{"CREATE TRIGGER t AFTER DELETE ON peers BEGIN DELETE FROM outbox; END", .Unsupported},
		{"CREATE TABLE extra(e TEXT REFERENCES peers(env_id) ON DELETE CASCADE)", .Unsupported},
		{"INSERT INTO mesh_peer_addrs VALUES('ghost',NULL)", .Corrupt},
		{"UPDATE peers SET role='main'", .Corrupt},
		{"UPDATE telemetry_cache SET snapshot='{}'", .Corrupt},
		{"UPDATE telemetry_cache SET received_at='x'", .Corrupt},
		{"UPDATE mesh_peer_addrs SET addr='host:1'", .Corrupt},
	}
	for c in cases {
		scratch := make_root(t)
		populate(t, scratch)
		damage(t, scratch, c.sql)
		list, failed := read_peers(scratch)
		testing.expectf(t, failed == c.want, "%s gave %v", c.sql, failed)
		if failed == .None {
			peers_destroy(&list)
		}
		drop_root(scratch)
	}
	root := make_root(t)
	defer drop_root(root)
	populate(t, root)
	damage(t, root, "UPDATE delegate_policy SET allow_tags='[\"Bad\"]' WHERE env='remote'")
	_, _, err := read_policy(root, "remote")
	testing.expect_value(t, err, Error.Corrupt)
	damage(t, root, "CREATE TABLE unrelated(v TEXT)")
	damage(t, root, "INSERT INTO unrelated VALUES('keep')")
	testing.expect_value(t, peer_remove(root, "remote"), Error.None)
	_, reset := initialize(root, config("local", .Main), true)
	testing.expect_value(t, reset, Error.None)
	c, present, open_err := open_conn(root, .Read)
	testing.expect_value(t, open_err, Error.None)
	if present {
		kept, _ := scalar(c.db, "SELECT count(*) FROM unrelated WHERE v='keep'")
		testing.expect_value(t, kept, i64(1))
		close_conn(&c)
	}
}

@(test)
snapshot_grammar_is_strict :: proc(t: ^testing.T) {
	good, err := decode_snapshot(SNAPSHOT, context.allocator)
	testing.expect_value(t, err, Error.None)
	snapshot_free(&good, context.allocator)
	cases := [?]struct {
		old, new: string,
		want:     Error,
	} {
		{`"epoch":`, `"epoch":1,"epoch":`, .Corrupt},
		{`"epoch":`, `"extra":1,"epoch":`, .Corrupt},
		{`,"max_drones":1`, ``, .Corrupt},
		{`18446744073709551615`, `18446744073709551616`, .Corrupt},
		{`"max_drones":1`, `"max_drones":-1`, .Corrupt},
		{`"max_drones":1`, `"max_drones":1.0`, .Corrupt},
		{`0.1`, `1e999`, .Corrupt},
		{`0.1`, `NaN`, .Corrupt},
		{`0.1`, `01`, .Corrupt},
		{`"sub"`, `"admin"`, .Corrupt},
		{`["rust"]`, `["Rust"]`, .Corrupt},
		{`["rust"]`, `[1]`, .Corrupt},
		{`"ai_quotas":[]`, `"ai_quotas":[{}]`, .Unsupported_Record},
		{`"active_tasks":[]`, `"active_tasks":[1]`, .Unsupported_Record},
		{`"epoch":18446744073709551615}`, `"epoch":1} x`, .Corrupt},
		{`d\u0041`, `\ud800`, .Corrupt},
		{`d\u0041`, "\x01", .Corrupt},
	}
	for c in cases {
		text, _ := strings.replace(SNAPSHOT, c.old, c.new, 1, context.temp_allocator)
		s, failed := decode_snapshot(text, context.allocator)
		testing.expectf(t, failed == c.want, "%s -> %s gave %v", c.old, c.new, failed)
		if failed == .None {
			snapshot_free(&s, context.allocator)
		}
	}
}

@(private = "file")
Budget :: struct {
	backing: mem.Allocator,
	left:    int,
}

@(private = "file")
budget_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	b := (^Budget)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if b.left == 0 {
			return nil, .Out_Of_Memory
		}
		b.left -= 1
	}
	return b.backing.procedure(b.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
every_allocation_failure_unwinds :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	populate(t, root)
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)

	for reader in 0 ..< 5 {
		succeeded := false
		for allowed in 0 ..< 400 {
			budget := Budget{mem.tracking_allocator(&track), allowed}
			a := mem.Allocator{budget_proc, &budget}
			err: Error
			switch reader {
			case 0:
				value, _, e := read_config(root, a)
				err = e
				if e == .None {
					config_destroy(&value)
				}
			case 1:
				value, e := read_peers(root, a)
				err = e
				if e == .None {
					peers_destroy(&value)
				}
			case 2:
				value, _, e := read_policy(root, "remote", a)
				err = e
				if e == .None {
					policy_destroy(&value)
				}
			case 4:
				value, e := read_target(root, a)
				err = e
				if e == .None {
					delete(value, a)
				} else {
					testing.expect_value(t, value, "")
				}
			case 3:
				value, e := read_telemetry(root, true, "remote", a)
				err = e
				if e == .None {
					telemetry_destroy(&value)
				}
			}
			testing.expect_value(t, len(track.allocation_map), 0)
			if err == .None {
				succeeded = true
				break
			}
			testing.expect_value(t, err, Error.Out_Of_Memory)
		}
		testing.expectf(t, succeeded, "reader %d never succeeded", reader)
	}

	// populate enrols no main peer, so the loop above never copies a target. The
	// lookup of one main peer asks for its environment, its peer id and the
	// chosen copy, in that order.
	chosen := make_root(t)
	defer drop_root(chosen)
	_, initialized := initialize(chosen, config("local", .Sub), false)
	testing.expect_value(t, initialized, Error.None)
	refusal, added := peer_add(chosen, "main", "nodekey:main", .Main, false, "")
	testing.expect(t, added == .None && refusal == .None)
	for allowed in ([2]int{2, 3}) {
		budget := Budget{mem.tracking_allocator(&track), allowed}
		a := mem.Allocator{budget_proc, &budget}
		dirs_held, dirs_closed, dbs_held, dbs_closed = 0, 0, 0, 0
		target, err := read_target(chosen, a)
		testing.expect_value(t, err, allowed == 2 ? Error.Out_Of_Memory : Error.None)
		testing.expect_value(t, target, allowed == 2 ? "" : "main")
		testing.expect_value(t, budget.left, 0)
		delete(target, a)
		testing.expect_value(t, len(track.allocation_map), 0)
		testing.expect(t, dirs_held == 1 && dirs_closed == 1 && dbs_held == 1 && dbs_closed == 1)
	}
	testing.expect_value(t, len(track.bad_free_array), 0)
}

// A failed read hands out nothing: every copy of every row fails in turn, the
// second row after a complete first one included.
@(test)
a_failed_reader_returns_no_partial_result :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	populate(t, root)
	added, add_err := peer_add(root, "second", "nodekey:def", .Sub, true, "100.64.0.3:4444")
	testing.expect_value(t, add_err, Error.None)
	testing.expect_value(t, added, rules.Refusal.None)
	other, _ := strings.replace(SNAPSHOT, `"node_id":"remote"`, `"node_id":"second"`, 1, context.temp_allocator)
	seed(t, root, "INSERT INTO telemetry_cache VALUES('second',?1,2000)", other)
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)

	done := [3]bool{}
	for allowed in 0 ..< 400 {
		if done[0] && done[1] && done[2] {break}
		if !done[0] {
			budget := Budget{mem.tracking_allocator(&track), allowed}
			value, found, err := read_config(root, mem.Allocator{budget_proc, &budget})
			if err == .None {
				done[0] = true
				testing.expect(t, found)
				testing.expect_value(t, value.env_id, "local")
				testing.expect_value(t, value.socket, "/synthetic/tailscaled.sock")
			} else {
				testing.expect_value(t, err, Error.Out_Of_Memory)
				testing.expect(t, !found && value == {}, "a failed config read returned a value")
			}
			config_destroy(&value)
		}
		if !done[1] {
			budget := Budget{mem.tracking_allocator(&track), allowed}
			value, err := read_peers(root, mem.Allocator{budget_proc, &budget})
			if err == .None {
				done[1] = true
				if testing.expect_value(t, len(value.rows), 2) {
					testing.expect_value(t, value.rows[0].env_id, "remote")
					testing.expect_value(t, value.rows[0].addr, "100.64.0.2:4444")
					testing.expect_value(t, value.rows[1].env_id, "second")
					testing.expect_value(t, value.rows[1].peer_id, "nodekey:def")
				}
			} else {
				testing.expect_value(t, err, Error.Out_Of_Memory)
				testing.expect(t, len(value.rows) == 0 && value.allocator.procedure == nil, "a failed peer read returned rows")
			}
			peers_destroy(&value)
		}
		if !done[2] {
			budget := Budget{mem.tracking_allocator(&track), allowed}
			value, err := read_telemetry(root, false, "", mem.Allocator{budget_proc, &budget})
			if err == .None {
				done[2] = true
				if testing.expect_value(t, len(value.rows), 2) {
					testing.expect_value(t, value.rows[0].node, "remote")
					testing.expect_value(t, value.rows[1].node, "second")
					testing.expect_value(t, value.rows[1].received_at_ms, i64(2000))
				}
			} else {
				testing.expect_value(t, err, Error.Out_Of_Memory)
				testing.expect(t, len(value.rows) == 0 && value.allocator.procedure == nil, "a failed telemetry read returned rows")
			}
			telemetry_destroy(&value)
		}
		testing.expect_value(t, len(track.allocation_map), 0)
	}
	testing.expect(t, done[0] && done[1] && done[2])
	testing.expect_value(t, len(track.bad_free_array), 0)
}

// Rows of one table, or -1 when it does not exist.
@(private = "file")
table_rows :: proc(t: ^testing.T, root, table: string) -> i64 {
	c, present, err := open_conn(root, .Read)
	testing.expect_value(t, err, Error.None)
	if !present {
		testing.fail_now(t, "no store to read")
	}
	defer close_conn(&c)
	exists, eerr := table_exists(c.db, table)
	testing.expect_value(t, eerr, Error.None)
	if !exists {return -1}
	rows, rerr := scalar(c.db, fmt.ctprintf("SELECT count(*) FROM %s", table))
	testing.expect_value(t, rerr, Error.None)
	return rows
}

// The indexes of the live-work name on one table, whatever their definition.
@(private = "file")
live_index_count :: proc(t: ^testing.T, root, table: string) -> i64 {
	c, present, err := open_conn(root, .Read)
	testing.expect_value(t, err, Error.None)
	if !present {
		testing.fail_now(t, "no store to read")
	}
	defer close_conn(&c)
	n, serr := scalar(c.db, "SELECT count(*) FROM sqlite_master WHERE type='index' AND name=?1 AND tbl_name=?2", SUB_TASKS_LIVE_INDEX, table)
	testing.expect_value(t, serr, Error.None)
	return n
}

@(private = "file")
TASKS_DDL :: "CREATE TABLE sub_tasks (task_id TEXT PRIMARY KEY, topic TEXT NOT NULL, payload TEXT NOT NULL, status TEXT NOT NULL, created_at INTEGER NOT NULL)"

@(private = "file")
RUNS_DDL :: "CREATE TABLE sub_runs (task_id TEXT PRIMARY KEY, attempt_id INTEGER NOT NULL, drone_id TEXT NOT NULL, terminal_status TEXT, reason TEXT NOT NULL, output_bytes INTEGER NOT NULL, output_total INTEGER NOT NULL, output_sha256 TEXT NOT NULL, updated_at INTEGER NOT NULL)"

@(test)
a_reset_retires_tasks_of_old_and_extended_layouts :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator) // runs last: cleanup borrows the root
	fixture: Fixture
	make_fixture(t, &fixture)
	defer drop_fixture(t, &fixture)
	root := fixture.root
	populate(t, root)
	seed(t, root, "CREATE TABLE unrelated (x INTEGER)")
	seed(t, root, "INSERT INTO unrelated VALUES(1)")
	// The old layout has no run table.
	seed(t, root, TASKS_DDL)
	seed(t, root, "INSERT INTO sub_tasks VALUES('t1','topic:a','go','pending',1)")
	seed(t, root, "INSERT INTO sub_tasks VALUES('t2','topic:a','go','terminal',2)")

	refusal, err := initialize(root, config("other", .Sub), true)
	testing.expect(t, err == .None && refusal == .None)
	testing.expect_value(t, table_rows(t, root, "sub_tasks"), i64(-1))
	testing.expect_value(t, table_rows(t, root, "sub_tasks_reset_1"), i64(2))
	testing.expect_value(t, table_rows(t, root, "sub_runs_reset_1"), i64(-1))

	// An extended layout with another column, an index and a foreign key, and
	// the same task id again. A reset of the same environment retires it too.
	seed(t, root, "CREATE TABLE sub_tasks (task_id TEXT PRIMARY KEY, topic TEXT NOT NULL, payload TEXT NOT NULL, status TEXT NOT NULL, created_at INTEGER NOT NULL, extra TEXT)")
	seed(t, root, "CREATE INDEX sub_tasks_by_status ON sub_tasks(status)")
	seed(t, root, "CREATE TABLE sub_runs (task_id TEXT PRIMARY KEY REFERENCES sub_tasks(task_id), note TEXT)")
	seed(t, root, "INSERT INTO sub_tasks VALUES('t1','topic:a','go','terminal',3,'kept')")
	seed(t, root, "INSERT INTO sub_runs VALUES('t1','kept')")
	// An object of the live index name that is not ours moves with its table.
	seed(t, root, "CREATE INDEX sub_tasks_live ON sub_tasks(task_id)")
	again, aerr := initialize(root, config("other", .Sub), true)
	testing.expect(t, aerr == .None && again == .None)
	testing.expect_value(t, table_rows(t, root, "sub_tasks"), i64(-1))
	testing.expect_value(t, table_rows(t, root, "sub_runs"), i64(-1))
	testing.expect_value(t, table_rows(t, root, "sub_tasks_reset_1"), i64(2))
	testing.expect_value(t, table_rows(t, root, "sub_tasks_reset_2"), i64(1))
	testing.expect_value(t, table_rows(t, root, "sub_runs_reset_2"), i64(1))
	testing.expect_value(t, live_index_count(t, root, "sub_tasks_reset_2"), i64(1))
	testing.expect_value(t, table_rows(t, root, "unrelated"), i64(1))
}

@(test)
a_reset_is_refused_beside_active_work_or_a_server :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator) // runs last: cleanup borrows the root
	fixture: Fixture
	make_fixture(t, &fixture)
	defer drop_fixture(t, &fixture)
	root := fixture.root
	// Nothing to hold and nothing created before the first init.
	none, nerr := hold_serving(root)
	defer release_serving(&none)
	testing.expect(t, nerr == .None && !none.held)
	st: posix.stat_t
	testing.expect(t, posix.stat(cpath(root, "/mesh"), &st) != .OK)

	populate(t, root)
	seed(t, root, TASKS_DDL)
	seed(t, root, "INSERT INTO sub_tasks VALUES('t1','topic:a','go','running',1)")
	for status in ([]string{"running", "cancelling", "unheard-of"}) {
		seed(t, root, "UPDATE sub_tasks SET status=?1", status)
		refusal, err := initialize(root, config("local", .Main), true)
		testing.expect_value(t, err, Error.None)
		testing.expect_value(t, refusal, rules.Refusal.Active_Work)
		testing.expect_value(t, counts(t, root), POPULATED)
		testing.expect_value(t, table_rows(t, root, "sub_tasks"), i64(1))
	}
	seed(t, root, "UPDATE sub_tasks SET status='terminal'")

	// Two servers share the store; a reset waits for both to end.
	first, ferr := hold_serving(root)
	second, serr := hold_serving(root)
	defer release_serving(&first)
	defer release_serving(&second)
	testing.expect(t, ferr == .None && serr == .None && first.held && second.held)
	_, busy := initialize(root, config("local", .Main), true)
	testing.expect_value(t, busy, Error.Busy)
	release_serving(&first)
	_, still := initialize(root, config("local", .Main), true)
	testing.expect_value(t, still, Error.Busy)
	// A change that clears nothing needs no fence.
	_, plain := initialize(root, config("local", .Main), false)
	testing.expect_value(t, plain, Error.None)
	testing.expect_value(t, counts(t, root), POPULATED)
	release_serving(&second)

	// No server joins while a reset holds the store.
	c, present, werr := open_conn(root, .Write)
	if !testing.expect(t, present && werr == .None) {return}
	defer close_conn(&c)
	testing.expect_value(t, lock_directory(c.dir, LOCK_EX), Error.None)
	late, lerr := hold_serving(root)
	defer release_serving(&late)
	testing.expect_value(t, lerr, Error.Busy)
	testing.expect(t, !late.held)
	close_conn(&c)

	refusal, err := initialize(root, config("local", .Main), true)
	testing.expect(t, err == .None && refusal == .None)
	testing.expect_value(t, table_rows(t, root, "sub_tasks_reset_1"), i64(1))
}

when FAULTS {
	// Interrupt after each successive write until the operation completes.
	// Every interrupted attempt must leave the earlier state.
	@(test)
	interrupted_writes_roll_back :: proc(t: ^testing.T) {
		for operation in 0 ..< 3 {
			root := make_root(t)
			populate(t, root)
			completed := 0
			for point in 1 ..< 20 {
				fail_after_writes = point
				err: Error
				switch operation {
				case 0:
					_, err = peer_add(root, "second", "p:2", .Sub, true, "100.64.0.3:1")
				case 1:
					err = peer_remove(root, "remote")
				case 2:
					_, err = initialize(root, config("local", .Sub), true)
				}
				fail_after_writes = 0
				if err == .None {
					completed = point
					break
				}
				testing.expect_value(t, err, Error.IO)
				testing.expect_value(t, counts(t, root), POPULATED)
			}
			testing.expect(t, completed > 2, "too few write points were interrupted")
			drop_root(root)
		}
	}

	@(test)
	interrupted_migration_leaves_an_empty_store :: proc(t: ^testing.T) {
		root := make_root(t)
		defer drop_root(root)
		for point in 1 ..= 10 {
			fail_after_writes = point
			_, err := initialize(root, config("local", .Main), false)
			fail_after_writes = 0
			testing.expect_value(t, err, Error.IO)
			testing.expect_value(t, counts(t, root), [8]i64{})
		}
		_, final := initialize(root, config("local", .Main), false)
		testing.expect_value(t, final, Error.None)
		testing.expect_value(t, counts(t, root), [8]i64{1, 0, 0, 0, 0, 0, 0, 0})
	}

	@(test)
	an_interrupted_reset_keeps_every_task :: proc(t: ^testing.T) {
		root := make_root(t)
		defer drop_root(root)
		populate(t, root)
		seed(t, root, TASKS_DDL)
		seed(t, root, RUNS_DDL)
		seed(t, root, "INSERT INTO sub_tasks VALUES('t1','topic:a','go','pending',1)")
		completed := 0
		for point in 1 ..< 20 {
			fail_after_writes = point
			_, err := initialize(root, config("local", .Sub), true)
			fail_after_writes = 0
			if err == .None {
				completed = point
				break
			}
			testing.expect_value(t, err, Error.IO)
			testing.expect_value(t, counts(t, root), POPULATED)
			testing.expect_value(t, table_rows(t, root, "sub_tasks"), i64(1))
			testing.expect_value(t, table_rows(t, root, "sub_runs"), i64(0))
			testing.expect_value(t, table_rows(t, root, "sub_tasks_reset_1"), i64(-1))
		}
		// Seven deletes, two renames and the configuration.
		testing.expect_value(t, completed, 11)
		testing.expect_value(t, table_rows(t, root, "sub_tasks_reset_1"), i64(1))
	}

	// The drop of the live index is one more write, and each interrupted
	// attempt keeps it on the current table.
	@(test)
	an_interrupted_reset_keeps_the_live_index :: proc(t: ^testing.T) {
		root := make_root(t)
		defer drop_root(root)
		populate(t, root)
		seed(t, root, TASKS_DDL)
		seed(t, root, RUNS_DDL)
		seed(t, root, SUB_TASKS_LIVE_DDL)
		seed(t, root, "INSERT INTO sub_tasks VALUES('t1','topic:a','go','pending',1)")
		completed := 0
		for point in 1 ..< 20 {
			fail_after_writes = point
			_, err := initialize(root, config("local", .Sub), true)
			fail_after_writes = 0
			if err == .None {
				completed = point
				break
			}
			testing.expect_value(t, err, Error.IO)
			testing.expect_value(t, live_index_count(t, root, "sub_tasks"), i64(1))
			testing.expect_value(t, table_rows(t, root, "sub_tasks"), i64(1))
		}
		testing.expect_value(t, completed, 12)
		testing.expect_value(t, live_index_count(t, root, "sub_tasks"), i64(0))
		testing.expect_value(t, live_index_count(t, root, "sub_tasks_reset_1"), i64(0))
		testing.expect_value(t, table_rows(t, root, "sub_tasks_reset_1"), i64(1))
	}
}

// A second process asks for the writer and gives up at once. True when it got
// it. process_exec waits for the child and reaps it.
@(private = "file")
other_process_can_write :: proc(t: ^testing.T, database: string) -> bool {
	state, out, complaint, err := os.process_exec(
		{command = {"/usr/bin/sqlite3", "-batch", "-bail", "-init", "/dev/null", database, "BEGIN IMMEDIATE;", "ROLLBACK;"}},
		context.allocator,
	)
	defer delete(out)
	defer delete(complaint)
	testing.expect(t, err == nil)
	if !state.success {testing.expect(t, strings.contains(string(complaint), "locked"), string(complaint))}
	return state.success
}

@(test)
a_second_preflight_keeps_the_writers_lock :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator) // runs last: cleanup borrows the root
	fixture: Fixture
	make_fixture(t, &fixture)
	defer drop_fixture(t, &fixture)
	root := fixture.root
	_, ierr := initialize(root, config("local", .Main), false)
	testing.expect_value(t, ierr, Error.None)
	database := fmt.tprintf("%s/mesh/mesh.sqlite", root)
	testing.expect(t, other_process_can_write(t, database), "the oracle cannot write a free database")

	holder, present, err := open_conn(root, .Write)
	if !testing.expect(t, err == .None && present) {return}
	defer close_conn(&holder)
	testing.expect(t, !other_process_can_write(t, database))
	// Another call of this process opens and closes the same database.
	found_config, found, cerr := read_config(root)
	testing.expect(t, found && cerr == .None)
	config_destroy(&found_config)
	testing.expect(t, !other_process_can_write(t, database), "a second preflight dropped the writer's lock")
	close_conn(&holder)
	testing.expect(t, other_process_can_write(t, database))
}

// The paths of one interposed swap: the other database stands at the pinned
// name only while SQLite opens it.
@(private = "file", thread_local)
swap_own, swap_other, swap_aside: cstring
@(private = "file", thread_local)
swaps, swap_failures: int

@(private = "file")
swap_in :: proc() {
	swaps += 1
	if posix.rename(swap_own, swap_aside) != 0 {swap_failures += 1}
	if posix.rename(swap_other, swap_own) != 0 {swap_failures += 1}
}

@(private = "file")
swap_back :: proc() {
	if posix.rename(swap_own, swap_other) != 0 {swap_failures += 1}
	if posix.rename(swap_aside, swap_own) != 0 {swap_failures += 1}
}

@(test)
a_swapped_database_is_refused_before_any_statement :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator) // runs last: cleanup borrows the roots
	own, other: Fixture
	make_fixture(t, &own)
	defer drop_fixture(t, &own)
	make_fixture(t, &other)
	defer drop_fixture(t, &other)
	populate(t, own.root)
	populate(t, other.root)

	swap_own = cpath(own.root, "/mesh/mesh.sqlite")
	swap_other = cpath(other.root, "/mesh/mesh.sqlite")
	swap_aside = cpath(own.root, "/mesh/second")
	swaps, swap_failures = 0, 0
	before_open, after_open = swap_in, swap_back
	defer before_open, after_open = nil, nil

	_, _, cerr := read_config(own.root)
	testing.expect_value(t, cerr, Error.Unsafe)
	_, perr := read_peers(own.root)
	testing.expect_value(t, perr, Error.Unsafe)
	target, terr := read_target(own.root)
	testing.expect_value(t, terr, Error.Unsafe)
	testing.expect_value(t, target, "")
	_, aerr := peer_add(own.root, "second", "p:2", .Sub, true, "100.64.0.3:1")
	testing.expect_value(t, aerr, Error.Unsafe)
	testing.expect_value(t, peer_remove(own.root, "remote"), Error.Unsafe)
	testing.expect_value(t, swaps, 5)
	testing.expect_value(t, swap_failures, 0)
	// The refused value itself holds nothing: there is no handle to close again.
	refused, present, oerr := open_conn(own.root, .Read)
	testing.expect_value(t, oerr, Error.Unsafe)
	testing.expect(t, !present)
	testing.expect(t, refused.db == nil)
	testing.expect_value(t, refused.dir, posix.FD(-1))
	testing.expect(t, !refused.in_txn)
	testing.expect_value(t, swaps, 6)
	testing.expect_value(t, swap_failures, 0)

	before_open, after_open = nil, nil
	testing.expect_value(t, counts(t, own.root), POPULATED)
	testing.expect_value(t, counts(t, other.root), POPULATED)
	testing.expect_value(t, peer_remove(own.root, "remote"), Error.None)
}
