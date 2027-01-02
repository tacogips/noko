package runstate

import fc "../flowcore"

// Derived exclusively from the journal. The arena span survives the wave
// reset so hosts can verify the exact bytes transferred to Gather.
Mixed_Dispatch :: struct {
	key: Key,
	reservation_revision, dispatch_revision: u64,
	generation: u32,
	input: Ref,
	span: fc.Span,
}

Mixed_Wave :: struct {
	source: Receipt,
	join: u32,
	launched: [2]u32,
	dispatch: [2]Mixed_Dispatch,
	accepted: [2]Mixed_Dispatch,
	joined: Ref,
}

@(private)
mixed_route :: proc(s: ^Workspace, plan: ^fc.Plan, t: fc.Ticket) -> (fc.Mixed_Target, bool) {
	source := s.mixed.source
	if t.wave == 0 || source.ticket.serial != t.wave || t.run_id != s.header.identity.run_id ||
	   source.ticket.step != s.source_step || source.disposition != .Success ||
	   source.ticket.run_id != t.run_id || source.ticket.wave != 0 {return {}, false}
	r, found := receipt(s, source.ticket)
	if !found || r != source {return {}, false}
	target, ok := fc.mixed_target(plan,source.ticket.step,t.item)
	if !ok || target.step != t.step {return {}, false}
	return target, true
}

@(private)
mixed_dispatch :: proc(s: ^Workspace, plan: ^fc.Plan, active: Active) -> bool {
	t := active.key.ticket
	target, ok := mixed_route(s,plan,t)
	if !ok || active.key.identity != s.header.identity || s.mixed.accepted[t.item].generation != 0 {return false}
	generation := s.mixed.launched[t.item]+1
	old := s.mixed.dispatch[t.item]
	if generation > 1 {
		rows := fc.dependency_rows(&s.scheduler,t.wave)
		prior, found := receipt(s,old.key.ticket)
		if generation != 2 || !target.retry_failed || !rows[t.item].retried ||
		   !found || prior.disposition != .Failure || prior.failure != .Failed ||
		   prior.attempt != old.key.attempt || prior.revision >= active.reservation_revision ||
		   active.key.attempt <= old.key.attempt || t.serial <= old.key.ticket.serial {return false}
	}
	s.mixed.launched[t.item] = generation
	s.mixed.dispatch[t.item] = {
		key = active.key,
		reservation_revision = active.reservation_revision,
		dispatch_revision = active.dispatch_revision,
		generation = generation,
		input = result_ref(transmute([]u8)input_for(s,plan,t)),
	}
	return true
}

@(private)
mixed_live_dispatch :: proc(s: ^Workspace, plan: ^fc.Plan, active: Active) -> bool {
	t := active.key.ticket
	if _, ok := mixed_route(s,plan,t); !ok {return false}
	d := s.mixed.dispatch[t.item]
	return d.key == active.key && d.generation != 0 && d.generation == s.mixed.launched[t.item] &&
		d.reservation_revision == active.reservation_revision && d.dispatch_revision == active.dispatch_revision &&
		d.input == result_ref(transmute([]u8)input_for(s,plan,t))
}

@(private)
mixed_accept :: proc(s: ^Workspace, key: Key) -> bool {
	t := key.ticket
	if t.item >= 2 || s.mixed.accepted[t.item].generation != 0 {return false}
	d := s.mixed.dispatch[t.item]
	if d.key != key || d.generation == 0 || d.generation != s.mixed.launched[t.item] {return false}
	span := s.dyn.results[t.item]
	if span.len == 0 {return false}
	d.span = span
	s.mixed.accepted[t.item] = d
	return true
}

// A borrowed, authenticated view of an indexed result. Expires on reuse.
mixed_result :: proc(s: ^Workspace, item: u32) -> (Mixed_Dispatch, Receipt, []u8, bool) {
	if s == nil || item >= 2 {return {}, {}, nil, false}
	d := s.mixed.accepted[item]
	t := d.key.ticket
	if d.generation == 0 || d.key.identity != s.header.identity ||
	   t.wave == 0 || t.wave != s.mixed.source.ticket.serial || t.item != item ||
	   d.reservation_revision <= s.mixed.source.revision || d.dispatch_revision <= d.reservation_revision ||
	   d.generation != s.mixed.launched[item] || d.input.size == 0 {return {}, {}, nil, false}
	rows := fc.dependency_rows(&s.scheduler,t.wave)
	if len(rows) != 2 || rows[item].status != .Completed || !rows[item].mapped ||
	   u32(rows[item].worker) != t.step || u32(rows[item].success_serial) != t.serial {return {}, {}, nil, false}
	r, found := receipt(s,t)
	span := d.span
	if !found || r.disposition != .Success || r.attempt != d.key.attempt || r.revision <= d.dispatch_revision ||
	   span.len == 0 || span.off > len(s.arena) || span.len > u32(len(s.arena))-span.off {return {}, {}, nil, false}
	bytes := s.arena[span.off:][:span.len]
	if result_ref(bytes) != r.output {return {}, {}, nil, false}
	return d, r, bytes, true
}

mixed_output_valid :: proc(s: ^Workspace, plan: ^fc.Plan, key: Key, payload: []u8) -> bool {
	if key.ticket.wave == 0 || s.mixed.source.ticket.serial == 0 {return true}
	if _, ok := mixed_route(s,plan,key.ticket); !ok {return false}
	rows := fc.dependency_rows(&s.scheduler,key.ticket.wave)
	return len(rows) == 2 && fc.mixed_selection_valid(payload,fc.branch_id(&rows[key.ticket.item]))
}

@(private)
mixed_join :: proc(s: ^Workspace, t: fc.Ticket) -> bool {
	if s.mixed.joined.size != 0 || s.scheduler.has_wave || s.scheduler.live_n != 0 ||
	   s.scheduler.wave.pending != 0 || s.scheduler.wave.has_losses ||
	   s.scheduler.ready != s.mixed.join {return false}
	first, _, _, left := mixed_result(s,0)
	second, _, _, right := mixed_result(s,1)
	if !left || !right || first.key == second.key || first.key.ticket.wave != t.wave || second.key.ticket.wave != t.wave ||
	   first.span != s.dyn.results[0] || second.span != s.dyn.results[1] || !dynamic_join(s) {return false}
	s.mixed.joined = s.input
	return true
}

// Render the committed join again from its two authenticated arena spans.
// The returned bytes borrow dst, which must be independent of s.
mixed_join_view :: proc(s: ^Workspace, dst: []u8) -> ([]u8, bool) {
	if s == nil || s.mixed.joined.size == 0 {return nil, false}
	first, _, _, left := mixed_result(s,0)
	second, _, _, right := mixed_result(s,1)
	if !left || !right || first.key == second.key {return nil, false}
	spans := [2]fc.Span{first.span,second.span}
	n, ok := render_dynamic_join(s,dst,spans[:],u32(len(s.arena)),s.mixed.joined.size)
	if !ok || result_ref(dst[:n]) != s.mixed.joined {return nil, false}
	return dst[:n], true
}
