// Replays traces of odin/workboard/board_ops.qnt through the production
// planner and the default SQLite board of a private synthetic home. Expected
// values come only from the trace. Each step reopens the store to publish and
// reopens it again to observe. RAVEN_RUN_DIR names the private scratch
// directory.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import q "../../../vendor/raven/quint-odin"
import wb "../../../odin/workboard"
import localdb "../../../odin/workboard/localdb"
import wp "../../../odin/workplan"

// A well formed identifier that names no row.
ABSENT :: "00000000-0000-7000-8000-000000000000"
TEXT :: 4096

Field :: enum u8 {
	Places,
	Lanes,
	Revs,
	Notes,
}

Expected :: struct {
	ver:     u64,
	fields:  [Field]string,
	res:     string,
	changed: bool,
}

Action :: struct {
	op:               string,
	a, p, lane, rev: u64,
}

Replay_State :: struct {
	home:    [1024]u8,
	home_n:  int,
	ver:     u64,
	text:    [Field][TEXT]u8,
	used:    [Field]int,
	res:     [64]u8,
	res_n:   int,
	changed: bool,
}

runs, steps: int

num :: proc(r: q.Record, field: string) -> (u64, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), u64)
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"cur", "inp", "res", "changed"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "a", "p", "lane", "rev"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.a = num(r, "a") or_return
	v.p = num(r, "p") or_return
	v.lane = num(r, "lane") or_return
	v.rev = num(r, "rev") or_return
	if v.lane >= u64(wb.LANE_COUNT) {return {}, q.Decode_Fault{.Type_Mismatch, "lane outside model", 0}}
	return v, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	w := q.expect_record(q.field_value(row, "cur")) or_return
	q.require_exact_fields(w, {"ver", "places", "lanes", "revs", "notes"}) or_return
	e.ver = num(w, "ver") or_return

	places := strings.builder_make(a)
	for row_value in q.expect_list(q.field_value(w, "places")) or_return {
		strings.write_byte(&places, '[')
		for value in q.expect_list(row_value) or_return {
			place := q.expect_record(value) or_return
			q.require_exact_fields(place, {"parent", "pos", "primary"}) or_return
			parent := num(place, "parent") or_return
			pos := num(place, "pos") or_return
			primary := q.expect_bool(q.field_value(place, "primary")) or_return
			fmt.sbprintf(&places, "%d:%d:%v;", parent, pos, primary)
		}
		strings.write_byte(&places, ']')
	}
	e.fields[.Places] = strings.to_string(places)

	lanes := strings.builder_make(a)
	for value in q.expect_list(q.field_value(w, "lanes")) or_return {
		fmt.sbprintf(&lanes, "%d;", q.expect_int(value, u64) or_return)
	}
	e.fields[.Lanes] = strings.to_string(lanes)

	revs := strings.builder_make(a)
	for value in q.expect_list(q.field_value(w, "revs")) or_return {
		fmt.sbprintf(&revs, "%d;", q.expect_int(value, u64) or_return)
	}
	e.fields[.Revs] = strings.to_string(revs)

	notes := strings.builder_make(a)
	for value in q.expect_list(q.field_value(w, "notes")) or_return {
		note := q.expect_record(value) or_return
		q.require_exact_fields(note, {"owner", "child"}) or_return
		owner := num(note, "owner") or_return
		child := num(note, "child") or_return
		fmt.sbprintf(&notes, "%d:%d;", owner, child)
	}
	e.fields[.Notes] = strings.to_string(notes)

	e.res = q.expect_string(q.field_value(row, "res")) or_return
	e.changed = q.expect_bool(q.field_value(row, "changed")) or_return
	return e, nil
}

home_of :: proc(s: ^Replay_State) -> string {return string(s.home[:s.home_n])}

// Read the committed board through a fresh read only session.
observe :: proc(s: ^Replay_State) -> bool {
	session, oerr := localdb.open(home_of(s), false)
	state: wb.State
	reg: wb.Registry
	if oerr == .Missing {
		state = wb.state_init()
	} else {
		if oerr != .None {return false}
		lerr: localdb.Error
		state, reg, lerr = localdb.load(&session)
		localdb.close(&session)
		if lerr != .None {return false}
	}
	defer {
		wb.state_release(&state)
		wb.registry_release(&reg)
	}
	s.ver = state.version
	builders: [Field]strings.Builder
	for f in Field {builders[f] = strings.builder_from_bytes(s.text[f][:])}
	for &t in state.tasks {
		strings.write_byte(&builders[.Places], '[')
		for i in 0 ..< int(t.count) {
			l := t.locations[i]
			fmt.sbprintf(&builders[.Places], "%d:%d:%v;", u64(l.parent), l.position, l.primary)
		}
		strings.write_byte(&builders[.Places], ']')
		fmt.sbprintf(&builders[.Lanes], "%d;", int(t.status))
		fmt.sbprintf(&builders[.Revs], "%d;", t.revision)
	}
	for c in state.comments {
		fmt.sbprintf(&builders[.Notes], "%d:%d;", u64(c.task), u64(c.promoted))
	}
	for f in Field {s.used[f] = strings.builder_len(builders[f])}
	return true
}

apply_init :: proc(s: ^Replay_State, a: Action) -> bool {
	if a.op != "init" {return false}
	runs += 1
	s^ = {}
	base := replay_base()
	if base == nil || len(string(base)) == 0 {return false}
	path := fmt.bprintf(s.home[:len(s.home) - 1], "%s/board-ops-replay.%d.%d", base, posix.getpid(), runs)
	s.home_n = len(path)
	if posix.mkdir(cstring(&s.home[0]), transmute(posix.mode_t)u16(0o700)) != .OK {return false}
	s.res_n = copy(s.res[:], "None")
	return observe(s)
}

item_text :: proc(reg: ^wb.Registry, n: u64) -> string {
	if n < 1 || n > u64(len(reg.items)) {return ABSENT}
	return wb.public_text(&reg.items[n - 1].public)
}

comment_text :: proc(reg: ^wb.Registry, n: u64) -> string {
	if n < 1 || n > u64(len(reg.comments)) {return ABSENT}
	return wb.public_text(&reg.comments[n - 1].public)
}

apply_step :: proc(s: ^Replay_State, a: Action) -> bool {
	steps += 1
	s.changed = false
	s.res_n = copy(s.res[:], "None")
	if a.op == "reopen" {return observe(s)}

	session, oerr := localdb.open(home_of(s), true)
	if oerr != .None {return false}
	defer localdb.close(&session)
	state, reg, lerr := localdb.load(&session)
	if lerr != .None {return false}
	defer {
		wb.state_release(&state)
		wb.registry_release(&reg)
	}

	// The borrowed identifier text must not move while the edit appends rows.
	id_buf, other_buf: [wb.PUBLIC_ID_BYTES]u8
	id_text := a.op == "promote" ? comment_text(&reg, a.a) : item_text(&reg, a.a)
	other_text := a.op == "comment" ? comment_text(&reg, a.p) : item_text(&reg, a.p)
	id := string(id_buf[:copy(id_buf[:], id_text)])
	other := string(other_buf[:copy(other_buf[:], other_text)])

	req := wp.Public_Request{id = id, kind = .Task, text = "text"}
	switch a.op {
	case "topic": req.action, req.topic, req.has_topic = .Create, "general", true
	case "child": req.action, req.parent, req.has_parent = .Create, other, true
	case "locate": req.action, req.parent, req.has_parent = .Locate, other, true
	case "move": req.action, req.parent, req.has_parent = .Move, other, true
	case "root": req.action, req.root = .Move, true
	case "unlocate": req.action, req.parent, req.has_parent = .Unlocate, other, true
	case "status": req.action, req.status, req.expected = .Status, wb.Status(a.lane), a.rev
	case "comment":
		req.action = .Comment
		if a.p != 0 {req.reply, req.has_reply = other, true}
	case "promote": req.action = .Promote
	case: return false
	}

	stamp := wb.Stamp{now = i64(steps)}
	for &fresh, i in stamp.fresh {
		random: [10]u8
		n := u64(steps) * 2 + u64(i)
		for k in 0 ..< 8 {random[9 - k] = u8(n >> uint(8 * k))}
		fresh = wb.public_make(u64(runs), random)
	}
	result := wp.public_run(&state, &reg, req, true, stamp)
	s.res_n = copy(s.res[:], fmt.tprintf("%v", result.why))
	s.changed = result.why == .None && result.changed
	if s.changed && localdb.commit(&session, &state, &reg) != .None {return false}
	localdb.close(&session)
	return observe(s)
}

compare :: proc(s: ^Replay_State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "res", e.res, string(s.res[:s.res_n]))
	ok = q.check_field(diffs, "changed", e.changed, s.changed) && ok
	ok = q.check_field(diffs, "ver", e.ver, s.ver) && ok
	ok = q.check_field(diffs, "places", e.fields[.Places], string(s.text[.Places][:s.used[.Places]])) && ok
	ok = q.check_field(diffs, "lanes", e.fields[.Lanes], string(s.text[.Lanes][:s.used[.Lanes]])) && ok
	ok = q.check_field(diffs, "revs", e.fields[.Revs], string(s.text[.Revs][:s.used[.Revs]])) && ok
	ok = q.check_field(diffs, "notes", e.fields[.Notes], string(s.text[.Notes][:s.used[.Notes]])) && ok
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

cleanup :: proc(s: ^Replay_State) {s^ = {}}

main :: proc() {
	if code := run_replay(replay_main); code != 0 {os.exit(code)}
}

replay_main :: proc() -> int {
	driver := q.Driver(Replay_State, Expected, Action){
		name = "board-operations", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {return code}
	if runs == 0 || steps == 0 {return 1}
	return 0
}
