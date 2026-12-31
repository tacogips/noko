// Replays Quint traces of odin/connectors/gmail/model.qnt through the public
// production page decisions and a real private store. Expected values come
// only from the trace. Each step runs page_admit, page_commit and
// store_commit_page,
// then compares the in-memory collection and a fresh reload from the database
// with the model. Run with RAVEN_RUN_DIR naming the private scratch directory.
package main

import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import q "../../../../vendor/raven/quint-odin"
import gm ".."

Action :: struct {
	op:                        string,
	auth, cancel, pgen, pcur:  u64,
	ids:                       []u64, // in the arena of the step
	next:                      u64,
}

// The lists of a decoded Obs are in the arena of the step. Those of an observed
// one belong to Replay_State, from its allocator.
Obs :: struct {
	rows:                  []u64,
	hist:                  []u64,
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
	alloc:  mem.Allocator, // owns cur, durable and prev
}

runs, steps, directories: int

bad :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

num :: proc(r: q.Record, field: string) -> (u64, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), u64)
}

// Decodes into a, the arena of the step. A list that does not decode whole
// gives nothing.
int_list :: proc(r: q.Record, field: string, a: mem.Allocator) -> (out: []u64, err: q.Decode_Error) {
	l := q.expect_list(q.field_value(r, field)) or_return
	made, merr := make([]u64, len(l), a)
	if merr != nil {return nil, bad("no memory for a list")}
	for x, i in l {made[i] = q.expect_int(x, u64) or_return}
	return made, nil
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
	v.ids = int_list(r, "ids", a) or_return
	if v.auth > 3 || v.cancel > 2 || v.pcur > 4 || v.next > 4 {return {}, bad("input outside model")}
	for id in v.ids {
		if id < 1 || id > 4 {return {}, bad("message outside model")}
	}
	return v, nil
}

decode_obs :: proc(row: q.Record, name: string, a: mem.Allocator) -> (m: Obs, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, name)) or_return
	q.require_exact_fields(r, {"rows", "gen", "head", "done", "hist", "calls"}) or_return
	m.rows = int_list(r, "rows", a) or_return
	m.hist = int_list(r, "hist", a) or_return
	m.gen = num(r, "gen") or_return
	m.head = num(r, "head") or_return
	done := q.expect_bool(q.field_value(r, "done")) or_return
	m.done = u64(1) if done else u64(0)
	m.calls = num(r, "calls") or_return
	return m, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	e.cur = decode_obs(row, "cur", a) or_return
	e.prev = decode_obs(row, "prev", a) or_return
	e.status = q.expect_string(q.field_value(row, "status")) or_return
	return e, nil
}

// The parts joined into one string of a, or nothing without memory.
join :: proc(parts: []string, a: mem.Allocator) -> (string, bool) {
	text, err := strings.concatenate(parts, a)
	return text, err == nil
}

// Model identifiers 1 to 4 become m1 to m4 and cursors become c1 to c4.
model_name :: proc(prefix: string, i: u64, a: mem.Allocator) -> (string, bool) {
	number: [20]u8
	return join({prefix, strconv.write_int(number[:], i64(i), 10)}, a)
}

page_destroy :: proc(pg: ^gm.Page, a: mem.Allocator) {
	for it in pg.items {
		delete(it.id, a)
		delete(it.thread, a)
		delete(it.snippet, a)
	}
	delete(pg.items, a)
	delete(pg.cursor, a)
	delete(pg.next, a)
	pg^ = {}
}

// The page of one action, in the order of the trace with its repeats, so that
// the production step sees what the trace lists. Whole, or nothing.
page_build :: proc(action: Action, a: mem.Allocator) -> (gm.Page, bool) {
	items, err := make([]gm.Item, len(action.ids), a)
	if err != nil {return {}, false}
	pg := gm.Page{gen = action.pgen, items = items}
	ok := true
	for id, i in action.ids {
		it := &pg.items[i]
		if ok {it.id, ok = model_name("m", id, a)}
		if ok {it.thread, ok = model_name("t", id, a)}
		if ok {it.snippet, ok = model_name("s", id, a)}
	}
	if ok && action.pcur != 0 {pg.cursor, ok = model_name("c", action.pcur, a)}
	if ok && action.next != 0 {pg.next, ok = model_name("c", action.next, a)}
	if !ok {
		page_destroy(&pg, a)
		return {}, false
	}
	return pg, true
}

// What a step makes of a store commit. An uncertain page may or may not be
// durable, so the replay ends before it uses the store or the collection again.
commit_status :: proc(st: gm.Status, uncertain: bool) -> (status: string, go_on: bool) {
	if uncertain {return "", false}
	return "Ok" if st == .Ok else "Storage", true
}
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

obs_destroy :: proc(o: ^Obs, a: mem.Allocator) {
	delete(o.rows, a)
	delete(o.hist, a)
	o^ = {}
}

// Takes over next and releases what dst held.
obs_replace :: proc(dst: ^Obs, next: Obs, a: mem.Allocator) {
	obs_destroy(dst, a)
	dst^ = next
}

// Both lists or, without memory, nothing.
observe :: proc(c: ^gm.Collection, a: mem.Allocator) -> (m: Obs, ok: bool) {
	rows, rerr := make([]u64, len(c.rows), a)
	if rerr != nil {return {}, false}
	hist, herr := make([]u64, len(c.cursors), a)
	if herr != nil {
		delete(rows, a)
		return {}, false
	}
	for r, i in c.rows {rows[i] = index_of(r.id)}
	for t, i in c.cursors {hist[i] = index_of(t)}
	slice.sort(hist)
	m.rows, m.hist = rows, hist
	m.gen = c.gen
	m.head = index_of(c.cursor)
	m.done = u64(1) if c.done else u64(0)
	m.calls = c.calls
	return m, true
}

clone_obs :: proc(o: Obs, a: mem.Allocator) -> (c: Obs, ok: bool) {
	rows, rerr := slice.clone(o.rows, a)
	if rerr != nil {return {}, false}
	hist, herr := slice.clone(o.hist, a)
	if herr != nil {
		delete(rows, a)
		return {}, false
	}
	c = o
	c.rows, c.hist = rows, hist
	return c, true
}

// Makes the private folder of one run and names its database. Every copy comes
// from s.alloc and is checked before it is used.
scratch :: proc(s: ^Replay_State) -> bool {
	base := replay_base()
	if base == nil || len(string(base)) == 0 {return false}
	directories += 1
	pid, number: [20]u8
	root, rok := join({
		string(base),
		"/gm-replay.",
		strconv.write_int(pid[:], i64(posix.getpid()), 10),
		".",
		strconv.write_int(number[:], i64(directories), 10),
	}, s.alloc)
	if !rok {return false}
	s.root = root
	name, err := strings.clone_to_cstring(s.root, s.alloc)
	if err != nil {return false}
	made := posix.mkdir(name, transmute(posix.mode_t)u16(0o700)) == .OK
	delete(name, s.alloc)
	if !made {return false}
	path, pok := join({s.root, "/gmail.db"}, s.alloc)
	if !pok {return false}
	s.path = path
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

// The run of one trace from nothing. The scratch names and the key are checked
// before the database is opened or a head created.
init_run :: proc(s: ^Replay_State) -> bool {
	if !scratch(s) {return false}
	req, pst := gm.parse({"collect", "--account", "acct1", "--q", "x"})
	if pst != .Ok {return false}
	s.key = gm.collection_key("p1", req, s.alloc)
	if s.key == "" {return false}
	st, ost := gm.store_open(s.path, true)
	if ost != .Ok {return false}
	s.store, s.open = st, true
	if gm.store_create(&s.store, s.key) != .Ok {return false}
	if !reload(s) {return false}
	s.status = "Ok"
	s.cur = observe(&s.c, s.alloc) or_return
	s.durable = clone_obs(s.cur, s.alloc) or_return
	s.prev = clone_obs(s.cur, s.alloc) or_return
	return true
}

// A failed start releases what it had got.
apply_init :: proc(s: ^Replay_State, a: Action) -> bool {
	if a.op != "init" {return false}
	runs += 1
	cleanup(s)
	s^ = {}
	s.alloc = context.allocator
	if !init_run(s) {
		cleanup(s)
		return false
	}
	return true
}

apply_step :: proc(s: ^Replay_State, a: Action) -> bool {
	steps += 1
	prev := clone_obs(s.cur, s.alloc) or_return
	obs_replace(&s.prev, prev, s.alloc)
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
			pg := page_build(a, s.alloc) or_return
			defer page_destroy(&pg, s.alloc)
			before := s.c.gen
			cst := gm.page_commit(&s.c, pg, commit_auth, a.cancel == 2)
			s.status = status_text(cst)
			if cst == .Ok {
				wrote, uncertain := gm.store_commit_page(&s.store, s.key, before, pg, &s.c)
				s.status = commit_status(wrote, uncertain) or_return
			}
		}
	} else {
		return false
	}
	cur := observe(&s.c, s.alloc) or_return
	obs_replace(&s.cur, cur, s.alloc)
	d, found, st := gm.store_load(&s.store, s.key, context.allocator)
	if !found || st != .Ok {return false}
	durable, seen := observe(&d, s.alloc)
	gm.collection_destroy(&d)
	if !seen {return false}
	obs_replace(&s.durable, durable, s.alloc)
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
	obs_destroy(&s.cur, s.alloc)
	obs_destroy(&s.durable, s.alloc)
	obs_destroy(&s.prev, s.alloc)
	if s.loaded {gm.collection_destroy(&s.c)}
	if s.open {gm.store_close(&s.store)}
	delete(s.root, s.alloc)
	delete(s.path, s.alloc)
	delete(s.key, s.alloc)
	s.loaded, s.open = false, false
	s.root, s.path, s.key = "", "", ""
}

// Every non-empty list of the three observations is its own live block of track.
owned :: proc(track: ^mem.Tracking_Allocator, s: ^Replay_State) -> bool {
	lists := [?][]u64{s.cur.rows, s.cur.hist, s.prev.rows, s.prev.hist, s.durable.rows, s.durable.hist}
	for list, i in lists {
		if len(list) == 0 {continue}
		if rawptr(raw_data(list)) not_in track.allocation_map {return false}
		for other in lists[:i] {
			if raw_data(other) == raw_data(list) {return false}
		}
	}
	return true
}

// A list is decoded whole into the given allocator or not at all.
decoder_test :: proc() -> bool {
	refuse :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
		return nil, .Out_Of_Memory
	}
	whole := []q.Value{q.Big_Int("1"), q.Big_Int("2")}
	broken := []q.Value{q.Big_Int("1"), string("two")}
	row := q.Record([]q.Record_Field{{"whole", q.List(whole)}, {"broken", q.List(broken)}, {"other", string("text")}})
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {return false}
	defer virtual.arena_destroy(&arena)
	a := virtual.arena_allocator(&arena)
	good, gerr := int_list(row, "whole", a)
	if gerr != nil || len(good) != 2 || good[0] != 1 || good[1] != 2 {return false}
	for field in ([]string{"broken", "other", "absent"}) {
		out, err := int_list(row, field, a)
		if err == nil || out != nil {return false}
	}
	out, err := int_list(row, "whole", mem.Allocator{procedure = refuse})
	return err != nil && out == nil
}

// Drives two traces with restarts through the production steps, whatever the
// seeded defect, and looks only at who owns the observations.
ownership_test :: proc() -> bool {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	context.allocator = mem.tracking_allocator(&track)
	defer free_all(context.temp_allocator)
	first, second := [?]u64{1, 2}, [?]u64{3}
	initial := Action{op = "init"}
	restart := Action{op = "restart"}
	page_one := Action{op = "page", ids = first[:], next = 1}
	page_two := Action{op = "page", pgen = 1, pcur = 1, ids = second[:]}
	s: Replay_State
	ok := true
	for trace in 0 ..< 2 {
		ok = ok && apply_init(&s, initial) && owned(&track, &s)
		ok = ok && apply_step(&s, page_one) && owned(&track, &s) && len(s.cur.rows) == 2 && len(s.durable.rows) == 2
		ok = ok && apply_step(&s, restart) && owned(&track, &s) && len(s.prev.rows) == 2
		if trace == 0 {ok = ok && apply_step(&s, page_two) && owned(&track, &s) && len(s.cur.rows) == 3}
	}
	cleanup(&s)
	return ok && len(track.allocation_map) == 0 && len(track.bad_free_array) == 0
}

// Refuses one allocation, the one with index at, and passes every other one on.
Refusal :: struct {
	backing:  mem.Allocator,
	at, seen: int,
	hit:      bool,
}

refusing_alloc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	r := (^Refusal)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if size > 0 {
			r.seen += 1
			if r.seen - 1 == r.at {
				r.hit = true
				return nil, .Out_Of_Memory
			}
		}
	}
	return r.backing.procedure(r.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// The setup allocations that come before the database is opened: the folder
// name, its C form, the database path and the key.
SETUP_ALLOCATIONS :: 4

// Refuses each allocation of a start in turn. A refused name or key starts
// nothing, and no refusal leaves a block behind.
setup_test :: proc() -> bool {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	tracked := mem.tracking_allocator(&track)
	defer free_all(context.temp_allocator)
	base := string(replay_base())
	for at in 0 ..< 64 {
		refusal := Refusal{backing = tracked, at = at}
		context.allocator = mem.Allocator{refusing_alloc, &refusal}
		s: Replay_State
		started := apply_init(&s, Action{op = "init"})
		opened := s.open
		cleanup(&s)
		context.allocator = tracked
		if len(track.allocation_map) != 0 || len(track.bad_free_array) != 0 {return false}
		if started {return !refusal.hit && at >= SETUP_ALLOCATIONS}
		if !refusal.hit || opened {return false}
		if at < SETUP_ALLOCATIONS {
			folder := fmt.tprintf("%s/gm-replay.%d.%d", base, posix.getpid(), directories)
			// The folder is made after its two names, the database never.
			if os.exists(folder) != (at >= 2) || os.exists(fmt.tprintf("%s/gmail.db", folder)) {return false}
		}
	}
	return false
}

// A page keeps the repeats of the trace, and a refusal of any of its
// allocations gives no page, commits nothing and leaves no block behind.
page_test :: proc() -> bool {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	tracked := mem.tracking_allocator(&track)
	context.allocator = tracked
	defer free_all(context.temp_allocator)
	ids := [?]u64{2, 1, 2}
	action := Action{op = "page", ids = ids[:], next = 1}
	counting := Refusal{backing = tracked, at = -1}
	pg, ok := page_build(action, mem.Allocator{refusing_alloc, &counting})
	if !ok || len(pg.items) != 3 || pg.gen != 0 || pg.cursor != "" || pg.next != "c1" {return false}
	want := [?]gm.Item{{"m2", "t2", "s2"}, {"m1", "t1", "s1"}, {"m2", "t2", "s2"}}
	for it, i in pg.items {
		if it != want[i] {return false}
	}
	page_destroy(&pg, mem.Allocator{refusing_alloc, &counting})
	// The items, three texts for each and the next cursor.
	if counting.seen != 11 || len(track.allocation_map) != 0 {return false}

	s: Replay_State
	if !apply_init(&s, Action{op = "init"}) {return false}
	defer cleanup(&s)
	held := len(track.allocation_map)
	for at in 0 ..< counting.seen {
		refusal := Refusal{backing = tracked, at = at}
		s.alloc = mem.Allocator{refusing_alloc, &refusal}
		stepped := apply_step(&s, action)
		s.alloc = tracked
		if stepped || !refusal.hit || len(track.allocation_map) != held {return false}
		d, found, st := gm.store_load(&s.store, s.key, context.allocator)
		if !found || st != .Ok {return false}
		unmoved := d.gen == 0 && len(d.rows) == 0
		gm.collection_destroy(&d)
		if !unmoved {return false}
	}
	return len(track.bad_free_array) == 0
}

// An uncertain commit ends the replay, whatever status came with it.
commit_status_test :: proc() -> bool {
	for st in ([]gm.Status{.Ok, .Storage}) {
		if _, go_on := commit_status(st, true); go_on {return false}
	}
	ok, first := commit_status(.Ok, false)
	stale, second := commit_status(.Stale, false)
	return first && second && ok == "Ok" && stale == "Storage"
}

main :: proc() {
	if code := run_replay(replay_main); code != 0 {os.exit(code)}
}

replay_main :: proc() -> int {
	if !setup_test() || !page_test() || !commit_status_test() {
		fmt.eprintln("gmail replay: the setup check failed (it needs RAVEN_RUN_DIR)")
		return 1
	}
	if !decoder_test() || !ownership_test() {
		fmt.eprintln("gmail replay: the ownership check failed (it needs RAVEN_RUN_DIR)")
		return 1
	}
	// The counts below are of the traces alone.
	runs, steps = 0, 0
	fmt.println("gmail replay ownership ok")
	driver := q.Driver(Replay_State, Expected, Action){
		name = "gmail", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {return code}
	// A trace can hold only its first state: the shrinker probes that prefix.
	// The gate requires steps, from the counts printed here.
	if runs == 0 {
		fmt.eprintln("gmail replay: no trace was replayed")
		return 1
	}
	fmt.printfln("gmail replay runs=%d steps=%d", runs, steps)
	return 0
}
