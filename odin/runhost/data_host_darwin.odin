#+build darwin
package runhost

// The data effect: one pure evaluation on a pool worker. For a gather the
// coordinator first collects what the runner recorded about the fan-out.

import "core:mem"
import "core:os"
import ds "../datastep"
import fpl "../flowplan"
import fr "../flowrun"
import rs "../runstate"

@(private)
FAILURE_BYTES :: 192

// Filled by the coordinator, then only read and written by one worker until the
// job is joined.
@(private)
Data_Slot :: struct {
	a:        mem.Allocator, // used by the worker; the session allocator is thread safe
	view:     fpl.Data_View, // lifetime: owned by s.admitted.handle, released after the pool is destroyed
	join:     bool,
	group:    string, // lifetime: owned by s.plan
	items:    [fr.MAX_DYNAMIC_ITEMS]string, // lifetime: into decoded of the same slot, or owned by s.plan
	n_items:  int,
	decoded:  [fr.MAX_RESULT_BYTES]u8, // a dynamic source result with its items decoded in place
	source:   [fr.MAX_RESULT_BYTES]u8,
	source_n: int,
	limit:    int,
	out:      [fr.MAX_RESULT_BYTES]u8,
	gathered: bool, // items, decoded and source hold what a gather collected
}

// Bytes of gather storage wiped before reuse by this thread, for the cost test.
when ODIN_TEST {
	@(private, thread_local)
	data_gather_cleared: int
}

// Makes a slot ready for its next job. The caller owns it: the previous job was
// joined. The two gather buffers are wiped only after a gather used them, also
// one that failed part way; the output and every other field are reset always.
// The whole slot is wiped again when the session releases it.
@(private)
data_slot_reset :: proc(slot: ^Data_Slot) {
	if slot.gathered {
		mem.zero_explicit(&slot.decoded, size_of(slot.decoded))
		mem.zero_explicit(&slot.source, size_of(slot.source))
		when ODIN_TEST {data_gather_cleared += len(slot.decoded) + len(slot.source)}
		slot.items = {}
		slot.gathered = false
	}
	slot.a, slot.view, slot.join, slot.group = {}, {}, false, ""
	slot.n_items, slot.source_n, slot.limit = 0, 0, 0
	mem.zero_explicit(&slot.out, size_of(slot.out))
}

@(private)
data_prepare :: proc(s: ^Session, slot_idx: int, ticket: fr.Ticket) -> bool {
	if !s.admitted.has {return false}
	handle := &s.admitted.handle
	sv, found := fpl.step(handle, fpl.Step_Index(ticket.step))
	if !found {return false}
	view, is_data := fpl.data(handle, sv.node)
	if !is_data {return false}
	slot := s.steps.datas[slot_idx]
	if slot == nil {
		err: mem.Allocator_Error
		slot, err = new(Data_Slot, s.a) // zeroed
		if err != nil {return false}
		s.steps.datas[slot_idx] = slot
	}
	data_slot_reset(slot)
	slot.a = s.a
	slot.view = view
	slot.limit = fr.result_limit(.Data, ticket.wave)
	if view.op != .Gather {return true}
	slot.join = true
	if s.head.mixed.source.ticket.serial != 0 {return mixed_gather_prepare(s,ticket,slot)}
	return join_source(s, ticket, slot)
}

// The fan-out that joins at this step: its id, its item texts and the stored
// result of its latest success before the join.
@(private)
join_source :: proc(s: ^Session, ticket: fr.Ticket, slot: ^Data_Slot) -> bool {
	slot.gathered = true // before anything is written, so a failure is covered
	plan := s.plan
	source := -1
	for i in 0 ..< plan.n_steps {
		if plan.steps[i].succ == .Fanout && plan.steps[i].b == ticket.step {source = i}
	}
	if source < 0 || ticket.serial == 0 {return false}
	slot.group = fr.plan_step_id(plan, u32(source))
	slot.n_items = int(plan.steps[source].n_items)
	if slot.n_items > len(slot.items) {return false}
	for k in 0 ..< slot.n_items {
		slot.items[k] = fr.plan_item(plan, u32(source), u32(k))
	}
	for i := min(int(ticket.serial) - 1, len(s.head.receipts)) - 1; i >= 0; i -= 1 {
		r := s.head.receipts[i]
		if r.disposition != .Success || r.ticket.step != u32(source) || r.ticket.wave != 0 {continue}
		key := rs.Key{identity = s.identity, ticket = r.ticket, attempt = r.attempt}
		n, reason := result_reader(&s.result_ctx, key, r.output, slot.source[:])
		slot.source_n = n
		if reason != .None {return false}
		if !fr.plan_dynamic_source(plan, u32(source)) {return true}
		return dynamic_join_items(slot, fr.plan_items_from(plan, u32(source)))
	}
	return false
}

// Runs on the job's worker thread.
@(private)
data_work :: proc(ctx: rawptr, job: ^fr.Job) {
	d := (^Data_Slot)(ctx)
	request := ds.Request {
		op = d.view.op,
		config = d.view.config,
		input = job.eff.input,
		input_as = d.view.input_as,
		stop = {ctx = job, check = fr.job_cancelled},
	}
	if d.join {
		request.join = ds.Join_Source{group = d.group, source = string(d.source[:d.source_n]), items = d.items[:d.n_items]}
	}
	when RUNHOST_DRIVER {
		#partial switch request.op {
		case .Record_Manifest, .Utterance_Match, .Progress_Tracker, .Time_Signal:
			OBSERVATION_KEY :: "RH_OBSERVE_CONTROL_EVAL"
			mode: [len(OBSERVATION_KEY)+1]u8
			if os.get_env_buf(mode[:], OBSERVATION_KEY) == "1" {
				marker := "data-control-evaluated\n"
				if !write_all_fd(2, transmute([]u8)marker) {driver__exit(44)}
			}
		}
	} else {
		_ = os.get_env_buf
	}
	n, reason := ds.evaluate(request, d.out[:d.limit], d.a)
	#partial switch reason {
	case .None:
		fr.job_command_done(job, d.out[:n], false)
	case .Out_Of_Memory:
		fr.job_command_lost(job, true)
	case .Cancelled:
		fr.job_command_stopped(job)
	case:
		evidence: [FAILURE_BYTES]u8
		m := ds.render_failure(evidence[:], d.view.op, reason)
		fr.job_command_done(job, evidence[:m], true)
	}
}
