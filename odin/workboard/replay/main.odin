// Replays Quint traces of odin/workboard/model.qnt against real on-disk
// stores. Expected values come only from the trace; the implementation is
// driven with typed commands and its results are read back from the files
// through fresh handles. Run with RAVEN_RUN_DIR naming the private scratch
// directory supplied by the Raven child runner.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:sys/posix"
import q "../../../vendor/raven/quint-odin"
import wb ".."
import store "../store"

MLoc :: struct {
	par, pos: u64,
	prim:     bool,
}
MTask :: struct {
	id, topic, status, rev, edit: u64,
	n:                            u64,
	loc:                          [2]MLoc,
}
Model :: struct {
	ver, next:                u64,
	anchor:                   [2]u64,
	t:                        [3]MTask,
	cpresent:                 bool,
	ctask, cpromoted:         u64,
	pend:                     bool,
}
Action :: struct {
	op:                                   string,
	slot, topic, par, tgt, rev, ver, cut: u64,
}
Expected :: struct {
	cur, prev: Model,
	status:    string,
}
Replay_State :: struct {
	dir:       i32,
	handle:    ^store.Store,
	ids:       [4]wb.Task_ID,
	slot_topic: [4]u64,
	cur, prev: Model,
	status:    string,
	started:   bool,
}

runs, steps: int

bad :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

num :: proc(r: q.Record, field: string) -> (u64, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), u64)
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"cur", "prev", "inp", "status"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "slot", "topic", "par", "tgt", "rev", "ver", "cut"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.slot = num(r, "slot") or_return
	v.topic = num(r, "topic") or_return
	v.par = num(r, "par") or_return
	v.tgt = num(r, "tgt") or_return
	v.rev = num(r, "rev") or_return
	v.ver = num(r, "ver") or_return
	v.cut = num(r, "cut") or_return
	if v.slot > 3 || v.topic > 2 || v.par > 3 || v.tgt > 10 || v.cut > 7 {return {}, bad("input outside model")}
	return v, nil
}

decode_model :: proc(row: q.Record, name: string) -> (m: Model, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, name)) or_return
	q.require_exact_fields(r, {"ver", "next", "anchor", "t", "c", "pend"}) or_return
	m.ver = num(r, "ver") or_return
	m.next = num(r, "next") or_return
	anchors := q.expect_list(q.field_value(r, "anchor")) or_return
	if len(anchors) != 2 {return {}, bad("expected two anchors")}
	for x, i in anchors {m.anchor[i] = q.expect_int(x, u64) or_return}
	tasks := q.expect_list(q.field_value(r, "t")) or_return
	if len(tasks) != 3 {return {}, bad("expected three slots")}
	for x, i in tasks {
		tr := q.expect_record(x) or_return
		q.require_exact_fields(tr, {"id", "topic", "status", "rev", "edit", "loc"}) or_return
		t := &m.t[i]
		t.id = num(tr, "id") or_return
		t.topic = num(tr, "topic") or_return
		t.status = num(tr, "status") or_return
		t.rev = num(tr, "rev") or_return
		t.edit = num(tr, "edit") or_return
		locs := q.expect_list(q.field_value(tr, "loc")) or_return
		if len(locs) > 2 {return {}, bad("too many locations")}
		t.n = u64(len(locs))
		for lx, k in locs {
			lr := q.expect_record(lx) or_return
			q.require_exact_fields(lr, {"par", "pos", "prim"}) or_return
			t.loc[k].par = num(lr, "par") or_return
			t.loc[k].pos = num(lr, "pos") or_return
			t.loc[k].prim = q.expect_bool(q.field_value(lr, "prim")) or_return
		}
	}
	c := q.expect_record(q.field_value(r, "c")) or_return
	q.require_exact_fields(c, {"present", "task", "promoted"}) or_return
	m.cpresent = q.expect_bool(q.field_value(c, "present")) or_return
	m.ctask = num(c, "task") or_return
	m.cpromoted = num(c, "promoted") or_return
	m.pend = q.expect_bool(q.field_value(r, "pend")) or_return
	return m, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	e.cur = decode_model(row, "cur") or_return
	e.prev = decode_model(row, "prev") or_return
	e.status = q.expect_string(q.field_value(row, "status")) or_return
	return e, nil
}

TOPICS := [3]string{"", "topic:alpha", "topic:beta"}

scratch_dir :: proc() -> (fd: i32, ok: bool) {
	base := replay_base()
	if base == nil || len(string(base)) == 0 {return -1, false}
	path := fmt.ctprintf("%s/wb-replay.%d.%d", base, posix.getpid(), runs)
	if posix.mkdir(path, transmute(posix.mode_t)u16(0o700)) != .OK {return -1, false}
	fd = i32(posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	return fd, fd >= 0
}

apply_init :: proc(s: ^Replay_State, a: Action) -> bool {
	if a.op != "init" {return false}
	runs += 1
	if s.handle != nil {store.close(s.handle)}
	if s.dir > 0 {posix.close(posix.FD(s.dir))}
	s^ = {}
	fd, ok := scratch_dir()
	if !ok {return false}
	s.dir = fd
	h, why := store.open(fd)
	if why != .None {return false}
	s.handle = h
	s.status = "Ok"
	s.started = true
	if !observe(s) {return false}
	s.prev = s.cur // the model's init sets prev to the blank state too
	return true
}

// Real identifier of a model slot; slots never created map to an absent task.
real_id :: proc(s: ^Replay_State, slot: u64) -> wb.Task_ID {
	if slot >= 1 && slot <= 3 && s.ids[slot] != 0 {return s.ids[slot]}
	return 99
}

topic_of :: proc(index: u64) -> wb.Topic_ID {
	t, _ := wb.topic_make(TOPICS[index])
	return t
}

// Anchor identifier of a topic as stored on disk.
disk_anchor :: proc(st: ^wb.State, topic: u64) -> wb.Task_ID {
	t := topic_of(topic)
	i := wb.anchor_of(st, t)
	if i < 0 {return 0}
	return st.tasks[i].id
}

parent_id :: proc(s: ^Replay_State, st: ^wb.State, slot, par: u64) -> wb.Task_ID {
	if par != 0 {return real_id(s, par)}
	topic := s.slot_topic[slot] if slot >= 1 && slot <= 3 else 0
	if topic == 0 {topic = 1}
	id := disk_anchor(st, topic)
	if id == 0 {return 99}
	return id
}

reason_name :: proc(r: wb.Reason) -> string {
	if r == .None {return "Ok"}
	return fmt.tprintf("%v", r)
}

apply_step :: proc(s: ^Replay_State, a: Action) -> bool {
	if !s.started {return false}
	s.prev = s.cur
	if a.op == "reopen" {
		store.close(s.handle)
		h, why := store.open(s.dir)
		if why != .None {return false}
		s.handle = h
		s.status = "Ok"
		steps += 1
		return observe(s)
	}
	disk, why := fresh_state(s)
	if why != .None {return false}
	defer wb.state_release(&disk)
	id := real_id(s, a.slot)
	cmd: wb.Command
	switch a.op {
	case "create":
		parent: wb.Task_ID
		if a.par != 0 {parent = real_id(s, a.par)}
		cmd = wb.Create{topic_of(a.topic), .Task, "item", parent}
	case "status": cmd = wb.Set_Status{id, wb.Status(a.tgt), a.rev}
	case "move": cmd = wb.Move{id, parent_id(s, &disk, a.slot, a.par)}
	case "unplace": cmd = wb.Move{id, 0}
	case "locate": cmd = wb.Locate{id, parent_id(s, &disk, a.slot, a.par)}
	case "unlocate": cmd = wb.Unlocate{id, parent_id(s, &disk, a.slot, a.par)}
	case "comment": cmd = wb.Add_Comment{id, "note", 0}
	case "promote": cmd = wb.Promote{topic_of(a.topic), id, 1}
	case: return false
	}
	s.handle.cut = int(a.cut)
	r := store.apply(s.handle, a.ver, cmd)
	s.handle.cut = 0
	s.status = reason_name(r.reason)
	if r.reason == .None && r.changed {
		if a.op == "create" {
			s.ids[a.slot] = r.task
			s.slot_topic[a.slot] = a.topic
		} else if a.op == "promote" {
			s.ids[a.tgt] = r.task
			s.slot_topic[a.tgt] = a.topic
		}
	} else if r.reason == .Indeterminate && r.changed {
		// Committed but unacknowledged: the new item is learned from disk.
		learn(s, a)
	}
	steps += 1
	return observe(s)
}

// After an Indeterminate publication the durable image holds the result; adopt
// the identifier of the newest task for create and promote.
learn :: proc(s: ^Replay_State, a: Action) {
	fresh, why := open_fresh(s)
	if why != .None {return}
	defer store.close(fresh)
	st, sw := store.snapshot(fresh)
	if sw != .None {return}
	defer wb.state_release(&st)
	newest := wb.Task_ID(st.next_task - 1)
	if a.op == "create" && newest != 0 {
		s.ids[a.slot] = newest
		s.slot_topic[a.slot] = a.topic
	} else if a.op == "promote" && newest != 0 {
		s.ids[a.tgt] = newest
		s.slot_topic[a.tgt] = a.topic
	}
}

open_fresh :: proc(s: ^Replay_State) -> (^store.Store, wb.Reason) {
	return store.open(s.dir)
}

// The committed image through an independent handle; the long-lived handle's
// pending-reload state is untouched.
fresh_state :: proc(s: ^Replay_State) -> (wb.State, wb.Reason) {
	h, why := open_fresh(s)
	if why != .None {return {}, why}
	defer store.close(h)
	return store.snapshot(h)
}

slot_of :: proc(s: ^Replay_State, id: wb.Task_ID) -> u64 {
	for slot in 1 ..= 3 {
		if s.ids[slot] == id && id != 0 {return u64(slot)}
	}
	return 99
}

// Build the observed model from the committed files through a fresh handle.
observe :: proc(s: ^Replay_State) -> bool {
	fresh, why := open_fresh(s)
	if why != .None {return false}
	defer store.close(fresh)
	st, sw := store.snapshot(fresh)
	if sw != .None {return false}
	defer wb.state_release(&st)
	m: Model
	m.ver, m.next = st.version, st.next_task
	for topic in 1 ..= 2 {m.anchor[topic - 1] = u64(disk_anchor(&st, u64(topic)))}
	for slot in 1 ..= 3 {
		id := s.ids[slot]
		if id == 0 {continue}
		i := wb.find_task(&st, id)
		if i < 0 {return false}
		t := &st.tasks[i]
		mt := &m.t[slot - 1]
		mt.id, mt.status, mt.rev, mt.edit, mt.n = u64(t.id), u64(t.status), t.revision, t.edit_version, u64(t.count)
		mt.topic = 1 if t.topic == topic_of(1) else 2
		for k in 0 ..< int(t.count) {
			l := t.locations[k]
			par: u64 = 99
			if pi := wb.find_task(&st, l.parent); pi >= 0 {
				if st.tasks[pi].kind == .Topic {par = 0} else {par = slot_of(s, l.parent)}
			}
			mt.loc[k] = MLoc{par, l.position, l.primary}
		}
	}
	if len(st.comments) > 0 {
		m.cpresent = true
		m.ctask = slot_of(s, st.comments[0].task)
		if st.comments[0].promoted != 0 {m.cpromoted = slot_of(s, st.comments[0].promoted)}
	}
	m.pend = s.handle.needs_reload
	s.cur = m
	return true
}

cmp_model :: proc(diffs: ^[dynamic]q.Field_Diff, label: string, want, got: Model) -> bool {
	ok := q.check_field(diffs, fmt.tprintf("%s.ver", label), want.ver, got.ver)
	ok = q.check_field(diffs, fmt.tprintf("%s.next", label), want.next, got.next) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.anchor", label), want.anchor, got.anchor) && ok
	for i in 0 ..< 3 {
		w, g := want.t[i], got.t[i]
		ok = q.check_field(diffs, fmt.tprintf("%s.t%d.id", label, i + 1), w.id, g.id) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.t%d.topic", label, i + 1), w.topic, g.topic) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.t%d.status", label, i + 1), w.status, g.status) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.t%d.rev", label, i + 1), w.rev, g.rev) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.t%d.edit", label, i + 1), w.edit, g.edit) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.t%d.loc", label, i + 1), w.loc, g.loc) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.t%d.n", label, i + 1), w.n, g.n) && ok
	}
	ok = q.check_field(diffs, fmt.tprintf("%s.comment", label), [3]u64{u64(want.cpresent ? 1 : 0), want.ctask, want.cpromoted}, [3]u64{u64(got.cpresent ? 1 : 0), got.ctask, got.cpromoted}) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.pend", label), want.pend, got.pend) && ok
	return ok
}

// ---- Independent ordering oracle, computed from the expected model only ----

Slot_Row :: struct {
	id, pos, edit: u64,
}

// Children of a parent, by model slot (0 is the topic anchor of `topic`).
oracle_children :: proc(m: Model, topic, par: u64) -> [dynamic]u64 {
	rows := make([dynamic]Slot_Row, context.temp_allocator)
	for t in m.t {
		if t.id == 0 || t.topic != topic {continue}
		for k in 0 ..< int(t.n) {
			if t.loc[k].par == par {append(&rows, Slot_Row{t.id, t.loc[k].pos, t.edit})}
		}
	}
	slice.sort_by(rows[:], proc(a, b: Slot_Row) -> bool {
		if a.pos != b.pos {return a.pos < b.pos}
		if a.edit != b.edit {return a.edit > b.edit}
		return a.id < b.id
	})
	ids := make([dynamic]u64, context.temp_allocator)
	for r in rows {append(&ids, r.id)}
	return ids
}

slot_for :: proc(m: Model, id: u64) -> int {
	for t, i in m.t {
		if t.id == id && id != 0 {return i + 1}
	}
	return 0
}

// Grouped lanes: roots by identifier, siblings by placement order, preorder.
oracle_lane :: proc(m: Model, topic, lane: u64, out: ^[dynamic]u64) {
	in_lane :: proc(model: Model, idx: int, tp, ln: u64) -> bool {
		task := model.t[idx - 1]
		return task.id != 0 && task.topic == tp && task.status == ln
	}
	primary_parent :: proc(task: MTask) -> (par: u64, has: bool) {
		for k in 0 ..< int(task.n) {
			if task.loc[k].prim {return task.loc[k].par, true}
		}
		return 0, false
	}
	visit :: proc(model: Model, idx: int, depth: int, tp, ln: u64, rows: ^[dynamic]u64) {
		append(rows, model.t[idx - 1].id * 100 + u64(depth))
		kids := make([dynamic]Slot_Row, context.temp_allocator)
		for other in 1 ..= 3 {
			if !in_lane(model, other, tp, ln) {continue}
			cand := model.t[other - 1]
			for k in 0 ..< int(cand.n) {
				if cand.loc[k].prim && int(cand.loc[k].par) == idx {append(&kids, Slot_Row{cand.id, cand.loc[k].pos, cand.edit})}
			}
		}
		slice.sort_by(kids[:], proc(a, b: Slot_Row) -> bool {
			if a.pos != b.pos {return a.pos < b.pos}
			if a.edit != b.edit {return a.edit > b.edit}
			return a.id < b.id
		})
		for kid in kids {visit(model, slot_for(model, kid.id), depth + 1, tp, ln, rows)}
	}
	roots := make([dynamic]u64, context.temp_allocator)
	for slot in 1 ..= 3 {
		if !in_lane(m, slot, topic, lane) {continue}
		par, has := primary_parent(m.t[slot - 1])
		is_root := !has || par == 0 || !in_lane(m, int(par), topic, lane)
		if is_root {append(&roots, m.t[slot - 1].id)}
	}
	slice.sort(roots[:])
	for id in roots {visit(m, slot_for(m, id), 0, topic, lane, out)}
}

compare_order :: proc(s: ^Replay_State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	fresh, why := open_fresh(s)
	if why != .None {return q.check_field(diffs, "order.open", 0, 1)}
	defer store.close(fresh)
	ok := true
	for topic in u64(1) ..= 2 {
		anchor := e.cur.anchor[topic - 1]
		if anchor == 0 {continue}
		parents := [4]u64{0, 1, 2, 3}
		for par in parents {
			parent_id: u64 = anchor
			if par != 0 {
				if e.cur.t[par - 1].id == 0 || e.cur.t[par - 1].topic != topic {continue}
				parent_id = e.cur.t[par - 1].id
			}
			want := oracle_children(e.cur, topic, par)
			reply := store.read(fresh, store.Children_Query{wb.Task_ID(parent_id)})
			got := make([dynamic]u64, context.temp_allocator)
			for r in reply.rows.rows {append(&got, u64(r.id))}
			ok = q.check_list(diffs, fmt.tprintf("order.children.%d", parent_id), want[:], got[:]) && ok
			ok = q.check_field(diffs, fmt.tprintf("order.reason.%d", parent_id), 0, int(reply.reason)) && ok
			store.reply_release(&reply)
		}
		lane_want := make([dynamic]u64, context.temp_allocator)
		for lane in u64(0) ..= 10 {oracle_lane(e.cur, topic, lane, &lane_want)}
		lane_reply := store.read(fresh, store.Lanes_Query{topic_of(topic)})
		lane_got := make([dynamic]u64, context.temp_allocator)
		for row in lane_reply.rows.rows {append(&lane_got, u64(row.id) * 100 + u64(row.depth))}
		ok = q.check_list(diffs, fmt.tprintf("order.lanes.%d", topic), lane_want[:], lane_got[:]) && ok
		store.reply_release(&lane_reply)
	}
	return ok
}

compare :: proc(s: ^Replay_State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "status", e.status, s.status)
	ok = cmp_model(diffs, "cur", e.cur, s.cur) && ok
	ok = cmp_model(diffs, "prev", e.prev, s.prev) && ok
	ok = compare_order(s, e, diffs) && ok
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
		name = "workboard", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {return code}
	if runs == 0 || steps == 0 {return 1}
	return 0
}
