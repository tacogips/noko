#+build darwin
package runhost

// Picks the worker of a recorded step and names the stored text of a failed one
// (docs/migration/noko-data-steps.md section 8.5). A new step kind adds one case
// to each switch and keeps its slot in its own file.

import "core:mem"
import cr "../commandrun"
import fr "../flowrun"

// The slots of the step kinds other than command, one per effect pool slot.
// lifetime: owned by the Session, released after the pool is destroyed.
@(private)
Step_Hosts :: struct {
	sleeps: [fr.MAX_CONCURRENCY]^Sleep_Slot,
	datas:  [fr.MAX_CONCURRENCY]^Data_Slot,
	records: [fr.MAX_CONCURRENCY]^Records_Slot,
	granted: bool, // the matching --state grant of this process
}

// ok is false when the step cannot start. The coordinator then completes it as
// Internal. The worker borrows its slot until the job is joined.
@(private)
step_worker :: proc(s: ^Session, slot: int, kind: fr.Node_Kind, ticket: fr.Ticket) -> (w: fr.Command_Worker, ok: bool) {
	#partial switch kind {
	case .Command:
		if !command_prepare(s, slot, ticket.step) {return {}, false}
		return {ctx = s.command.slots[slot], run = command_work}, true
	case .Sleep:
		if !sleep_prepare(s, slot, ticket.step) {return {}, false}
		return {ctx = s.steps.sleeps[slot], run = sleep_work}, true
	case .Data:
		if !data_prepare(s, slot, ticket) {return {}, false}
		return {ctx = s.steps.datas[slot], run = data_work}, true
	case .Records:
		if !records_prepare(s, slot, ticket) {return {}, false}
		return {ctx = s.steps.records[slot], run = records_work}, true
	}
	return {}, false
}

@(private)
step_hosts_release :: proc(s: ^Session) {
	for slot in s.steps.sleeps {
		if slot != nil {free(slot, s.a)}
	}
	for slot in s.steps.datas {
		if slot != nil {
			mem.zero_explicit(slot, size_of(Data_Slot))
			free(slot, s.a)
		}
	}
	for slot in s.steps.records {
		if slot != nil {
			mem.zero_explicit(slot, size_of(Records_Slot))
			free(slot, s.a)
		}
	}
	s.steps = {}
}

// The one-line JSON shown for a failed step, without the step's output. false
// when the evidence is not of the kind's shape or does not fit dst.
@(private)
step_failure_text :: proc(kind: fr.Node_Kind, evidence: []u8, dst: []u8) -> (n: int, ok: bool) {
	#partial switch kind {
	case .Command:
		prefix, known := cr.report_metadata(evidence)
		if !known || len(prefix) >= len(dst) {return 0, false}
		n = copy(dst, prefix)
		dst[n] = '}'
		return n + 1, true
	case .Data, .Records:
		// Fixed words only (datastep and statestep render_failure), shown whole.
		if len(evidence) == 0 || len(evidence) > len(dst) || evidence[0] != '{' {return 0, false}
		return copy(dst, evidence), true
	}
	return 0, false
}
