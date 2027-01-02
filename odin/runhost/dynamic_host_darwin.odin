#+build darwin
package runhost

// The host side of a fan-out over items produced during the run
// (docs/migration/noko-dynamic-fanout.md section 10).

import fr "../flowrun"
import rs "../runstate"

// A success whose items or join size break a rule was prepared as a failure
// without evidence. Propose it again as that failure, so the record names the
// reason. The payload is constant storage. The second proposal samples nothing,
// so a stop decides the same way.
@(private)
restate_refusal :: proc(s: ^Session, sample: rs.Sample, command: ^rs.Command, decision: ^rs.Decision) {
	if decision.status != .Prepared || command.event.op != .Complete || command.event.outcome != .Success ||
	   decision.record.event.outcome != .Failed {return}
	why := rs.items_refusal(s.scratch)
	if why == .None {return}
	command^ = {event = {op = .Complete, key = command.event.key, outcome = .Failed}, payload = transmute([]u8)fr.items_failure(why)}
	decision^ = rs.prepare(s.head, s.plan, s.identity, s.head.revision, sample, command^, s.scratch)
}

// The items a gather joins, derived again from the stored result of the source.
// They are decoded in a copy, so slot.source keeps the bytes the batch receipt
// check reads. False cannot happen for a wave that settled.
@(private)
dynamic_join_items :: proc(slot: ^Data_Slot, pointer: string) -> bool {
	if slot.source_n < 0 || slot.source_n > len(slot.source) {return false}
	text := slot.decoded[:copy(slot.decoded[:], slot.source[:slot.source_n])]
	spans: [fr.MAX_DYNAMIC_ITEMS]fr.Span
	n, why := fr.items_find(text, pointer, &spans)
	if why != .None {return false}
	fr.items_decode(text, &spans, n)
	for k in 0 ..< n {
		slot.items[k] = string(slot.decoded[spans[k].off:][:spans[k].len])
	}
	slot.n_items = int(n)
	return true
}

// The new graph refusals can only belong to a dependency source.
@(private)
fanout_failure_visible :: proc(plan: ^fr.Plan, t: fr.Ticket, data: []u8) -> bool {
	return fr.items_failure_known(data) ||
		(t.wave == 0 && plan.steps[t.step].dependencies && fr.dependency_failure_known(data))
}
