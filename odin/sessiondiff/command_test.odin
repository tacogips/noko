#+test
package sessiondiff

import "core:testing"
import fr "../flowrun"
import rs "../runstate"

// Two command workers under a fan-out, built from production transitions. A
// failed worker closes itself and its sibling in one record. This package may
// not import the command compiler, so the worker node of a compiled fan-out is
// relabelled: the transitions read only its kind.

@(private = "file")
fold_as :: proc(r: ^Run, f: ^Fold, commands: bool, last: rs.Record) -> bool {
	header := r.header
	header.commands = commands
	if !fold_init(f, header, policy_of(header)) || !fold_step(f, 1, nil) {return false}
	for i in 0 ..< r.n - 1 {
		if !fold_step(f, u64(i) + 2, &r.records[i]) {return false}
	}
	record := last
	return fold_step(f, u64(r.n) + 1, &record)
}

@(test)
a_failed_command_closes_its_sibling_in_the_same_record :: proc(t: ^testing.T) {
	for sibling_dispatched in ([?]bool{true, false}) {
		r, ok := run_open(FANOUT, 11)
		testing.expect(t, ok)
		if !ok {return}
		defer run_close(r)
		worker := r.plan.steps[1].node
		testing.expect_value(t, r.plan.nodes[worker].kind, fr.Node_Kind.Pass)
		// The join shares the node; it never runs here.
		r.plan.nodes[worker].kind = .Command
		r.plan.commands = 2
		r.plan.versioned = 2
		r.header.commands, r.header.stall_ms = true, 0
		testing.expect(t, rs.create(r.ws, r.plan, r.header))
		step :: proc(t: ^testing.T, r: ^Run, cmd: rs.Command) {
			testing.expect_value(t, run_step(r, cmd), rs.Status.Prepared)
		}
		step(t, r, {event = {op = .Reserve}})
		seed := r.ws.active[0].key
		step(t, r, {event = {op = .Dispatch, key = seed}})
		step(t, r, {event = {op = .Complete, key = seed, outcome = .Success}})
		step(t, r, {event = {op = .Reserve}})
		step(t, r, {event = {op = .Reserve}})
		failing, sibling := r.ws.active[0].key, r.ws.active[1].key
		step(t, r, {event = {op = .Dispatch, key = failing}})
		if sibling_dispatched {step(t, r, {event = {op = .Dispatch, key = sibling}})}
		report := `{"status":"exited","code":7}`
		step(t, r, {event = {op = .Complete, key = failing, outcome = .Failed}, payload = transmute([]u8)report})
		last := r.records[r.n - 1]
		testing.expect_value(t, last.closed_count, u32(2))
		testing.expect(t, ref_present(last.closed[0].output))
		f := new(Fold)
		defer free(f)
		testing.expectf(t, fold_as(r, f, true, last), "refused, sibling dispatched=%v", sibling_dispatched)
		p, done := fold_finish(f, r.ws.terminal, r.ws.revision)
		testing.expect(t, done && p.rows[failing.ticket.serial - 1].state == .Failure &&
			p.rows[sibling.ticket.serial - 1].state == (.Uncertain if sibling_dispatched else .Unlaunched))
		testing.expect(t, !fold_as(r, f, false, last))
		lost := last
		lost.event.outcome = .Lost
		lost.closed[0].failure = outcome_cause(.Lost)
		testing.expect(t, !fold_as(r, f, true, lost))
		twice := last
		twice.closed[1] = twice.closed[0]
		testing.expect(t, !fold_as(r, f, true, twice))
	}
}
