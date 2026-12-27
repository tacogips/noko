#+build darwin
package runhost

import "core:mem"
import ds "../datastep"
import fc "../flowcore"
import fp "../flowplan"
import rs "../runstate"
import wc "../workflowcall"

@(private)
mixed_batch_inputs :: proc(s: ^Session, slot: ^Data_Slot) -> bool {
	wave := &s.head.mixed
	source := wave.source
	if source.disposition != .Success || source.ticket.serial != 2 || source.ticket.wave != 0 {return false}
	step, found := fp.step(&s.admitted.handle,fp.Step_Index(source.ticket.step))
	view, is_data := fp.data(&s.admitted.handle,step.node)
	if !found || !is_data || view.op != .Batch {return false}
	key := rs.Key{s.identity,source.ticket,source.attempt}
	slot.gathered = true
	n, reason := result_reader(&s.result_ctx,key,source.output,slot.source[:])
	if reason != .None {return false}
	slot.source_n = n
	seed := fc.plan_literal(s.plan,s.plan.entry)
	request := ds.Request{op = view.op,config = view.config,input_as = view.input_as,input = seed}
	length, evaluated := ds.evaluate(request,slot.out[:],s.a)
	if evaluated != .None || length != n || string(slot.out[:length]) != string(slot.source[:n]) {return false}
	slot.group = fc.plan_step_id(s.plan,source.ticket.step)
	return dynamic_join_items(slot,fc.plan_items_from(s.plan,source.ticket.step)) && slot.n_items == 2
}

@(private)
mixed_verify_results :: proc(s: ^Session, slot: ^Data_Slot, fresh: bool) -> bool {
	wave := &s.head.mixed
	state, entries_ok := mixed_call_entries(s.calls.tree,wave.dispatch[1])
	if !entries_ok || state.child && !state.record {return false}
	if state.record {
		dispatch := wave.dispatch[1]
		name, id := wc.call_name({},dispatch.key.ticket.serial,0)
		if _, ok := mixed_call_record(s,dispatch,name,id); !ok {return false}
	}
	for i in 0..<len(wave.accepted) {
		if wave.accepted[i].generation == 0 {continue}
		d, receipt, bytes, ok := rs.mixed_result(s.head,u32(i))
		target, routed := fc.mixed_target(s.plan,wave.source.ticket.step,u32(i))
		input := transmute([]u8)slot.items[i]
		if !ok || !routed || d.key.ticket.step != target.step || d.input != ref_of(input) {return false}
		stored: [fc.MAX_TEXT_BYTES]u8
		n, reason := result_reader(&s.result_ctx,d.key,receipt.output,stored[:])
		if reason != .None || string(stored[:n]) != string(bytes) {return false}
		if i == 1 && (!state.record || !state.child || !mixed_child_result(s,d,input,bytes,fresh)) {return false}
	}
	return true
}

@(private)
mixed_join_input :: proc(s: ^Session) -> ([]u8, bool) {
	wave := &s.head.mixed
	data := rs.input_view(s.head)
	if wave.joined.size == 0 || ref_of(data) != wave.joined {return nil, false}
	return data,true
}

@(private)
mixed_gather_prepare :: proc(s: ^Session, ticket: fc.Ticket, slot: ^Data_Slot) -> bool {
	if ticket.step != s.head.mixed.join || ticket.wave != 0 {return false}
	if _, ok := mixed_join_input(s); !ok {return false}
	return mixed_batch_inputs(s,slot) && mixed_verify_results(s,slot,true)
}

@(private)
mixed_history :: proc(s: ^Session, out: ^Report, fresh: bool) -> bool {
	if _, mixed := mixed_source_of(s.plan); !mixed {return true}
	if mixed_history_valid(s,fresh) {return true}
	structural(s,out,"corrupt_validate")
	return false
}

@(private)
mixed_history_valid :: proc(s: ^Session, fresh: bool) -> bool {
	wave := &s.head.mixed
	if wave.source.ticket.serial == 0 {
		_, clean := mixed_call_entries(s.calls.tree,rs.Mixed_Dispatch{})
		return clean
	}
	slot, err := new(Data_Slot,s.a)
	if err != nil {return false}
	defer {
		mem.zero_explicit(slot,size_of(Data_Slot))
		free(slot,s.a)
	}
	if !mixed_batch_inputs(s,slot) || !mixed_verify_results(s,slot,fresh) {return false}
	end, stored, terminal := rs.terminal_result(s.head)
	if !terminal || end.cause != .Succeeded {return true}
	step, found := fp.step(&s.admitted.handle,fp.Step_Index(wave.join))
	view, is_data := fp.data(&s.admitted.handle,step.node)
	if !found || !is_data || view.op != .Gather || end.decisive.ticket.step != wave.join {return false}
	joined: [fc.MAX_TEXT_BYTES*12+7]u8
	input, ok := rs.mixed_join_view(s.head,joined[:])
	if !ok {return false}
	req := ds.Request{
		op = view.op, config = view.config, input_as = view.input_as, input = string(input),
		join = {group = slot.group, source = string(slot.source[:slot.source_n]),items = slot.items[:slot.n_items]},
	}
	n, why := ds.evaluate(req,slot.out[:],s.a)
	return why == .None && string(slot.out[:n]) == string(stored) && ref_of(slot.out[:n]) == end.sink
}
