#+test
package runstate

import "core:testing"
import fc "../flowcore"

@(private = "file")
two_steps :: proc(first_repeats, second_repeats: bool) -> ^fc.Plan {
	p := new(fc.Plan)
	p.nodes[0] = {kind = .Command, repeatable = first_repeats}
	p.nodes[1] = {kind = .Command, repeatable = second_repeats}
	p.nodes[2] = {kind = .Agent}
	for i in 0 ..< 3 {p.steps[i].node = u32(i)}
	return p
}

@(private = "file")
dispatched :: proc(s: ^Workspace, steps: []u32) {
	s^ = {}
	s.header = {limit = 4, commands = true}
	for step, i in steps {
		s.active[i] = {key = {ticket = {serial = u32(i + 1), step = step}, attempt = u64(i + 1)}, phase = .Dispatched}
	}
	s.active_n = len(steps)
	s.highest_attempt = u64(len(steps))
}

@(test)
only_a_dispatched_command_that_says_so_repeats :: proc(t: ^testing.T) {
	plan := two_steps(true, false)
	defer free(plan)
	s := new(Workspace)
	defer free(s)
	dispatched(s, {0})
	testing.expect(t, can_repeat(s, plan))
	dispatched(s, {1})
	testing.expect(t, !can_repeat(s, plan))
	dispatched(s, {2})
	testing.expect(t, !can_repeat(s, plan))
	// One unrepeatable sibling stops the whole recovery.
	dispatched(s, {0, 1})
	testing.expect(t, !can_repeat(s, plan))
	// Nothing dispatched is nothing to repeat.
	dispatched(s, {})
	testing.expect(t, !can_repeat(s, plan))
	dispatched(s, {0})
	s.header.commands = false
	testing.expect(t, !can_repeat(s, plan))
	// Attempts are bounded, so an endless crash loop ends.
	dispatched(s, {0})
	s.highest_attempt = u64(s.header.limit) + MAX_REPLACEMENTS
	testing.expect(t, !can_repeat(s, plan))
}

@(test)
which_records_name_result_bytes :: proc(t: ^testing.T) {
	plan := two_steps(false, false)
	defer free(plan)
	key := Key{ticket = {serial = 1, step = 0}, attempt = 1}
	ref := Ref{size = 3, hash = {0 = 1}}
	record := Record{event = {op = .Complete, key = key, outcome = .Success}, closed_count = 1}
	record.closed[0] = {ticket = key.ticket, attempt = 1, disposition = .Success, output = ref}
	h := Header{commands = true}
	got, needed, ok := record_payload(plan, h, record)
	testing.expect(t, ok && needed && got == ref)
	// Without the run flag a command success names nothing.
	_, needed, ok = record_payload(plan, {}, record)
	testing.expect(t, ok && !needed)
	record.event.outcome = .Failed
	record.closed[0].disposition = .Failure
	got, needed, ok = record_payload(plan, h, record)
	testing.expect(t, ok && needed && got == ref)
	record.closed[0].output = {}
	_, needed, ok = record_payload(plan, h, record)
	testing.expect(t, ok && !needed)
	// A success without its closure is refused.
	record.event.outcome = .Success
	record.closed[0].disposition = .Success
	_, _, ok = record_payload(plan, h, record)
	testing.expect(t, !ok)
}
