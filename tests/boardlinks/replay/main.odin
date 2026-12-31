// Replays traces of odin/workboard/external.qnt through the production planner,
// a real private store and the production projection. Expected values come only
// from the trace. State is read back through fresh handles. RAVEN_RUN_DIR names
// the private scratch directory.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:sys/posix"
import q "../../../vendor/raven/quint-odin"
import wb "../../../odin/workboard"
import store "../../../odin/workboard/store"
import wp "../../../odin/workplan"
import wv "../../../odin/workview"

Codes :: struct {
	n: int,
	v: [4]u64,
}
Model :: struct {
	ver:       u64,
	st:        [4]u64,
	sec, pend: bool,
	refs:      [4]Codes,
}
Seen :: struct {
	res:     string,
	changed: bool,
	n:       int,
	rows:    [4]u64,
	links:   [4]Codes,
	items:   u64,
}
Action :: struct {
	op:                                                        string,
	slot, topic, kind, tgt, par, filt, grant, late, ver, cut: u64,
}
Expected :: struct {
	cur, prev: Model,
	seen:      Seen,
}
Replay_State :: struct {
	dir:       i32,
	handle:    ^store.Store,
	ids:       [4]wb.Task_ID,
	cur, prev: Model,
	seen:      Seen,
	started:   bool,
}

runs, steps: int

TARGETS := [3]string{"", "alpha", "beta"}

bad :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

num :: proc(r: q.Record, field: string) -> (u64, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), u64)
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"cur", "prev", "inp", "res", "changed", "rows", "links", "items"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "slot", "topic", "kind", "tgt", "par", "filt", "grant", "late", "ver", "cut"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.slot = num(r, "slot") or_return
	v.topic = num(r, "topic") or_return
	v.kind = num(r, "kind") or_return
	v.tgt = num(r, "tgt") or_return
	v.par = num(r, "par") or_return
	v.filt = num(r, "filt") or_return
	v.grant = num(r, "grant") or_return
	v.late = num(r, "late") or_return
	v.ver = num(r, "ver") or_return
	v.cut = num(r, "cut") or_return
	if v.slot > 9 || v.topic > 2 || v.kind > 2 || v.tgt > 2 || v.cut > 7 {return {}, bad("input outside model")}
	return v, nil
}

decode_codes :: proc(value: q.Value) -> (c: Codes, err: q.Decode_Error) {
	list := q.expect_list(value) or_return
	if len(list) > len(c.v) {return {}, bad("too many references")}
	c.n = len(list)
	for x, i in list {c.v[i] = q.expect_int(x, u64) or_return}
	return c, nil
}

decode_model :: proc(row: q.Record, name: string) -> (m: Model, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, name)) or_return
	q.require_exact_fields(r, {"ver", "st", "sec", "refs", "pend"}) or_return
	m.ver = num(r, "ver") or_return
	st := q.expect_list(q.field_value(r, "st")) or_return
	refs := q.expect_list(q.field_value(r, "refs")) or_return
	if len(st) != 4 || len(refs) != 4 {return {}, bad("expected four slots")}
	for x, i in st {m.st[i] = q.expect_int(x, u64) or_return}
	for x, i in refs {m.refs[i] = decode_codes(x) or_return}
	m.sec = q.expect_bool(q.field_value(r, "sec")) or_return
	m.pend = q.expect_bool(q.field_value(r, "pend")) or_return
	return m, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	e.cur = decode_model(row, "cur") or_return
	e.prev = decode_model(row, "prev") or_return
	e.seen.res = q.expect_string(q.field_value(row, "res")) or_return
	e.seen.changed = q.expect_bool(q.field_value(row, "changed")) or_return
	e.seen.items = num(row, "items") or_return
	rows := q.expect_list(q.field_value(row, "rows")) or_return
	links := q.expect_list(q.field_value(row, "links")) or_return
	if len(rows) > 4 || len(links) != len(rows) {return {}, bad("row shape")}
	e.seen.n = len(rows)
	for x, i in rows {e.seen.rows[i] = q.expect_int(x, u64) or_return}
	for x, i in links {e.seen.links[i] = decode_codes(x) or_return}
	return e, nil
}

topic_of :: proc(index: u64) -> wb.Topic_ID {
	t, _ := wb.topic_make(index == 2 ? "topic:beta" : "topic:alpha")
	return t
}

real_id :: proc(s: ^Replay_State, slot: u64) -> wb.Task_ID {
	if slot >= 1 && slot <= 4 {return s.ids[slot - 1]}
	return 999
}

slot_of :: proc(s: ^Replay_State, id: wb.Task_ID) -> u64 {
	for x, i in s.ids {
		if x == id {return u64(i + 1)}
	}
	return 0
}

open_handle :: proc(s: ^Replay_State) -> (^store.Store, bool) {
	h, why := store.open(s.dir)
	return h, why == .None
}

fresh_state :: proc(s: ^Replay_State) -> (st: wb.State, ok: bool) {
	h := open_handle(s) or_return
	defer store.close(h)
	state, why := store.snapshot(h)
	return state, why == .None
}

codes_of :: proc(refs: []wb.External) -> (c: Codes) {
	for e in refs {
		if c.n >= len(c.v) {break}
		code := u64(e.kind) * 10
		for t, i in TARGETS {
			if i > 0 && t == e.target {code += u64(i)}
		}
		c.v[c.n] = code
		c.n += 1
	}
	return
}

observe :: proc(s: ^Replay_State) -> bool {
	st, ok := fresh_state(s)
	if !ok {return false}
	defer wb.state_release(&st)
	m: Model
	m.ver = st.version
	for id, i in s.ids {
		at := wb.find_task(&st, id)
		if at < 0 {return false}
		m.st[i] = u64(st.tasks[at].status)
		m.refs[i] = codes_of(wb.externals_of(&st, id))
	}
	q_at := wb.find_task(&st, s.ids[2])
	m.sec = wb.location_index(&st.tasks[q_at], s.ids[0]) >= 0
	m.pend = s.handle.needs_reload
	s.cur = m
	return true
}

apply_init :: proc(s: ^Replay_State, a: Action) -> bool {
	if a.op != "init" {return false}
	runs += 1
	cleanup(s)
	base := replay_base()
	if base == nil || len(string(base)) == 0 {return false}
	path := fmt.ctprintf("%s/bl-replay.%d.%d", base, posix.getpid(), runs)
	if posix.mkdir(path, transmute(posix.mode_t)u16(0o700)) != .OK {return false}
	s.dir = i32(posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if s.dir < 0 {return false}
	s.handle = open_handle(s) or_return
	one := store.apply(s.handle, 0, wb.Create{topic_of(1), .Task, "parent", 0})
	two := store.apply(s.handle, one.version, wb.Create{topic_of(1), .Task, "child", one.task})
	three := store.apply(s.handle, two.version, wb.Create{topic_of(1), .Task, "sibling", 0})
	four := store.apply(s.handle, three.version, wb.Create{topic_of(2), .Task, "foreign", 0})
	if four.reason != .None {return false}
	s.ids = {one.task, two.task, three.task, four.task}
	s.seen = Seen{res = "Ok"}
	s.started = true
	if !observe(s) {return false}
	s.prev = s.cur
	return true
}

run_link :: proc(s: ^Replay_State, a: Action) -> bool {
	topic := topic_of(a.topic)
	kind: wb.Target_Kind = a.kind == 1 ? .Drone : .Note
	req := wp.External_Link_Req{topic, real_id(s, a.slot), kind, TARGETS[a.tgt]}
	cap := wp.Capability {
		store = true, profile = .Local, target = .Local, write = a.grant != 1,
		op_grant = .Named, op = a.grant == 2 ? wp.Operation.Comment : wp.Operation.Link,
		topic = topic, has_expected = true, expected = a.ver,
	}
	st := fresh_state(s) or_return
	decision := wp.decide(req, cap, wp.facts_of(&st, req))
	wb.state_release(&st)
	#partial switch d in decision {
	case wp.Reject:
		s.seen.res = fmt.tprintf("%v", d.why)
	case wp.Dispatch:
		if a.late == 1 {
			other := open_handle(s) or_return
			defer store.close(other)
			won := store.apply(other, d.expected, wb.Add_Comment{s.ids[0], "competing", 0})
			if won.reason != .None {return false}
		}
		s.handle.cut = int(a.cut)
		r := store.apply(s.handle, d.expected, d.command)
		s.handle.cut = 0
		s.seen.res = r.reason == .None ? "Ok" : fmt.tprintf("%v", r.reason)
		s.seen.changed = r.changed
	case:
		return false
	}
	return true
}

run_list :: proc(s: ^Replay_State, a: Action) -> bool {
	req := wp.Select_Req{topic = topic_of(a.topic), children = a.par == 0}
	if a.par != 0 && a.par != 5 {req.parent = real_id(s, a.par)}
	if a.filt != 0 {req.status = wb.Status(a.filt)}
	st := fresh_state(s) or_return
	defer wb.state_release(&st)
	cap := wp.Capability{store = true, topic = req.topic}
	if _, ok := wp.decide(req, cap, wp.facts_of(&st, req)).(wp.Query); !ok {return false}
	view := wv.project(&st, wv.Query{kind = .List, topic = req.topic, parent = req.parent, children = req.children, filter = req.status})
	defer wv.view_release(&view)
	s.seen.res = fmt.tprintf("%v", view.status)
	if view.status != .Ok {return true}
	if len(view.rows) > 4 {return false}
	s.seen.n = len(view.rows)
	s.seen.items = u64(view.items)
	for row, i in view.rows {
		s.seen.rows[i] = slot_of(s, row.id)
		s.seen.links[i] = codes_of(wv.row_externals(&view, i))
	}
	return true
}

apply_step :: proc(s: ^Replay_State, a: Action) -> bool {
	if !s.started {return false}
	s.prev = s.cur
	s.seen = {}
	switch a.op {
	case "link":
		run_link(s, a) or_return
	case "list":
		run_list(s, a) or_return
	case "reopen":
		store.close(s.handle)
		s.handle = open_handle(s) or_return
		s.seen.res = "Ok"
	case "status", "place", "unplace":
		st := fresh_state(s) or_return
		defer wb.state_release(&st)
		cmd: wb.Command
		if a.op == "status" {
			id := real_id(s, a.slot)
			at := wb.find_task(&st, id)
			if at < 0 {return false}
			to: wb.Status = st.tasks[at].status == .Todo ? .Blocked : .Todo
			cmd = wb.Set_Status{id, to, st.tasks[at].revision}
		} else if a.op == "place" {
			cmd = wb.Locate{s.ids[2], s.ids[0]}
		} else {
			cmd = wb.Unlocate{s.ids[2], s.ids[0]}
		}
		r := store.apply(s.handle, st.version, cmd)
		s.seen.res = r.reason == .None ? "Ok" : fmt.tprintf("%v", r.reason)
		s.seen.changed = r.changed
	case:
		return false
	}
	steps += 1
	return observe(s)
}

cmp_model :: proc(diffs: ^[dynamic]q.Field_Diff, label: string, want, got: Model) -> bool {
	ok := q.check_field(diffs, fmt.tprintf("%s.ver", label), want.ver, got.ver)
	ok = q.check_field(diffs, fmt.tprintf("%s.st", label), want.st, got.st) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.sec", label), want.sec, got.sec) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.refs", label), want.refs, got.refs) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.pend", label), want.pend, got.pend) && ok
	return ok
}

compare :: proc(s: ^Replay_State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "res", e.seen.res, s.seen.res)
	ok = q.check_field(diffs, "changed", e.seen.changed, s.seen.changed) && ok
	ok = q.check_field(diffs, "items", e.seen.items, s.seen.items) && ok
	ok = q.check_field(diffs, "row_count", e.seen.n, s.seen.n) && ok
	ok = q.check_field(diffs, "rows", e.seen.rows, s.seen.rows) && ok
	ok = q.check_field(diffs, "links", e.seen.links, s.seen.links) && ok
	ok = cmp_model(diffs, "cur", e.cur, s.cur) && ok
	ok = cmp_model(diffs, "prev", e.prev, s.prev) && ok
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

cleanup :: proc(s: ^Replay_State) {
	if s.handle != nil {store.close(s.handle)}
	if s.dir > 0 {posix.close(posix.FD(s.dir))}
	s^ = {}
}

main :: proc() {
	if code := run_replay(replay_main); code != 0 {os.exit(code)}
}

replay_main :: proc() -> int {
	driver := q.Driver(Replay_State, Expected, Action){
		name = "board-links", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {return code}
	if runs == 0 {return 1}
	if steps == 0 {
		prefix := os.get_env("NOKO_TEST_REPLAY_PREFIX", context.temp_allocator) == "1"
		if !prefix || len(os.args) != 2 || runs != 1 {return 1}
	}
	return 0
}
