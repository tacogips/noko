#+build darwin
package runhost

// Picks the worker of a recorded step and names the stored text of a failed one
// (docs/migration/noko-data-steps.md section 8.5). A new step kind adds one case
// to each switch and keeps its slot in its own file.

import "core:mem"
import cr "../commandrun"
import fr "../flowrun"
import rs "../runstate"

// The slots of the step kinds other than command, one per effect pool slot.
// lifetime: owned by the Session, released after the pool is destroyed.
@(private)
Step_Hosts :: struct {
	sleeps: [fr.MAX_CONCURRENCY]^Sleep_Slot,
	datas:  [fr.MAX_CONCURRENCY]^Data_Slot,
	records: [fr.MAX_CONCURRENCY]^Records_Slot,
	git:    Git_Host,
	plugins: [fr.MAX_CONCURRENCY]^Plugin_Slot,
	native: [fr.MAX_CONCURRENCY]Native_Slot,
	media: [fr.MAX_CONCURRENCY]Media_Slot,
	calls:  [fr.MAX_CONCURRENCY]^Call_Slot,
}

// ok is false when the step cannot start. The coordinator then completes it as
// Internal. The worker borrows its slot until the job is joined.
@(private)
step_worker :: proc(s: ^Session, slot: int, kind: fr.Node_Kind, key: rs.Key) -> (w: fr.Command_Worker, ok: bool) {
	#partial switch kind {
	case .Command:
		if !command_prepare(s, slot, key.ticket.step) {return {}, false}
		return {ctx = s.command.slots[slot], run = command_work}, true
	case .Sleep:
		if !sleep_prepare(s, slot, key.ticket.step) {return {}, false}
		return {ctx = s.steps.sleeps[slot], run = sleep_work}, true
	case .Container:
		if !container_prepare(s, slot, key.ticket) {return {}, false}
		return {ctx = s.container.slots[slot], run = container_work}, true
	case .Data:
		if !data_prepare(s, slot, key.ticket) {return {}, false}
		return {ctx = s.steps.datas[slot], run = data_work}, true
	case .Records:
		if !records_prepare(s, slot, key.ticket) {return {}, false}
		return {ctx = s.steps.records[slot], run = records_work}, true
	case .Git:
		if !git_prepare(s, slot, key) {return {}, false}
		return {ctx = s.steps.git.slots[slot], run = git_work}, true
	case .Plugin:
		if s.media.selected {return media_prepare(s, slot, key)}
		if s.is_native {return native_prepare(s, slot, key.ticket)}
		if !plugin_prepare(s, slot, key.ticket) {return {}, false}
		return {ctx = s.steps.plugins[slot], run = plugin_work}, true
	case .Workflow:
		if !call_prepare(s, slot, key.ticket) {return {}, false}
		return {ctx = s.steps.calls[slot], run = call_work}, true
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
	git_release(s)
	for slot in s.steps.plugins {
		if slot != nil {
			mem.zero_explicit(slot, size_of(Plugin_Slot))
			free(slot, s.a)
		}
	}
	for slot in s.steps.calls {
		if slot != nil {
			mem.zero_explicit(slot, size_of(Call_Slot))
			free(slot, s.a)
		}
	}
	s.steps = {}
	calls_release(s) // every worker that borrowed the tree is joined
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
	case .Data, .Records, .Git, .Plugin, .Workflow:
		// Fixed words only (datastep and statestep render_failure, gitstep, plugin_failure_text,
		// workflowcall.render_failure), so it is shown whole.
		if len(evidence) == 0 || len(evidence) > len(dst) || evidence[0] != '{' {return 0, false}
		return copy(dst, evidence), true
	case .Container:
		return container_failure_text(evidence, dst)
	}
	return 0, false
}
