// Replay the model's inputs through the pure production page decisions.
package main

import rs "../../../odin/research"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"

fail :: proc(message: string, args: ..any) -> ! {
	fmt.eprintf(message, ..args)
	fmt.eprintln()
	os.exit(1)
}

number :: proc(v: json.Value) -> i64 {
	object, ok := v.(json.Object)
	if ok {
		text, tok := object["#bigint"].(json.String)
		if tok {
			value, vok := strconv.parse_i64_of_base(string(text), 10)
			if vok {return value}
		}
	}
	fail("bad integer")
}

boolean :: proc(state: json.Object, name: string) -> bool {
	value, ok := state[name].(json.Boolean)
	if !ok {fail("bad boolean %s", name)}
	return bool(value)
}

word :: proc(state: json.Object, name: string) -> string {
	value, ok := state[name].(json.String)
	if !ok {fail("bad string %s", name)}
	return string(value)
}

integer :: proc(state: json.Object, name: string) -> i64 {
	return number(state[name])
}

object :: proc(value: json.Value) -> json.Object {
	result, ok := value.(json.Object)
	if !ok {fail("bad object")}
	return result
}

array :: proc(value: json.Value) -> json.Array {
	result, ok := value.(json.Array)
	if !ok {fail("bad array")}
	return result
}

Row :: struct {
	root, owner, key, time, rev: i64,
	closed, present: bool,
}

Input :: struct {
	root, owner, limit, slot: i64,
	loss: bool,
}

Cursor :: struct {
	root, owner, limit, stamp, key: i64,
}

State :: struct {
	rows: [6]Row,
	stamps: [2]i64,
	saved: Cursor,
	token: rs.Page_Token,
	page: [6]Row,
	count: int,
	result: string,
	next: i64,
}

initial :: proc() -> State {
	return {rows = {
		{1, 2, 1, 10, 0, false, true},
		{1, 1, 2, 10, 0, false, true},
		{1, 2, 2, 10, 0, false, true},
		{1, 1, 3, 10, 0, false, true},
		{1, 1, 4, 10, 0, false, false},
		{2, 1, 2, 10, 0, false, true},
	}}
}

row_from :: proc(row: json.Object) -> Row {
	return {integer(row, "root"), integer(row, "owner"), integer(row, "key"),
		integer(row, "time"), integer(row, "rev"), boolean(row, "closed"), boolean(row, "present")}
}

inputs :: proc(s: json.Object) -> Input {
	return {integer(s, "root"), integer(s, "owner"), integer(s, "limit"),
		integer(s, "slot"), boolean(s, "loss")}
}

cursor_from :: proc(s: json.Object) -> Cursor {
	return {integer(s, "root"), integer(s, "owner"), integer(s, "limit"),
		integer(s, "stamp"), integer(s, "key")}
}

// This model uses a synthetic, injectively encoded snapshot scope. SQLite and
// framing of native snapshots are exercised by the separate native gate.
digest :: proc(c: Cursor) -> rs.Page_Digest {
	packed := [4]u64be{u64be(c.root), u64be(c.owner), u64be(c.limit), u64be(c.stamp)}
	return transmute(rs.Page_Digest)packed
}

key_ref :: proc(key: i64) -> rs.Thread_Ref {
	random: [10]u8
	return rs.thread_ref_v7(u64(key), random)
}

read :: proc(s: ^State, op: string, in_: Input) {
	if in_.root < 1 || in_.root > len(s.stamps) || !rs.page_limit_valid(int(in_.limit)) {
		fail("bad scope inputs")
	}
	anchor: Maybe(rs.Thread_Ref)
	scope := Cursor{root = in_.root, owner = in_.owner, limit = in_.limit, stamp = s.stamps[in_.root - 1]}
	if op == "bad" {
		if _, valid := rs.page_cursor_parse("bad-token"); valid {fail("divergence: accepted malformed cursor")}
		s.result = "malformed"
		return
	}
	if op == "next" {
		cursor, valid := rs.page_cursor_parse(string(s.token[:]))
		present := false
		for row in s.rows {
			present |= row.present && row.root == in_.root && row.owner == in_.owner &&
				key_ref(row.key) == cursor.anchor
		}
		if !valid || !rs.page_scope_matches(cursor, digest(scope), present) {
			s.result = "stale"
			return
		}
		anchor = cursor.anchor
	}

	builder := rs.Page_Builder{owner = u64(in_.owner), last = anchor}
	limited: [6]Row
	for row in s.rows {
		if !row.present || row.root != in_.root || !rs.page_owner_matches(builder.owner, u64(row.owner)) {continue}
		candidate := rs.Page_Row{owner = u64(row.owner), ref = key_ref(row.key),
			status = row.closed ? .Closed : .Open, revision = u64(row.rev)}
		if !rs.page_key_after(&candidate.ref, anchor, true) {continue}
		decision := rs.page_add(&builder, int(in_.limit), &candidate)
		if decision == .Reject {fail("divergence: rejected selected row")}
		if decision == .Lookahead {break}
		limited[builder.count - 1] = {row.root, i64(candidate.owner), row.key, row.time,
			i64(candidate.revision), candidate.status == .Closed, row.present}
	}
	if in_.loss {s.result = "lost"; return}
	s.page, s.count, s.result = limited, builder.count, "ok"
	if key, more := rs.page_next(builder).?; more {
		for row in limited[:s.count] {
			if key_ref(row.key) == key {s.next = row.key}
		}
		scope.key = s.next
		s.saved = scope
		s.token = rs.page_cursor_token({key, digest(scope)})
	}
}

apply :: proc(s: ^State, op: string, in_: Input) {
	s.page, s.count, s.result, s.next = {}, 0, "", 0
	switch op {
	case "reopen":
	case "insert", "revise", "close":
		if in_.slot < 0 || in_.slot >= len(s.rows) {fail("bad slot")}
		row := &s.rows[in_.slot]
		row.present = true
		row.rev += 1
		row.closed |= op == "close"
		s.stamps[row.root - 1] += 1
	case "first", "next", "bad":
		read(s, op, in_)
	case:
		fail("bad operation %s", op)
	}
}

matches :: proc(s: ^State, expected: json.Object) -> bool {
	rows, page, stamps := array(expected["rows"]), array(expected["page"]), array(expected["stamps"])
	if len(rows) != len(s.rows) || len(page) != s.count || len(stamps) != len(s.stamps) ||
	   word(expected, "result") != s.result || integer(expected, "nextKey") != s.next ||
	   cursor_from(object(expected["saved"])) != s.saved {
		return false
	}
	for value, i in rows {if row_from(object(value)) != s.rows[i] {return false}}
	for value, i in page {if row_from(object(value)) != s.page[i] {return false}}
	for value, i in stamps {if number(value) != s.stamps[i] {return false}}
	return true
}

main :: proc() {
	if len(os.args) < 2 {fail("usage: page_replay TRACE...")}
	for path in os.args[1:] {
		data, io_err := os.read_entire_file(path, context.allocator)
		if io_err != nil {fail("cannot read %s", path)}
		defer delete(data)
		tree, json_err := json.parse(data, json.DEFAULT_SPECIFICATION, true)
		if json_err != .None {fail("invalid JSON in %s", path)}
		defer json.destroy_value(tree)
		states := array(object(tree)["states"])
		if len(states) < 2 {fail("missing steps in %s", path)}
		actual := initial()
		for value, i in states {
			expected := object(value)
			op := word(expected, "op")
			if i > 0 {
				apply(&actual, op, inputs(object(expected["in_"])))
			} else if op != "init" {
				fail("missing init in %s", path)
			}
			if !matches(&actual, expected) {fail("divergence in %s step %d op %s", path, i, op)}
		}
	}
	fmt.println("replayed", len(os.args) - 1, "page traces")
}
