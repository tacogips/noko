package main

// ITF replay of tests/meshlocal/model.qnt against the production store on a
// private directory under RAVEN_RUN_DIR. Actions come from the `inp` record.
// Observations come only from the public readers and from separate SQL counts.
// No expected value is copied into the actual state. Rows that the CLI cannot
// write (cache, bindings and queues) are seeded with direct SQL.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import q "../../../vendor/raven/quint-odin"
import rules "../../../odin/meshrules"
import store "../../../odin/meshstore"

// Write faults exist only in a build with MESH_FAULTS, which check.py passes.
// main refuses any other build, so a replay without faults never passes.
fail_after :: proc(writes: int) {
	when store.FAULTS {store.fail_after_writes = writes}
}

foreign import sqlite "../../../vendor/hako/.raven/libhako_sqlite.a"

@(private)
foreign sqlite {
	sqlite3_open_v2 :: proc "c" (name: cstring, db: ^rawptr, flags: i32, vfs: cstring) -> i32 ---
	sqlite3_close :: proc "c" (db: rawptr) -> i32 ---
	sqlite3_prepare_v2 :: proc "c" (db: rawptr, sql: cstring, n: i32, stmt: ^rawptr, tail: ^cstring) -> i32 ---
	sqlite3_step :: proc "c" (stmt: rawptr) -> i32 ---
	sqlite3_finalize :: proc "c" (stmt: rawptr) -> i32 ---
	sqlite3_column_text :: proc "c" (stmt: rawptr, col: i32) -> rawptr ---
	sqlite3_column_bytes :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
}

ENVS := [2]string{"a", "b"}
STATE_VARS := [?]string{"cfg", "envs", "now", "rep", "health", "work", "inp"}
INP_FIELDS := [?]string{"op", "env", "id", "role", "addr", "reset", "tags", "point", "at"}
CFG_FIELDS := [?]string{"present", "env", "role"}
WORK_FIELDS := [?]string{"task", "history"}
NODE_FIELDS := [?]string{"peer", "id", "role", "addr", "binding", "policy", "cache", "dead", "outbox"}

Action :: struct {
	op, env, id, role, tags: string,
	addr, reset:             bool,
	point, at:               i64,
}

Node :: struct {
	peer:                      bool,
	id, role, binding, policy: string,
	addr, cache:               bool,
	dead, outbox:              i64,
	view:                      string,
}

Expected :: struct {
	present:             bool,
	env, role, rep:      string,
	now:                 i64,
	nodes:               [2]Node,
	task:                string,
	history:             i64,
}

State :: struct {
	root:   [900]u8,
	n:      int,
	rep:    string,
	now:    i64,
	queued: int,
}

inits, steps: int

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

text_field :: proc(r: q.Record, name: string) -> (s: string, err: q.Decode_Error) {
	got, got_err := q.expect_string(q.field_value(r, name))
	if got_err != nil {
		return "", q.in_field(got_err, name)
	}
	// Seeding splices these values into SQL text.
	if strings.index_byte(got, '\'') >= 0 {
		return "", fault("outside the model alphabet")
	}
	return got, nil
}

bool_field :: proc(r: q.Record, name: string) -> (b: bool, err: q.Decode_Error) {
	got, got_err := q.expect_bool(q.field_value(r, name))
	if got_err != nil {
		return false, q.in_field(got_err, name)
	}
	return got, nil
}

int_value :: proc(v: q.Value) -> (x: i64, err: q.Decode_Error) {
	got, got_err := q.expect_int(v, i64)
	if got_err != nil {
		return 0, got_err
	}
	if got < 0 || got > 1_000_000 {
		return 0, fault("outside the model alphabet")
	}
	return got, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	act.op = text_field(inp, "op") or_return
	act.env = text_field(inp, "env") or_return
	act.id = text_field(inp, "id") or_return
	act.role = text_field(inp, "role") or_return
	act.tags = text_field(inp, "tags") or_return
	act.addr = bool_field(inp, "addr") or_return
	act.reset = bool_field(inp, "reset") or_return
	act.point = int_value(q.field_value(inp, "point")) or_return
	act.at = int_value(q.field_value(inp, "at")) or_return
	return act, nil
}

env_index :: proc(key: q.Value) -> (k: int, err: q.Decode_Error) {
	name := q.expect_string(key) or_return
	for env, i in ENVS {
		if env == name {
			return i, nil
		}
	}
	return 0, fault("unknown environment")
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	e.rep = text_field(row, "rep") or_return
	e.now = int_value(q.field_value(row, "now")) or_return
	cfg := q.expect_record(q.field_value(row, "cfg")) or_return
	q.require_exact_fields(cfg, CFG_FIELDS[:]) or_return
	e.present = bool_field(cfg, "present") or_return
	e.env = text_field(cfg, "env") or_return
	e.role = text_field(cfg, "role") or_return
	work := q.expect_record(q.field_value(row, "work")) or_return
	q.require_exact_fields(work, WORK_FIELDS[:]) or_return
	e.task = text_field(work, "task") or_return
	e.history = int_value(q.field_value(work, "history")) or_return
	nodes := q.expect_map(q.field_value(row, "envs")) or_return
	views := q.expect_map(q.field_value(row, "health")) or_return
	if len(nodes) != len(ENVS) || len(views) != len(ENVS) {
		return e, fault("one entry per environment is required")
	}
	for entry in nodes {
		k := env_index(entry.key) or_return
		rec := q.expect_record(entry.value) or_return
		q.require_exact_fields(rec, NODE_FIELDS[:]) or_return
		n := &e.nodes[k]
		n.peer = bool_field(rec, "peer") or_return
		n.id = text_field(rec, "id") or_return
		n.role = text_field(rec, "role") or_return
		n.addr = bool_field(rec, "addr") or_return
		n.binding = text_field(rec, "binding") or_return
		n.policy = text_field(rec, "policy") or_return
		n.cache = bool_field(rec, "cache") or_return
		n.dead = int_value(q.field_value(rec, "dead")) or_return
		n.outbox = int_value(q.field_value(rec, "outbox")) or_return
	}
	for entry in views {
		k := env_index(entry.key) or_return
		e.nodes[k].view = q.expect_string(entry.value) or_return
	}
	return e, nil
}

root_of :: proc(s: ^State) -> string {
	return string(s.root[:s.n])
}

database :: proc(s: ^State) -> cstring {
	return fmt.ctprintf("%s/mesh/mesh.sqlite", root_of(s))
}

// Run one statement on a separate connection and return its first column.
sql :: proc(s: ^State, text: cstring, write: bool) -> (value: string, ok: bool) {
	db: rawptr
	flags: i32 = write ? 0x2 : 0x1
	if sqlite3_open_v2(database(s), &db, flags, nil) != 0 {
		if db != nil {
			_ = sqlite3_close(db)
		}
		return "", false
	}
	defer _ = sqlite3_close(db)
	stmt: rawptr
	if sqlite3_prepare_v2(db, text, -1, &stmt, nil) != 0 {
		return "", false
	}
	defer _ = sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc == 101 {
		return "", true
	}
	if rc != 100 {
		return "", false
	}
	data := sqlite3_column_text(stmt, 0)
	n := int(sqlite3_column_bytes(stmt, 0))
	if data == nil {
		return "", true
	}
	return strings.clone(string(([^]u8)(data)[:n]), context.temp_allocator), true
}

perform :: proc(s: ^State, a: Action) -> bool {
	root := root_of(s)
	role, role_ok := rules.role_parse(a.role)
	refusal := rules.Refusal.None
	err := store.Error.None
	switch a.op {
	case "init", "faultReset":
		if !role_ok {
			return false
		}
		config := store.Config_Input {
			env_id     = a.env,
			role       = role,
			has_listen = role == .Sub,
			listen     = role == .Sub ? "100.64.0.1:1" : "",
			socket     = "/synthetic/tailscaled.sock",
		}
		fail_after(int(a.point))
		refusal, err = store.initialize(root, config, a.reset || a.op == "faultReset")
	case "add", "faultAdd":
		if !role_ok {
			return false
		}
		fail_after(int(a.point))
		refusal, err = store.peer_add(root, a.env, a.id, role, a.addr, "100.64.0.2:1")
	case "remove", "faultRemove":
		fail_after(int(a.point))
		err = store.peer_remove(root, a.env)
	case "policy":
		one := [1]string{"rust"}
		two := [2]string{"rust", "auth:cursor"}
		tags := a.tags == "rust" ? one[:] : two[:]
		refusal, err = store.policy_set(root, a.env, tags)
	case "cache":
		text := fmt.ctprintf(
			`INSERT INTO telemetry_cache VALUES('%s','{{"node_id":"%s","role":"%s","cpu_utilization":0.5,"memory_free_mib":1,"disk_free_mib":1,"active_drones":0,"max_drones":1,"delegatable_tags":[],"capability_tags":[],"toolchains":[],"ai_quotas":[],"workflow_catalog_digest":"","active_tasks":[],"epoch":1}}',1000)`,
			a.env, a.env, a.role,
		)
		_ = sql(s, text, true) or_return
	case "binding":
		_ = sql(s, fmt.ctprintf("INSERT INTO peer_bindings VALUES('%s','%s',NULL)", a.env, a.id), true) or_return
	case "queues":
		s.queued += 1
		_ = sql(s, fmt.ctprintf("INSERT INTO dead_letters VALUES('d%d','%s',x'00')", s.queued, a.env), true) or_return
		_ = sql(s, fmt.ctprintf("INSERT INTO outbox VALUES('o%d','%s',x'00')", s.queued, a.env), true) or_return
	case "task":
		// The tables as meshserve makes them; this package does not import it.
		_ = sql(s, "CREATE TABLE IF NOT EXISTS sub_tasks (task_id TEXT PRIMARY KEY, topic TEXT NOT NULL, payload TEXT NOT NULL, status TEXT NOT NULL, created_at INTEGER NOT NULL)", true) or_return
		_ = sql(s, "CREATE TABLE IF NOT EXISTS sub_runs (task_id TEXT PRIMARY KEY, attempt_id INTEGER NOT NULL, drone_id TEXT NOT NULL, terminal_status TEXT, reason TEXT NOT NULL, output_bytes INTEGER NOT NULL, output_total INTEGER NOT NULL, output_sha256 TEXT NOT NULL, updated_at INTEGER NOT NULL)", true) or_return
		_ = sql(s, fmt.ctprintf("INSERT OR REPLACE INTO sub_tasks VALUES('t1','topic:a','go','%s',1)", a.tags), true) or_return
	case "tick":
		s.now = a.at
	case:
		return false
	}
	fail_after(0)
	s.rep = err == .None ? fmt.tprintf("%v", refusal) : fmt.tprintf("%v", err)
	return true
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != "start" || s.n != 0 {
		return false
	}
	base := replay_base()
	if base == nil {
		return false
	}
	buf: [700]u8
	n := copy(buf[:len(buf) - 1], fmt.tprintf("%s/mesh-replay.XXXXXX", string(base)))
	if posix.mkdtemp(raw_data(buf[:])) == nil {
		return false
	}
	copy(s.root[:], buf[:n])
	s.n = n
	s.now = 1000
	s.rep = "None"
	inits += 1
	return true
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	if s.n == 0 || !perform(s, a) {
		return false
	}
	steps += 1
	return true
}

count :: proc(s: ^State, table, column, env: string) -> (i64, bool) {
	value, ok := sql(s, fmt.ctprintf("SELECT count(*) FROM %s WHERE %s='%s'", table, column, env), false)
	if !ok || len(value) != 1 {
		return 0, false
	}
	return i64(value[0] - '0'), true
}

// The live task and the number of rows kept in history tables.
observe_work :: proc(s: ^State) -> (task: string, history: i64, ok: bool) {
	task = "none"
	live := sql(s, "SELECT count(*) FROM sqlite_master WHERE type='table' AND name='sub_tasks'", false) or_return
	if live == "1" {
		status := sql(s, "SELECT status FROM sub_tasks WHERE task_id='t1'", false) or_return
		if status != "" {task = status}
	}
	for n in 1 ..< 64 {
		present := sql(s, fmt.ctprintf("SELECT count(*) FROM sqlite_master WHERE type='table' AND name='sub_tasks_reset_%d'", n), false) or_return
		if present != "1" {continue}
		rows := sql(s, fmt.ctprintf("SELECT count(*) FROM sub_tasks_reset_%d", n), false) or_return
		if len(rows) != 1 {return task, history, false}
		history += i64(rows[0] - '0')
	}
	return task, history, true
}

// Observe the durable state through readers that do not share the replay input.
observe :: proc(s: ^State) -> (out: Expected, ok: bool) {
	root := root_of(s)
	out.rep = s.rep
	out.now = s.now
	out.task = "none"
	config, found, cerr := store.read_config(root)
	if cerr != .None {
		return out, false
	}
	defer store.config_destroy(&config)
	if found {
		out.present = true
		out.env = strings.clone(config.env_id, context.temp_allocator)
		out.role = rules.role_name(config.role)
	}
	peers, perr := store.read_peers(root)
	if perr != .None {
		return out, false
	}
	defer store.peers_destroy(&peers)
	cached, terr := store.read_telemetry(root, false, "")
	if terr != .None {
		return out, false
	}
	defer store.telemetry_destroy(&cached)

	present: posix.stat_t
	if posix.stat(database(s), &present) == .OK {
		out.task, out.history = observe_work(s) or_return
	}
	for env, i in ENVS {
		n := &out.nodes[i]
		n.view = "unknown"
		for p in peers.rows {
			if p.env_id != env {
				continue
			}
			n.peer = true
			n.id = strings.clone(p.peer_id, context.temp_allocator)
			n.role = rules.role_name(p.role)
			n.addr = p.has_addr
			if p.has_telemetry {
				n.view = rules.health_name(rules.health_of_age(rules.age_ms(s.now, p.received_at_ms)))
			}
		}
		for row in cached.rows {
			n.cache = n.cache || row.node == env
		}
		policy, has_policy, lerr := store.read_policy(root, env)
		if lerr != .None {
			return out, false
		}
		if has_policy {
			n.policy = strings.join(policy.tags[:], ",", context.temp_allocator)
		}
		store.policy_destroy(&policy)
		st: posix.stat_t
		if posix.stat(database(s), &st) == .OK {
			n.binding = sql(s, fmt.ctprintf("SELECT peer_id FROM peer_bindings WHERE env_id='%s'", env), false) or_return
			n.dead = count(s, "dead_letters", "target_env", env) or_return
			n.outbox = count(s, "outbox", "target_env", env) or_return
		}
	}
	return out, true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	got, readable := observe(s)
	ok := q.check_field(diffs, "readable", true, readable)
	ok = q.check_field(diffs, "reply", e.rep, got.rep) && ok
	ok = q.check_field(diffs, "present", e.present, got.present) && ok
	ok = q.check_field(diffs, "env", e.env, got.env) && ok
	ok = q.check_field(diffs, "role", e.role, got.role) && ok
	ok = q.check_field(diffs, "now", e.now, got.now) && ok
	ok = q.check_field(diffs, "task", e.task, got.task) && ok
	ok = q.check_field(diffs, "history", e.history, got.history) && ok
	for env, i in ENVS {
		x, y := e.nodes[i], got.nodes[i]
		ok = q.check_field(diffs, fmt.tprintf("%s.peer", env), x.peer, y.peer) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.id", env), x.id, y.id) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.role", env), x.role, y.role) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.addr", env), x.addr, y.addr) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.binding", env), x.binding, y.binding) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.policy", env), x.policy, y.policy) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.cache", env), x.cache, y.cache) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.dead", env), x.dead, y.dead) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.outbox", env), x.outbox, y.outbox) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.health", env), x.view, y.view) && ok
	}
	return ok
}

// Remove only the names this replay creates.
cleanup :: proc(s: ^State) {
	if s.n == 0 {
		return
	}
	root := root_of(s)
	posix.unlink(database(s))
	posix.unlink(fmt.ctprintf("%s/mesh/mesh.sqlite-journal", root))
	posix.rmdir(fmt.ctprintf("%s/mesh", root))
	posix.rmdir(fmt.ctprintf("%s", root))
	s.n = 0
}

action_name :: proc(a: Action) -> string {
	return a.op
}

main :: proc() {
	when !store.FAULTS {
		fmt.eprintln("meshlocal replay needs -define:MESH_FAULTS=true")
		os.exit(1)
	}
	if code := run_replay(replay_main); code != 0 {os.exit(code)}
}

replay_main :: proc() -> int {
	driver := q.Driver(State, Expected, Action) {
		name            = "meshlocal",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
		cleanup         = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {
		return code
	}
	if inits == 0 || steps == 0 {
		return 1
	}
	return 0
}
