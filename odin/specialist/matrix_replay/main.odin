package main

// ITF replay for odin/specialist/matrix.qnt. It keeps its own position, jobs and
// send, and takes every decision from the production procedures.
// SPECIALIST_MUTANT=blind_position ignores whether the position is the one of the
// request, so a page of a moved position is accepted.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import sp ".."

MUTANT :: #config(SPECIALIST_MUTANT, "")

EVENTS :: 3
TXN :: 1

State_Name :: enum {
	Pending,
	Delivering,
	Retry,
	Delivered,
	Permanent,
	Uncertain,
}

STATE_NAMES := [State_Name]string {
	.Pending    = "pending",
	.Delivering = "delivering",
	.Retry      = "retry",
	.Delivered  = "delivered",
	.Permanent  = "permanent",
	.Uncertain  = "uncertain",
}

Machine :: struct {
	events:                          int,
	position, start:                 int,
	fetched:                         bool,
	fetched_old, fetched_new:        int,
	runs:                            [EVENTS + 1]int,
	state:                           State_Name,
	generation, attempt, old:        int,
	stale, crashed:                  bool,
	posted:                          bool,
	first, latched, expired:         bool,
	outcome:                         string,
}

initial :: proc() -> Machine {
	return Machine{position = -1, start = -1, fetched_old = -1, fetched_new = -1, outcome = "ok"}
}

drop_page :: proc(m: ^Machine) {
	m.fetched, m.fetched_old, m.fetched_new = false, -1, -1
}

// The first page stores the position only.
apply_page :: proc(m: ^Machine, from, to: int) {
	if from < 0 {
		m.start = to
	} else {
		for e in max(from + 1, 1) ..= min(to, EVENTS) {
			if m.runs[e] == 0 {m.runs[e] = 1}
		}
	}
	m.position = to
}

admitted :: proc(m: ^Machine) -> bool {
	has_now, had_then := m.position >= 0, m.fetched_old >= 0
	equal := m.position == m.fetched_old
	if MUTANT == "blind_position" {equal = true}
	return sp.matrix_page_admit(has_now, had_then, equal)
}

age_of :: proc(m: ^Machine) -> i64 {
	return sp.RESEND_WINDOW_S if m.expired else 0
}

parse_outcome :: proc(text: string) -> (sp.Send_Outcome, bool) {
	switch text {
	case "Sent":
		return .Sent, true
	case "Retry":
		return .Retry, true
	case "Refused":
		return .Refused, true
	case "Halt":
		return .Halt, true
	case "Unknown":
		return .Unknown, true
	}
	return .Sent, false
}

begin_send :: proc(m: ^Machine) {
	superseded := m.state == .Delivering
	if !sp.matrix_send_admit(m.first, age_of(m)) {
		m.state, m.outcome = .Uncertain, "expired"
		m.first, m.latched, m.expired, m.stale, m.crashed = false, false, false, false, false
		m.attempt, m.old = 0, 0
		return
	}
	m.old = m.attempt if superseded && !m.crashed else 0
	m.state, m.outcome = .Delivering, "started"
	m.generation += 1
	m.attempt = m.generation
	m.stale, m.crashed = false, false
	m.latched = m.first
	if !m.first {m.expired = false}
	m.first = true
}

settle_send :: proc(m: ^Machine, outcome: sp.Send_Outcome) {
	if !sp.matrix_settle_admit(m.state == .Delivering, m.attempt == m.generation) {
		m.outcome = "fenced"
		return
	}
	next, keep := sp.matrix_send_next(outcome, age_of(m), m.latched)
	switch next {
	case .Delivered:
		m.state = .Delivered
	case .Retry:
		m.state = .Retry
	case .Permanent:
		m.state = .Permanent
	case .Uncertain:
		m.state = .Uncertain
	}
	m.outcome = STATE_NAMES[m.state]
	m.stale, m.crashed = false, false
	m.first = keep
	if !keep {m.latched, m.expired = false, false}
}

apply_step :: proc(m: ^Machine, op, arg: string, posts: bool) -> bool {
	m.outcome = "ok"
	switch op {
	case "arrive":
		m.events += 1
	case "fetch":
		m.fetched, m.fetched_old, m.fetched_new = true, m.position, m.events
	case "accept":
		if !m.fetched {return false}
		ok := admitted(m)
		if ok {apply_page(m, m.fetched_old, m.fetched_new)}
		m.outcome = "accepted" if ok else "conflict"
		drop_page(m)
	case "rival_accept":
		apply_page(m, m.position, m.events)
		m.outcome = "accepted"
	case "crash":
		drop_page(m)
		if m.state == .Delivering {
			m.stale, m.crashed = true, true
			m.posted ||= posts
		}
	case "begin":
		begin_send(m)
	case "settle":
		outcome := parse_outcome(arg) or_return
		m.posted ||= posts
		settle_send(m, outcome)
	case "late_settle":
		outcome := parse_outcome(arg) or_return
		m.posted ||= posts
		// The superseded attempt carries its old generation.
		if sp.matrix_settle_admit(m.state == .Delivering, m.old == m.generation) {
			settle_send(m, outcome)
		} else {
			m.outcome = "fenced"
		}
		m.old = 0
	case "stale":
		m.stale = true
		m.posted ||= posts
	case "expire":
		if m.first {m.expired = true}
	case:
		return false
	}
	return true
}

integer :: proc(value: json.Value) -> (number: int, ok: bool) {
	#partial switch v in value {
	case json.Integer:
		return int(v), true
	case json.Float:
		return int(v), true
	case json.Object:
		digits := v["#bigint"].(json.String) or_return
		return strconv.parse_int(string(digits))
	}
	return 0, false
}

flag :: proc(object: json.Object, name: string) -> (bool, bool) {
	value, ok := object[name].(json.Boolean)
	return bool(value), ok
}

text_of :: proc(object: json.Object, name: string) -> (string, bool) {
	value, ok := object[name].(json.String)
	return string(value), ok
}

runs_of :: proc(value: json.Value) -> (runs: [EVENTS + 1]int, ok: bool) {
	object := value.(json.Object) or_return
	pairs := object["#map"].(json.Array) or_return
	for pair in pairs {
		items := pair.(json.Array) or_return
		if len(items) != 2 {return runs, false}
		key := integer(items[0]) or_return
		count := integer(items[1]) or_return
		if key < 1 || key > EVENTS {return runs, false}
		runs[key] = count
	}
	return runs, true
}

posted_of :: proc(value: json.Value) -> (posted: bool, ok: bool) {
	object := value.(json.Object) or_return
	items := object["#set"].(json.Array) or_return
	if len(items) == 0 {return false, true}
	if len(items) != 1 {return false, false}
	txn := integer(items[0]) or_return
	return true, txn == TXN
}

// The name of the first observable that differs, or "".
difference :: proc(m: ^Machine, state: json.Object) -> (field: string, ok: bool) {
	outcome := text_of(state, "outcome") or_return
	events := integer(state["events"]) or_return
	position := integer(state["position"]) or_return
	start := integer(state["start"]) or_return
	fetched := state["fetched"].(json.Object) or_return
	open := flag(fetched, "open") or_return
	old := integer(fetched["old"]) or_return
	new := integer(fetched["new"]) or_return
	runs := runs_of(state["runs"]) or_return
	send := state["send"].(json.Object) or_return
	status := text_of(send, "state") or_return
	generation := integer(send["generation"]) or_return
	attempt := integer(send["attempt"]) or_return
	superseded := integer(send["old"]) or_return
	stale := flag(send, "stale") or_return
	crashed := flag(send, "crashed") or_return
	posted := posted_of(send["posted"]) or_return
	first := flag(send, "first") or_return
	latched := flag(send, "latched") or_return
	expired := flag(send, "expired") or_return
	switch {
	case m.outcome != outcome:
		return "outcome", true
	case m.events != events:
		return "events", true
	case m.position != position:
		return "position", true
	case m.start != start:
		return "start", true
	case m.fetched != open || m.fetched_old != old || m.fetched_new != new:
		return "fetched", true
	case m.runs != runs:
		return "runs", true
	case STATE_NAMES[m.state] != status:
		return "state", true
	case m.generation != generation:
		return "generation", true
	case m.attempt != attempt:
		return "attempt", true
	case m.old != superseded:
		return "old", true
	case m.stale != stale || m.crashed != crashed:
		return "stale", true
	case m.posted != posted:
		return "posted", true
	case m.first != first:
		return "first", true
	case m.latched != latched:
		return "latched", true
	case m.expired != expired:
		return "expired", true
	}
	return "", true
}

fail :: proc(code: int, message: string) -> ! {
	fmt.println(message)
	os.exit(code)
}

main :: proc() {
	if len(os.args) != 2 {fail(2, "usage: matrix_replay TRACE")}
	data, read_error := os.read_entire_file(os.args[1], context.allocator)
	if read_error != nil {fail(2, "DECODE unreadable trace")}
	root, parse_error := json.parse(data)
	if parse_error != .None {fail(2, "DECODE bad JSON")}
	document, is_object := root.(json.Object)
	if !is_object {fail(2, "DECODE no object")}
	states, has_states := document["states"].(json.Array)
	if !has_states || len(states) == 0 {fail(2, "DECODE no states")}
	machine := initial()
	for row, index in states {
		object, row_ok := row.(json.Object)
		if !row_ok {fail(2, "DECODE row")}
		state, state_ok := object["s"].(json.Object)
		if !state_ok {fail(2, "DECODE state")}
		op, op_ok := text_of(state, "op")
		arg, arg_ok := text_of(state, "arg")
		posts, posts_ok := flag(state, "posts")
		if !op_ok || !arg_ok || !posts_ok {fail(2, "DECODE fields")}
		if index == 0 {
			if op != "init" {fail(2, "DECODE missing init")}
		} else if !apply_step(&machine, op, arg, posts) {
			fail(2, "DECODE unknown operation")
		}
		field, read := difference(&machine, state)
		if !read {fail(2, "DECODE fields")}
		if field != "" {fail(1, fmt.tprintf("STATE_MISMATCH step %d field %s", index, field))}
	}
	fmt.println("replay ok", len(states))
}
