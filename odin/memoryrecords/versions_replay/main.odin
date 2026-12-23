// Replays Quint traces of odin/memoryrecords/versions.qnt through the public
// production decisions of odin/memoryrecords. Expected values come only from
// the trace.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import q "../../../vendor/raven/quint-odin"
import mr ".."

MAX_SHOTS :: 16

WORKFLOWS := [3]string{"", "one", "two"}
NODES := [3]string{"", "first", "second"}
BODIES := [4]string{"", "1", "2", "3"}
TAG_NAMES := [2]string{"red", "blue"}
FILE_NAMES := [2]string{"a", "b"}
LINKS := [2]i64{1, 2}

// Bit one is the first tag and bit two the second.
tag_set :: proc(mask: i64) -> []string {
	switch mask {
	case 1:
		return TAG_NAMES[:1]
	case 2:
		return TAG_NAMES[1:]
	case 3:
		return TAG_NAMES[:]
	}
	return nil
}

file_set :: proc(i: i64) -> []string {
	return nil if i == 0 else FILE_NAMES[i - 1:i]
}

link_set :: proc(i: i64) -> []i64 {
	return nil if i == 0 else LINKS[i - 1:i]
}

Request :: struct {
	op:                                                           string,
	id, wf, nd, ver, fence, bound, lim, tags, body, link, files: i64,
	dry:                                                          bool,
}

Shot :: struct {
	v, up:  i64,
	record: mr.Record,
}

Subject :: struct {
	wf, nd: i64,
	head:   mr.Head,
	record: mr.Record,
	shots:  [MAX_SHOTS]Shot,
	n:      int,
}

Sim :: struct {
	subjects: [2]Subject,
	page:     [MAX_SHOTS]i64,
	npage:    int,
	count:    i64,
	status:   string,
	started:  bool,
}

Expected :: struct {
	items, page, status: string,
	count:               i64,
}

runs, steps: int

bad :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

num :: proc(r: q.Record, field: string) -> (i64, q.Decode_Error) {
	v, err := q.expect_int(q.field_value(r, field), u64)
	return i64(v), err
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Request, err: q.Decode_Error) {
	q.require_exact_fields(row, {"db", "req", "status", "page", "count"}) or_return
	r := q.expect_record(q.field_value(row, "req")) or_return
	q.require_exact_fields(r, {"op", "id", "wf", "nd", "ver", "fence", "bound", "lim", "tags", "body", "link", "files", "dry"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.id = num(r, "id") or_return
	v.wf = num(r, "wf") or_return
	v.nd = num(r, "nd") or_return
	v.ver = num(r, "ver") or_return
	v.fence = num(r, "fence") or_return
	v.bound = num(r, "bound") or_return
	v.lim = num(r, "lim") or_return
	v.tags = num(r, "tags") or_return
	v.body = num(r, "body") or_return
	v.link = num(r, "link") or_return
	v.files = num(r, "files") or_return
	v.dry = q.expect_bool(q.field_value(r, "dry")) or_return
	if v.id < 1 || v.id > 2 || v.wf < 0 || v.wf > 2 || v.nd < 0 || v.nd > 2 || v.tags < 0 || v.tags > 3 || v.body < 0 || v.body > 3 || v.link < 0 || v.link > 2 || v.files < 0 || v.files > 2 {
		return {}, bad("request outside model")
	}
	return v, nil
}

FIELDS := [9]string{"wf", "nd", "cur", "last", "rev", "body", "tags", "link", "files"}
SHOT_FIELDS := [6]string{"v", "up", "body", "tags", "link", "files"}

joined :: proc(r: q.Record, names: []string, sep: string, a: mem.Allocator) -> (text: string, err: q.Decode_Error) {
	parts := make([]string, len(names), a)
	for name, i in names {
		n := num(r, name) or_return
		parts[i] = fmt.aprintf("%d", n, allocator = a)
	}
	return strings.join(parts, sep, a), nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	db := q.expect_list(q.field_value(row, "db")) or_return
	rows := make([]string, len(db), a)
	for entry, i in db {
		r := q.expect_record(entry) or_return
		q.require_exact_fields(r, {"wf", "nd", "cur", "last", "rev", "body", "tags", "link", "files", "shots"}) or_return
		head := joined(r, FIELDS[:], ":", a) or_return
		shots := q.expect_list(q.field_value(r, "shots")) or_return
		parts := make([]string, len(shots), a)
		for s, k in shots {
			shot := q.expect_record(s) or_return
			q.require_exact_fields(shot, {"v", "up", "body", "tags", "link", "files"}) or_return
			parts[k] = joined(shot, SHOT_FIELDS[:], ".", a) or_return
		}
		rows[i] = strings.concatenate({head, "|", strings.join(parts, ",", a)}, a)
	}
	e.items = strings.join(rows, ";", a)
	list := q.expect_list(q.field_value(row, "page")) or_return
	pages := make([]string, len(list), a)
	for entry, i in list {
		n := q.expect_int(entry, u64) or_return
		pages[i] = fmt.aprintf("%d", n, allocator = a)
	}
	e.page = strings.join(pages, ",", a)
	e.status = q.expect_string(q.field_value(row, "status")) or_return
	e.count = num(row, "count") or_return
	return e, nil
}

make_record :: proc(id, wf, nd, body, tags, link, files: i64) -> mr.Record {
	return mr.Record {
		id = id,
		memory_id = "m",
		workflow = WORKFLOWS[wf],
		node = NODES[nd],
		has_node = true,
		registered_at = "2026-01-01T00:00:00.000000Z",
		payload = BODIES[body],
		tags = tag_set(tags),
		related = link_set(link),
		files = file_set(files),
	}
}

apply_init :: proc(s: ^Sim, a: Request) -> bool {
	if a.op != "init" {
		return false
	}
	runs += 1
	s^ = {}
	for i in 0 ..< 2 {
		k := i64(i + 1)
		x := &s.subjects[i]
		x.wf, x.nd = k, k
		x.head = {1, 1, 1}
		x.record = make_record(k, k, k, 1, 1, 0, 0)
		x.shots[0] = {v = 1, record = x.record}
		x.n = 1
	}
	s.status = "Init"
	s.started = true
	return true
}

find :: proc(x: ^Subject, version: i64) -> (Shot, bool) {
	for shot in x.shots[:x.n] {
		if shot.v == version {
			return shot, true
		}
	}
	return {}, false
}

append_shot :: proc(x: ^Subject, shot: Shot) -> bool {
	if x.n >= MAX_SHOTS {
		return false
	}
	x.shots[x.n] = shot
	x.n += 1
	return true
}

update :: proc(s: ^Sim, x: ^Subject, a: Request) -> bool {
	owned := mr.owns(x.record.workflow, x.record.node, true, WORKFLOWS[a.wf], "", false)
	linked := a.link == 0 || mr.link_resolves(true, WORKFLOWS[s.subjects[a.link - 1].wf], x.record.workflow)
	write := mr.decide_update(x.head, owned, linked)
	switch write.status {
	case .Not_Owner:
		s.status = "Owner"
		return true
	case .Bad_Link:
		s.status = "Link"
		return true
	case .Exhausted, .Corrupt:
		return false
	case .Accept:
	}
	x.record = make_record(x.record.id, x.wf, x.nd, a.body, a.tags, a.link, a.files)
	x.head = write.head
	s.status = "Ok"
	return append_shot(x, {v = write.head.current, up = write.parent, record = x.record})
}

refusal :: proc(status: mr.Move_Status) -> string {
	switch status {
	case .Accept:
		return "Ok"
	case .Conflict:
		return "Conflict"
	case .Missing:
		return "Missing"
	case .Exhausted:
		return "Exhausted"
	case .Corrupt:
		return "Corrupt"
	}
	return "Corrupt"
}

retire :: proc(s: ^Sim, x: ^Subject, a: Request) -> bool {
	if !mr.scope_matches(x.record, WORKFLOWS[a.wf], NODES[a.nd], tag_set(a.tags)) {
		s.status = "Scope"
		return true
	}
	kept: [MAX_SHOTS]Shot
	n := 0
	for shot in x.shots[:x.n] {
		if mr.retires(shot.v, x.head.current, a.ver) {
			s.count += 1
			continue
		}
		row := shot
		if row.up != 0 && mr.retires(row.up, x.head.current, a.ver) {
			row.up = 0
		}
		kept[n] = row
		n += 1
	}
	if mr.retirement_writes(a.dry) {
		x.shots, x.n = kept, n
	}
	s.status = "Ok"
	return true
}

move :: proc(s: ^Sim, x: ^Subject, a: Request, op: string, commits: bool) -> bool {
	if op != "retire" && a.wf != 0 && !mr.owns(x.record.workflow, x.record.node, true, WORKFLOWS[a.wf], "", false) {
		s.status = "Owner"
		return true
	}
	if status := mr.fence(x.head, a.fence); status != .Accept {
		s.status = refusal(status)
		return true
	}
	if op == "retire" {
		return retire(s, x, a)
	}
	current, found := find(x, x.head.current)
	if !found {
		return false
	}
	decision: mr.Move
	switch op {
	case "undo":
		decision = mr.decide_undo(x.head, a.fence, current.up)
	case "redo":
		best: i64
		for shot in x.shots[:x.n] {
			best = mr.redo_pick(best, shot.v, shot.up, x.head.current)
		}
		decision = mr.decide_redo(x.head, a.fence, best)
	case "restore":
		decision = mr.decide_restore(x.head, a.fence)
	case:
		return false
	}
	if decision.status != .Accept {
		s.status = refusal(decision.status)
		return true
	}
	target, present := find(x, a.ver if op == "restore" else decision.head.current)
	if !present {
		s.status = "Missing"
		return true
	}
	if !commits {
		s.status = "RolledBack"
		return true
	}
	x.record = mr.apply_snapshot(x.record, target.record)
	x.head = decision.head
	s.status = "Ok"
	if op == "restore" {
		return append_shot(x, {v = decision.head.current, up = decision.parent, record = x.record})
	}
	return true
}

apply_step :: proc(s: ^Sim, a: Request) -> bool {
	if !s.started {
		return false
	}
	steps += 1
	s.npage, s.count = 0, 0
	x := &s.subjects[a.id - 1]
	switch a.op {
	case "update":
		return update(s, x, a)
	case "undo", "redo", "restore", "retire":
		return move(s, x, a, a.op, true)
	case "rollback":
		return move(s, x, a, "restore", false)
	case "show":
		if _, found := find(x, a.ver); !found {
			s.status = "Missing"
			return true
		}
		s.page[0], s.npage = a.ver, 1
		s.status = "Ok"
		return true
	case "history":
		#reverse for shot in x.shots[:x.n] {
			if i64(s.npage) < a.lim && mr.history_admits(shot.v, a.bound) {
				s.page[s.npage] = shot.v
				s.npage += 1
			}
		}
		s.status = "Ok"
		return true
	}
	return false
}

// Spell one projection in model terms. Unknown values become 9.
projection :: proc(r: mr.Record) -> (body, tags, link, files: int) {
	body = 9
	for text, i in BODIES {
		if text == r.payload {
			body = i
		}
	}
	for tag in r.tags {
		tags += 1 if tag == TAG_NAMES[0] else (2 if tag == TAG_NAMES[1] else 9)
	}
	if len(r.files) != 0 {
		files = 9
		for name, i in FILE_NAMES {
			if len(r.files) == 1 && r.files[0] == name {
				files = i + 1
			}
		}
	}
	link = 0 if len(r.related) == 0 else int(r.related[0])
	return
}

compare :: proc(s: ^Sim, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	a := context.temp_allocator
	rows: [2]string
	for &x, i in s.subjects {
		parts := make([]string, x.n, a)
		for shot, k in x.shots[:x.n] {
			body, tags, link, files := projection(shot.record)
			parts[k] = fmt.tprintf("%d.%d.%d.%d.%d.%d", shot.v, shot.up, body, tags, link, files)
		}
		body, tags, link, files := projection(x.record)
		rows[i] = fmt.tprintf("%d:%d:%d:%d:%d:%d:%d:%d:%d|%s", x.wf, x.nd, x.head.current, x.head.last, x.head.revision, body, tags, link, files, strings.join(parts, ",", a))
	}
	pages := make([]string, s.npage, a)
	for v, i in s.page[:s.npage] {
		pages[i] = fmt.tprintf("%d", v)
	}
	ok := q.check_field(diffs, "status", e.status, s.status)
	ok = q.check_field(diffs, "items", e.items, strings.join(rows[:], ";", a)) && ok
	ok = q.check_field(diffs, "page", e.page, strings.join(pages, ",", a)) && ok
	ok = q.check_field(diffs, "count", e.count, s.count) && ok
	return ok
}

action_name :: proc(a: Request) -> string {
	return a.op
}

main :: proc() {
	driver := q.Driver(Sim, Expected, Request) {
		name            = "memoryversions",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	if code := q.run_cli(driver); code != 0 {
		os.exit(code)
	}
	if runs == 0 || steps == 0 {
		os.exit(1)
	}
}
