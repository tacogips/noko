// Replays Quint traces of odin/connectors/gmail/model.qnt through the public
// production page decisions and a real private store. Expected values come
// only from the trace. Each step runs page_admit, page_commit and store_commit,
// then compares the in-memory collection and a fresh reload from the database
// with the model. Run with RAVEN_RUN_DIR naming the private scratch directory.
package main

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import q "../../../../vendor/raven/quint-odin"
import gm ".."

Action :: struct {
	op:                        string,
	auth, cancel, pgen, pcur:  u64,
	ids:                       [dynamic]u64,
	next:                      u64,
}

Obs :: struct {
	rows:                  [dynamic]u64,
	hist:                  [dynamic]u64,
	gen, head, done, calls: u64,
}

Expected :: struct {
	cur, prev: Obs,
	status:    string,
}

Replay_State :: struct {
	root:   string,
	path:   string,
	key:    string,
	store:  gm.Store,
	open:   bool,
	c:      gm.Collection,
	loaded: bool,
	status: string,
	cur:    Obs,
	durable: Obs,
	prev:   Obs,
}

runs, steps: int

push :: proc(d: ^[dynamic]u64, v: ..u64) {
	if d.allocator.procedure == nil {d.allocator = runtime.heap_allocator()}
	append(d, ..v)
}

bad :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

num :: proc(r: q.Record, field: string) -> (u64, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), u64)
}

int_list :: proc(r: q.Record, field: string) -> (out: [dynamic]u64, err: q.Decode_Error) {
	l := q.expect_list(q.field_value(r, field)) or_return
	for x in l {push(&out, q.expect_int(x, u64) or_return)}
	return out, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"cur", "prev", "inp", "status"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "auth", "cancel", "pgen", "pcur", "ids", "next"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.auth = num(r, "auth") or_return
	v.cancel = num(r, "cancel") or_return
	v.pgen = num(r, "pgen") or_return
	v.pcur = num(r, "pcur") or_return
	v.next = num(r, "next") or_return
	v.ids = int_list(r, "ids") or_return
	if v.auth > 3 || v.cancel > 2 || v.pcur > 4 || v.next > 4 {return {}, bad("input outside model")}
	for id in v.ids {
		if id < 1 || id > 4 {return {}, bad("message outside model")}
	}
	return v, nil
}

decode_obs :: proc(row: q.Record, name: string) -> (m: Obs, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, name)) or_return
	q.require_exact_fields(r, {"rows", "gen", "head", "done", "hist", "calls"}) or_return
	m.rows = int_list(r, "rows") or_return
	m.hist = int_list(r, "hist") or_return
	m.gen = num(r, "gen") or_return
	m.head = num(r, "head") or_return
	done := q.expect_bool(q.field_value(r, "done")) or_return
	m.done = u64(1) if done else u64(0)
	m.calls = num(r, "calls") or_return
	return m, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	e.cur = decode_obs(row, "cur") or_return
	e.prev = decode_obs(row, "prev") or_return
	e.status = q.expect_string(q.field_value(row, "status")) or_return
	return e, nil
}

// Model identifiers 1 to 4 become m1 to m4 and cursors become c1 to c4.
msg_name :: proc(i: u64) -> string {return fmt.tprintf("m%d", i)}
tok_name :: proc(i: u64) -> string {return "" if i == 0 else fmt.tprintf("c%d", i)}
index_of :: proc(s: string) -> u64 {
	if len(s) < 2 {return 0}
	return u64(s[1] - '0')
}

status_text :: proc(st: gm.Status) -> string {
	#partial switch st {
	case .Ok:
		return "Ok"
	case .Denied:
		return "Denied"
	case .Cancelled:
		return "Cancelled"
	case .Complete:
		return "Complete"
	case .Stale:
		return "Stale"
	case .Cycle:
		return "Cycle"
	}
	return "Other"
}

observe :: proc(c: ^gm.Collection) -> (m: Obs) {
	for r in c.rows {push(&m.rows, index_of(r.id))}
	for t in c.cursors {push(&m.hist, index_of(t))}
	slice.sort(m.hist[:])
	m.gen = c.gen
	m.head = index_of(c.cursor)
	m.done = u64(1) if c.done else u64(0)
	m.calls = c.calls
	return
}

clone_obs :: proc(o: Obs) -> (c: Obs) {
	c = o
	c.rows = nil
	c.hist = nil
	push(&c.rows, ..o.rows[:])
	push(&c.hist, ..o.hist[:])
	return
}

scratch :: proc(s: ^Replay_State) -> bool {
	base := posix.getenv("RAVEN_RUN_DIR")
	if base == nil || len(string(base)) == 0 {return false}
	s.root = strings.clone(fmt.tprintf("%s/gm-replay.%d.%d", string(base), posix.getpid(), runs))
	if posix.mkdir(strings.clone_to_cstring(s.root, context.temp_allocator), transmute(posix.mode_t)u16(0o700)) != .OK {return false}
	s.path = strings.clone(fmt.tprintf("%s/gmail.db", s.root))
	return true
}

reload :: proc(s: ^Replay_State) -> bool {
	c, found, st := gm.store_load(&s.store, s.key, context.allocator)
	if !found || st != .Ok {return false}
	if s.loaded {gm.collection_destroy(&s.c)}
	s.c = c
	s.loaded = true
	return true
}

apply_init :: proc(s: ^Replay_State, a: Action) -> bool {
	if a.op != "init" {return false}
	runs += 1
	cleanup(s)
	s^ = {}
	if !scratch(s) {return false}
	req, pst := gm.parse({"collect", "--account", "acct1", "--q", "x"})
	if pst != .Ok {return false}
	s.key = strings.clone(gm.collection_key("p1", req, context.temp_allocator))
	st, ost := gm.store_open(s.path, true)
	if ost != .Ok {return false}
	s.store, s.open = st, true
	if gm.store_create(&s.store, s.key) != .Ok {return false}
	if !reload(s) {return false}
	s.status = "Ok"
	s.cur = observe(&s.c)
	s.durable = clone_obs(s.cur)
	s.prev = clone_obs(s.cur)
	return true
}

apply_step :: proc(s: ^Replay_State, a: Action) -> bool {
	steps += 1
	s.prev = clone_obs(s.cur)
	if a.op == "restart" {
		calls := s.c.calls
		gm.store_close(&s.store)
		st, ost := gm.store_open(s.path, true)
		if ost != .Ok {s.open = false;return false}
		s.store = st
		if !reload(s) {return false}
		s.c.calls = calls
		s.status = "Ok"
	} else if a.op == "page" {
		admit_auth: gm.Authority = .Granted
		commit_auth: gm.Authority = .Granted
		switch a.auth {
		case 1:
			admit_auth = .Denied
		case 2:
			admit_auth = .Expired
		case 3:
			commit_auth = .Expired
		}
		ast := gm.page_admit(&s.c, admit_auth, a.cancel == 1)
		s.status = status_text(ast)
		if ast == .Ok {
			items := make([dynamic]gm.Item, 0, len(a.ids), context.temp_allocator)
			for id in a.ids {
				append(&items, gm.Item{msg_name(id), fmt.tprintf("t%d", id), fmt.tprintf("s%d", id)})
			}
			pg := gm.Page{gen = a.pgen, cursor = tok_name(a.pcur), items = items[:], next = tok_name(a.next)}
			before := s.c.gen
			cst := gm.page_commit(&s.c, pg, commit_auth, a.cancel == 2)
			s.status = status_text(cst)
			if cst == .Ok {
				if gm.store_commit(&s.store, s.key, before, pg, &s.c) != .Ok {s.status = "Storage"}
			}
		}
	} else {
		return false
	}
	s.cur = observe(&s.c)
	d, found, st := gm.store_load(&s.store, s.key, context.allocator)
	if !found || st != .Ok {return false}
	s.durable = observe(&d)
	gm.collection_destroy(&d)
	return true
}

cmp_obs :: proc(diffs: ^[dynamic]q.Field_Diff, label: string, want, got: Obs, calls: bool) -> bool {
	ok := q.check_list(diffs, fmt.tprintf("%s.rows", label), want.rows[:], got.rows[:])
	ok = q.check_list(diffs, fmt.tprintf("%s.hist", label), want.hist[:], got.hist[:]) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.gen", label), want.gen, got.gen) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.head", label), want.head, got.head) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.done", label), want.done, got.done) && ok
	if calls {ok = q.check_field(diffs, fmt.tprintf("%s.calls", label), want.calls, got.calls) && ok}
	return ok
}

compare :: proc(s: ^Replay_State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "status", e.status, s.status)
	ok = cmp_obs(diffs, "cur", e.cur, s.cur, true) && ok
	ok = cmp_obs(diffs, "prev", e.prev, s.prev, true) && ok
	// The reopened database holds exactly the committed prefix.
	ok = cmp_obs(diffs, "durable", e.cur, s.durable, false) && ok
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

cleanup :: proc(s: ^Replay_State) {
	if s.loaded {gm.collection_destroy(&s.c)}
	if s.open {gm.store_close(&s.store)}
	delete(s.root)
	delete(s.path)
	delete(s.key)
	s.loaded, s.open = false, false
	s.root, s.path, s.key = "", "", ""
}

main :: proc() {
	driver := q.Driver(Replay_State, Expected, Action){
		name = "gmail", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	// A trace can hold only its first state: the shrinker probes that prefix.
	// The gate requires steps, from the counts printed here.
	if runs == 0 {
		fmt.eprintln("gmail replay: no trace was replayed")
		os.exit(1)
	}
	fmt.printfln("gmail replay runs=%d steps=%d", runs, steps)
}
