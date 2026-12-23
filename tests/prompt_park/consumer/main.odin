package main

// External consumer of the parked retry transition through the public API. One
// run repairs and completes, one is stopped while parked, then a restart
// rebuilds the head from its records without gaining a launch right.

import "core:fmt"
import fr "../../../odin/flowrun"
import rs "../../../odin/runstate"

PLAN :: `{"format":"noko-local-v1","id":"repair","entryStepId":"start",
"nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"}],
"steps":[{"id":"start","nodeId":"seed"},{"id":"work","nodeId":"ag"}],
"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"work"}}]}`

Run :: struct {
	plan: ^fr.Plan,
	header: rs.Header,
	head, scratch: ^rs.Workspace,
	records: [16]rs.Record,
	payloads: [16]string,
	n, cursor: int,
}

// A host swaps only after its store acknowledges the record.
commit :: proc(r: ^Run, event: rs.Event, payload := "") -> rs.Record {
	c := rs.Command{event = event, payload = transmute([]u8)payload}
	d := rs.prepare(r.head, r.plan, r.header.identity, rs.head_revision(r.head), {now_ms = 5}, c, r.scratch)
	assert(d.status == .Prepared)
	r.records[r.n], r.payloads[r.n] = d.record, payload
	r.n += 1
	r.head, r.scratch = r.scratch, r.head
	return d.record
}

read :: proc(ctx: rawptr) -> (rs.Record, []u8, rs.Read_Status) {
	r := (^Run)(ctx)
	if r.cursor == r.n {return {}, nil, .End}
	i := r.cursor
	r.cursor += 1
	return r.records[i], transmute([]u8)r.payloads[i], .Next
}

park :: proc(r: ^Run) -> rs.Key {
	assert(rs.create(r.head, r.plan, r.header))
	r.n, r.cursor = 0, 0
	// An agent cannot be the entry step, so settle the literal seed first.
	seed := commit(r, {op = .Reserve}).issued[0]
	commit(r, {op = .Dispatch, key = seed})
	commit(r, {op = .Complete, key = seed, outcome = .Success})
	key := commit(r, {op = .Reserve}).issued[0]
	commit(r, {op = .Dispatch, key = key})
	commit(r, {op = .Prompt_Reject, key = key})
	return key
}

main :: proc() {
	plan, code := fr.plan_compile(transmute([]u8)string(PLAN), context.allocator)
	assert(code == .None)
	defer fr.plan_release(&plan)
	spaces := make([]rs.Workspace, 4)
	defer delete(spaces)
	r := Run{
		plan = plan, head = &spaces[0], scratch = &spaces[1],
		header = {identity = {run_id = 3, definition = {0 = 1}, policy = {0 = 2}}, limit = 2,
			deadline_ms = 1000, stall_ms = 10, monitored = true, prompt_retry = true},
	}

	old := park(&r)
	// Restart while parked: the rebuilt head still has no launch right.
	head, ok := rs.rebuild(&spaces[2], &spaces[3], plan, r.header, r.header.identity, rs.head_revision(r.head), read, &r)
	assert(ok)
	_, _, eligible := rs.reservation_input(head, plan, old)
	view, parked := rs.prompt_view(head)
	assert(!eligible && parked && view.phase == .Parked && view.parent == old)

	fresh := commit(&r, {op = .Prompt_Retry, key = old}).issued[0]
	assert(fresh.ticket == old.ticket && fresh.attempt == old.attempt + 1)
	commit(&r, {op = .Dispatch, key = fresh})
	commit(&r, {op = .Complete, key = fresh, outcome = .Success}, "done")
	end, text, finished := rs.terminal_result(r.head)
	assert(finished && end.cause == .Succeeded && text == "done" && end.used == 2)

	stopped := park(&r)
	record := commit(&r, {op = .Stop, reason = .Cancel})
	assert(record.terminal.cause == .Cancelled && record.terminal.uncertain_count == 0)
	receipt, found := rs.receipt(r.head, stopped.ticket)
	assert(found && receipt.disposition == .Failure && receipt.attempt == stopped.attempt)
	fmt.println("prompt park consumer ok")
}
