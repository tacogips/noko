// Replay the model's recorded actions through the public production decisions.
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

Input :: struct {
	thread, attempt: int,
	citation: bool,
}
Thread :: struct {
	revision, receipts: i64,
	closed, removed: bool,
}
Attempt :: struct {
	thread, revision, grant, head, start, expiry: i64,
	state: rs.Attempt_State,
}
State :: struct {
	threads: [2]Thread,
	attempts: [3]Attempt,
	grant, head, now: i64,
	outcome: string,
}

STATE_NAMES := [rs.Attempt_State]string{
	.Missing = "missing", .Live = "live", .Published = "published",
	.Cancelled = "cancelled", .Expired = "expired", .Failed = "failed",
}

RUN_KEY :: "run:v1:7:3:0100000000000000000000000000000000000000000000000000000000000000:0200000000000000000000000000000000000000000000000000000000000000"

initial :: proc() -> State {
	s := State{grant = 1, head = 1, now = 1}
	for &a in s.attempts {a.thread = -1}
	return s
}

inputs :: proc(o: json.Object) -> Input {
	thread, attempt := integer(o, "thread"), integer(o, "attempt")
	if thread < 0 || thread >= 2 || attempt < 0 || attempt >= 3 {fail("bad input selectors")}
	return {int(thread), int(attempt), boolean(o, "citation")}
}

apply :: proc(s: ^State, op: string, in_: Input) {
	t, a := &s.threads[in_.thread], &s.attempts[in_.attempt]
	matching := a.thread == i64(in_.thread)
	visible := rs.conversation_visible(true, t.removed)
	s.outcome = "refused"
	switch op {
	case "register":
		if a.state != .Missing || !visible || t.closed || s.grant == 0 {return}
		a^ = {thread = i64(in_.thread), revision = t.revision, grant = s.grant, head = s.head,
			start = s.now, expiry = s.now + 3, state = .Live}
	case "cancel":
		if matching && a.state == .Cancelled {
			s.outcome = "repeat"
			return
		}
		if rs.attempt_decide(a.state, matching, a.start, a.expiry, s.now) != .Proceed {return}
		a.state = .Cancelled
		t.receipts += 1
	case "publish":
		citation := in_.citation ? RUN_KEY : ""
		if t.closed || !visible || a.revision != t.revision ||
		   rs.attempt_publication(a.state, matching, a.start, a.expiry, s.now) != .Proceed ||
		   !rs.run_publication_allowed(s.grant > 0, s.grant == a.grant, s.head == a.head, RUN_KEY, {citation}) {return}
		a.state = .Published
		t.revision += 1
		t.receipts += 1
	case "close":
		if !visible || t.closed {return}
		t.closed = true
		t.revision += 1
		t.receipts += 1
	case "remove":
		if t.removed {
			s.outcome = "repeat"
			return
		}
		active := false
		for row in s.attempts {
			if rs.attempt_decide(row.state, row.thread == i64(in_.thread), row.start, row.expiry, s.now) == .Proceed {
				active = true
			}
		}
		if !rs.conversation_removable(visible, false, active) {return}
		t.removed = true
		t.receipts += 1
	case "tick":
		s.now += 1
		for &row in s.attempts {
			if rs.attempt_decide(row.state, row.thread >= 0, row.start, row.expiry, s.now) == .Expire {row.state = .Expired}
		}
		s.outcome = ""
		return
	case "revoke", "rotate", "change", "reopen":
		switch op {
		case "revoke": s.grant = 0
		case "rotate": s.grant += 2
		case "change": s.head += 1
		}
		s.outcome = ""
		return
	case "reuse":
		// Both thread IDs have existing rows, retained even under a tombstone.
		return
	case:
		fail("bad operation %s", op)
	}
	s.outcome = "done"
}

difference :: proc(s: ^State, expected: json.Object) -> string {
	threads, attempts, visible := array(expected["threads"]), array(expected["attempts"]), array(expected["visible"])
	if len(threads) != len(s.threads) || len(attempts) != len(s.attempts) || len(visible) != len(s.threads) {return "cardinality"}
	if word(expected, "outcome") != s.outcome {return "outcome"}
	if integer(expected, "grant") != s.grant || integer(expected, "evidenceHead") != s.head || integer(expected, "now") != s.now {
		return "environment"
	}
	for value, i in threads {
		o := object(value)
		t := s.threads[i]
		if t != (Thread{integer(o, "revision"), integer(o, "receipts"), boolean(o, "closed"), boolean(o, "removed")}) {return "threads"}
		flag, ok := visible[i].(json.Boolean)
		if !ok || bool(flag) != rs.conversation_visible(true, t.removed) {return "visible"}
	}
	for value, i in attempts {
		o := object(value)
		a := s.attempts[i]
		if a.thread != integer(o, "thread") || a.revision != integer(o, "revision") || a.grant != integer(o, "grant") ||
		   a.head != integer(o, "head") || a.start != integer(o, "start") || a.expiry != integer(o, "end") ||
		   STATE_NAMES[a.state] != word(o, "state") {return "attempts"}
	}
	return ""
}

main :: proc() {
	if len(os.args) < 2 {fail("usage: control_replay TRACE...")}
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
			} else if op != "init" || inputs(object(expected["in_"])) != (Input{citation = true}) {
				fail("missing init in %s", path)
			}
			if field := difference(&actual, expected); field != "" {fail("divergence in %s step %d op %s field %s", path, i, op, field)}
		}
	}
	fmt.println("replayed", len(os.args) - 1, "control traces")
}
