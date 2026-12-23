// Replays Quint traces of odin/memoryrecords/model.qnt through the public
// production decisions of odin/memoryrecords. Expected values come only from
// the trace. Run through the Raven runner or directly with trace paths.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import q "../../../vendor/raven/quint-odin"
import mr ".."

MAX_ITEMS :: 8
MAX_REFS :: 128

WORKFLOWS := [3]string{"", "one", "two"}
TAGS := [3]string{"", "red", "blue"}
FILES := [3][1]string{{""}, {"first"}, {"second"}}
TIMES := [4]string{"", "2026-01-01T00:00:01.000000Z", "2026-01-01T00:00:02.000000Z", "2026-01-01T00:00:03.000000Z"}

Action :: struct {
	op:                                             string,
	wf, id, link, mode, files, tm, wt, tag, limit: i64,
}

Item :: struct {
	wf, tm, wt, tag, link, files: i64,
	head:                         mr.Head,
}

Sim :: struct {
	items:   [MAX_ITEMS]Item,
	n:       int,
	refs:    [MAX_REFS]i64,
	nrefs:   int,
	picked:  [MAX_ITEMS]i64,
	npicked: int,
	status:  string,
	started: bool,
}

Expected :: struct {
	items, refs, picked, status: string,
}

runs, steps: int

bad :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

num :: proc(r: q.Record, field: string) -> (i64, q.Decode_Error) {
	v, err := q.expect_int(q.field_value(r, field), u64)
	return i64(v), err
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"db", "inp", "status", "picked"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "wf", "id", "link", "mode", "files", "tm", "wt", "tag", "limit"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.wf = num(r, "wf") or_return
	v.id = num(r, "id") or_return
	v.link = num(r, "link") or_return
	v.mode = num(r, "mode") or_return
	v.files = num(r, "files") or_return
	v.tm = num(r, "tm") or_return
	v.wt = num(r, "wt") or_return
	v.tag = num(r, "tag") or_return
	v.limit = num(r, "limit") or_return
	if v.wf < 0 || v.wf > 2 || v.files < 0 || v.files > 2 || v.tm < 0 || v.tm > 3 || v.tag < 0 || v.tag > 2 || v.mode < 0 || v.mode > MAX_ITEMS {
		return {}, bad("input outside model")
	}
	return v, nil
}

id_text :: proc(v: q.Value, a: mem.Allocator) -> (text: string, err: q.Decode_Error) {
	list := q.expect_list(v) or_return
	parts := make([]string, len(list), a)
	for item, i in list {
		n := q.expect_int(item, u64) or_return
		parts[i] = fmt.aprintf("%d", n, allocator = a)
	}
	text = strings.join(parts, ",", a)
	return text, nil
}

ITEM_FIELDS := [10]string{"id", "wf", "tm", "wt", "tag", "link", "files", "current", "high", "rev"}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	db := q.expect_record(q.field_value(row, "db")) or_return
	q.require_exact_fields(db, {"items", "refs"}) or_return
	items := q.expect_list(q.field_value(db, "items")) or_return
	rows := make([]string, len(items), a)
	for item, i in items {
		r := q.expect_record(item) or_return
		q.require_exact_fields(r, {"id", "wf", "tm", "wt", "tag", "link", "files", "current", "high", "rev"}) or_return
		parts: [10]string
		for field, k in ITEM_FIELDS {
			n := num(r, field) or_return
			parts[k] = fmt.aprintf("%d", n, allocator = a)
		}
		rows[i] = strings.join(parts[:], ":", a)
	}
	e.items = strings.join(rows, ",", a)
	e.refs = id_text(q.field_value(db, "refs"), a) or_return
	e.picked = id_text(q.field_value(row, "picked"), a) or_return
	e.status = q.expect_string(q.field_value(row, "status")) or_return
	return e, nil
}

file_list :: proc(i: i64) -> []string {
	if i == 0 {
		return nil
	}
	return FILES[i][:]
}

file_index :: proc(list: []string) -> i64 {
	if len(list) == 0 {
		return 0
	}
	for i in 1 ..= 2 {
		if list[0] == FILES[i][0] {
			return i64(i)
		}
	}
	return 9
}

apply_init :: proc(s: ^Sim, a: Action) -> bool {
	if a.op != "init" {
		return false
	}
	runs += 1
	s^ = {}
	s.status = "Init"
	s.started = true
	return true
}

present :: proc(s: ^Sim, id: i64) -> bool {
	return id >= 1 && id <= i64(s.n)
}

links :: proc(s: ^Sim, a: Action) -> bool {
	if a.link == 0 {
		return true
	}
	found := present(s, a.link)
	owner := WORKFLOWS[s.items[a.link - 1].wf] if found else ""
	return mr.link_resolves(found, owner, WORKFLOWS[a.wf])
}

refusal :: proc(status: mr.Write_Status) -> string {
	switch status {
	case .Accept:
		return "Ok"
	case .Not_Owner:
		return "Owner"
	case .Bad_Link:
		return "Link"
	case .Exhausted:
		return "Exhausted"
	case .Corrupt:
		return "Corrupt"
	}
	return "Corrupt"
}

save :: proc(s: ^Sim, a: Action) -> bool {
	if a.wf < 1 || a.tm < 1 || s.n >= MAX_ITEMS {
		return false
	}
	id, write := mr.decide_save(i64(s.n), links(s, a))
	if write.status != .Accept {
		s.status = refusal(write.status)
		return true
	}
	if id != i64(s.n + 1) {
		return false
	}
	files := mr.resolve_files(.Replace, nil, file_list(a.files))
	s.items[s.n] = Item{wf = a.wf, tm = a.tm, wt = a.wt, tag = a.tag, link = a.link, files = file_index(files), head = write.head}
	s.n += 1
	s.status = "Ok"
	return true
}

update :: proc(s: ^Sim, a: Action, commits: bool) -> bool {
	if a.wf < 1 || a.mode > 2 {
		return false
	}
	if !present(s, a.id) {
		s.status = "NotFound"
		return true
	}
	old := s.items[a.id - 1]
	owned := mr.owns(WORKFLOWS[old.wf], "", false, WORKFLOWS[a.wf], "", false)
	write := mr.decide_update(old.head, owned, links(s, a))
	if write.status != .Accept {
		s.status = refusal(write.status)
		return true
	}
	if !commits {
		s.status = "RolledBack"
		return true
	}
	next := old
	next.link, next.tag, next.head = a.link, a.tag, write.head
	mode := mr.Files_Mode.Keep if a.mode == 0 else (mr.Files_Mode.Replace if a.mode == 1 else mr.Files_Mode.Clear)
	next.files = file_index(mr.resolve_files(mode, file_list(old.files), file_list(a.files)))
	s.items[a.id - 1] = next
	s.status = "Ok"
	return true
}

query :: proc(s: ^Sim, a: Action) -> bool {
	if a.wf < 1 || a.limit < 1 || a.limit > MAX_ITEMS {
		return false
	}
	// Order the scoped candidates with the production comparison.
	order: [MAX_ITEMS]int
	n := 0
	for i in 0 ..< s.n {
		if s.items[i].wf != a.wf {
			continue
		}
		k := n
		for k > 0 {
			other := s.items[order[k - 1]]
			if !mr.precedes(TIMES[s.items[i].tm], i64(i + 1), TIMES[other.tm], i64(order[k - 1] + 1)) {
				break
			}
			order[k] = order[k - 1]
			k -= 1
		}
		order[k] = i
		n += 1
	}
	want := [1]string{TAGS[a.tag]}
	cmd := mr.Command{limit = int(a.limit), max_payload = mr.MAX_PAYLOAD_BYTES}
	if a.tag != 0 {
		cmd.tags = want[:]
	}
	scan := mr.Scan{max_rows = 3, max_bytes = 10, max_row = 10}
	page: [MAX_ITEMS]i64
	count := 0
	for k := 0; k < n && count < cmd.limit; k += 1 {
		item := s.items[order[k]]
		if !mr.charge(&scan, item.wt) {
			s.status = "Limit"
			return true
		}
		have := [1]string{TAGS[item.tag]}
		switch mr.admit(&cmd, have[:], nil, "null") {
		case .Skip:
			continue
		case .Oversized:
			return false
		case .Select:
		}
		mr.note_selected(&scan, item.wt)
		page[count] = i64(order[k] + 1)
		count += 1
	}
	if s.nrefs + count > MAX_REFS {
		return false
	}
	for i in 0 ..< count {
		s.picked[i] = page[i]
		s.refs[s.nrefs] = page[i]
		s.nrefs += 1
	}
	s.npicked = count
	s.status = "Ok"
	return true
}

apply_step :: proc(s: ^Sim, a: Action) -> bool {
	if !s.started {
		return false
	}
	steps += 1
	s.npicked = 0
	switch a.op {
	case "save":
		return save(s, a)
	case "update":
		return update(s, a, true)
	case "rollback":
		return update(s, a, false)
	case "move":
		// A simulated later head operation. It creates no version.
		if !present(s, a.id) || a.mode < 1 || a.mode > s.items[a.id - 1].head.last {
			s.status = "NotFound"
			return true
		}
		s.items[a.id - 1].head.current = a.mode
		s.status = "Moved"
		return true
	case "query":
		return query(s, a)
	}
	return false
}

ids_text :: proc(list: []i64) -> string {
	parts := make([]string, len(list), context.temp_allocator)
	for v, i in list {
		parts[i] = fmt.tprintf("%d", v)
	}
	return strings.join(parts, ",", context.temp_allocator)
}

compare :: proc(s: ^Sim, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	rows := make([]string, s.n, context.temp_allocator)
	for i in 0 ..< s.n {
		x := s.items[i]
		rows[i] = fmt.tprintf("%d:%d:%d:%d:%d:%d:%d:%d:%d:%d", i + 1, x.wf, x.tm, x.wt, x.tag, x.link, x.files, x.head.current, x.head.last, x.head.revision)
	}
	ok := q.check_field(diffs, "status", e.status, s.status)
	ok = q.check_field(diffs, "items", e.items, strings.join(rows, ",", context.temp_allocator)) && ok
	ok = q.check_field(diffs, "refs", e.refs, ids_text(s.refs[:s.nrefs])) && ok
	ok = q.check_field(diffs, "picked", e.picked, ids_text(s.picked[:s.npicked])) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.op
}

main :: proc() {
	driver := q.Driver(Sim, Expected, Action) {
		name            = "memoryrecords",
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
