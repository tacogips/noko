package main

// ITF replay for odin/specialist/service.qnt. It keeps its own queue and drives
// the production service steps and lease decision. SPECIALIST_MUTANT=late_mark
// marks the store as seen at the end of a pass, which loses a job that arrived
// during it. unfenced_claim lets a superseded coordinator claim.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import sp ".."

MUTANT :: #config(SPECIALIST_MUTANT, "")

JOBS :: 3

Machine :: struct {
	service: sp.Service,
	change:  i64,
	queued:  [JOBS + 1]bool,
	cursor:  int,
	outcome: string,
	job:     int,
	holder:  int,
	claimer: int,
}

// The look of one pass step: the smallest queued job above the cursor.
look :: proc(m: ^Machine) {
	for j in m.cursor + 1 ..= JOBS {
		if !m.queued[j] {continue}
		m.queued[j] = false
		m.cursor, m.job, m.outcome = j, j, "run"
		return
	}
	sp.service_pass_end(&m.service)
	if MUTANT == "late_mark" {m.service.change = m.change}
	m.outcome = "end"
}

apply_step :: proc(m: ^Machine, op: string, job: int) -> bool {
	switch op {
	case "takeover":
		m.holder, m.job, m.outcome = 2, job, "ok"
	case "claim":
		m.job = job
		// Each takeover raises the generation with the holder, so one fact
		// stands for both.
		same := m.holder == job
		switch {
		case MUTANT != "unfenced_claim" && !sp.lease_hold_admit(same, same):
			m.outcome = "lost"
		case m.claimer != 0:
			m.outcome = "refused"
		case:
			m.claimer, m.outcome = job, "ok"
		}
	case "submit":
		if job < 1 || job > JOBS {return false}
		m.queued[job] = true
		m.change += 1
		m.outcome, m.job = "ok", job
	case "tick":
		m.job = 0
		// The host looks in the iteration that begins a pass. The model counts
		// that look as its own tick, where the service must answer .Continue.
		switch sp.service_step(&m.service, 0, m.change) {
		case .Wait:
			m.outcome = "wait"
		case .Begin:
			m.cursor, m.outcome = 0, "begin"
		case .Continue:
			look(m)
		}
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

members :: proc(value: json.Value) -> (set: [JOBS + 1]bool, ok: bool) {
	object := value.(json.Object) or_return
	items := object["#set"].(json.Array) or_return
	for item in items {
		j := integer(item) or_return
		if j < 1 || j > JOBS {return set, false}
		set[j] = true
	}
	return set, true
}

// The name of the first observable that differs, or "".
difference :: proc(m: ^Machine, state: json.Object) -> (field: string, ok: bool) {
	outcome := state["outcome"].(json.String) or_return
	job := integer(state["job"]) or_return
	queued := members(state["queued"]) or_return
	seen := integer(state["seen"]) or_return
	passing := state["passing"].(json.Boolean) or_return
	cursor := integer(state["cursor"]) or_return
	holder := integer(state["holder"]) or_return
	claimer := integer(state["claimer"]) or_return
	switch {
	case m.outcome != string(outcome):
		return "outcome", true
	case m.job != job:
		return "job", true
	case m.queued != queued:
		return "queued", true
	case m.service.change != i64(seen):
		return "seen", true
	case m.service.passing != bool(passing):
		return "passing", true
	case m.cursor != cursor:
		return "cursor", true
	case m.holder != holder:
		return "holder", true
	case m.claimer != claimer:
		return "claimer", true
	}
	return "", true
}

fail :: proc(code: int, message: string) -> ! {
	fmt.println(message)
	os.exit(code)
}

main :: proc() {
	if len(os.args) != 2 {fail(2, "usage: service_replay TRACE")}
	data, read_error := os.read_entire_file(os.args[1], context.allocator)
	if read_error != nil {fail(2, "DECODE unreadable trace")}
	root, parse_error := json.parse(data)
	if parse_error != .None {fail(2, "DECODE bad JSON")}
	document, is_object := root.(json.Object)
	if !is_object {fail(2, "DECODE no object")}
	states, has_states := document["states"].(json.Array)
	if !has_states || len(states) == 0 {fail(2, "DECODE no states")}
	machine := Machine{outcome = "ok", holder = 1}
	for row, index in states {
		object, row_ok := row.(json.Object)
		if !row_ok {fail(2, "DECODE row")}
		state, state_ok := object["s"].(json.Object)
		if !state_ok {fail(2, "DECODE state")}
		op, op_ok := state["op"].(json.String)
		job, job_ok := integer(state["job"])
		if !op_ok || !job_ok {fail(2, "DECODE fields")}
		if index == 0 {
			if op != "init" {fail(2, "DECODE missing init")}
		} else if !apply_step(&machine, string(op), job) {
			fail(2, "DECODE unknown operation")
		}
		field, read := difference(&machine, state)
		if !read {fail(2, "DECODE fields")}
		if field != "" {fail(1, fmt.tprintf("STATE_MISMATCH step %d field %s", index, field))}
	}
	fmt.println("replay ok", len(states))
}
