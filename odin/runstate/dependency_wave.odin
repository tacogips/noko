package runstate

import "core:strconv"
import fc "../flowcore"

Branch_Status :: fc.Branch_Status

Branch_Outcome :: struct {
	index: u32,
	branch_id: string,
	status: Branch_Status,
	blocked_by: [fc.MAX_DYNAMIC_ITEMS]string,
	blocked_count: int,
}

// Views borrow s until it is reused. The ticket identifies the exact source;
// rows stay available through subsequent waves, joins and terminal freezes.
dependency_count :: proc(s: ^Workspace, source: fc.Ticket) -> (int, bool) {
	r, found := receipt(s, source)
	if !found || r.disposition != .Success || source.wave != 0 ||
	   !s.scheduler.dependencies.windows[source.serial-1].present {return 0, false}
	return len(fc.dependency_rows(&s.scheduler, source.serial)), true
}

branch_outcome :: proc(s: ^Workspace, source: fc.Ticket, index: u32) -> (out: Branch_Outcome, ok: bool) {
	count, known := dependency_count(s, source)
	if !known || int(index) >= count {return {}, false}
	rows := fc.dependency_rows(&s.scheduler, source.serial)
	row := &rows[index]
	out.index, out.branch_id, out.status = index, fc.branch_id(row), row.status
	if row.status == .Skipped {
		for &parent, i in rows {
			if branch_lost(parent.status) && fc.branch_has(row.parents, u32(i)) {
				out.blocked_by[out.blocked_count] = fc.branch_id(&parent)
				out.blocked_count += 1
			}
		}
	}
	return out, true
}

failed_branches :: proc(s: ^Workspace, source: fc.Ticket, out: ^[fc.MAX_DYNAMIC_ITEMS]string) -> (int, bool) {
	count, known := dependency_count(s, source)
	if !known || out == nil {return 0, false}
	n := 0
	for &row in fc.dependency_rows(&s.scheduler, source.serial)[:count] {
		if !branch_lost(row.status) {continue}
		out[n] = fc.branch_id(&row)
		n += 1
	}
	return n, true
}

@(private)
branch_lost :: proc "contextless" (status: Branch_Status) -> bool {
	return status == .Failed || status == .Skipped
}

// The scheduler's accepted bits are a cache. Every parent must also resolve
// to the successful receipt and indexed bytes from this source wave.
@(private)
dependency_live :: proc(s: ^Workspace, plan: ^fc.Plan, t: fc.Ticket, reservation: u64) -> bool {
	if !s.scheduler.has_wave || !s.scheduler.wave.dependencies || t.wave == 0 {return true}
	if !fc.sched_dependency_live(&s.scheduler, t) || !s.dyn.on {return false}
	rows := fc.dependency_rows(&s.scheduler, t.wave)
	mixed := s.mixed.source.ticket.serial != 0
	if mixed {
		if _, ok := mixed_route(s,plan,t); !ok {return false}
		if len(rows) != 2 || s.mixed.accepted[t.item].generation != 0 ||
		   s.dyn.results[t.item].len != 0 {return false}
	}
	for &p, i in rows {
		if !fc.branch_has(rows[t.item].parents, u32(i)) {continue}
		serial := u32(p.success_serial)
		if p.status != .Completed || serial <= t.wave || serial >= t.serial {return false}
		if mixed {
			parent, r, _, ok := mixed_result(s,u32(i))
			target, routed := fc.mixed_target(plan,s.source_step,u32(i))
			if !ok || !routed || r.ticket.step != target.step || r.ticket.wave != t.wave ||
			   r.ticket.serial != serial || r.revision >= reservation ||
			   parent.span != s.dyn.results[i] {return false}
			continue
		}
		want := fc.Ticket{run_id = t.run_id, serial = serial, step = t.step, wave = t.wave, item = u32(i)}
		r, found := receipt(s, want)
		span := s.dyn.results[i]
		if !found || r.disposition != .Success || r.output.size != span.len || span.len == 0 ||
		   span.off > s.dyn.used || span.len > s.dyn.used - span.off {return false}
	}
	return true
}

@(private)
dependency_retry_allowed :: proc(s: ^Workspace, plan: ^fc.Plan, r: ^Record, end: fc.Command_Failure_Evidence) -> bool {
	source := plan.steps[s.source_step]
	worker := r.event.key.ticket.step
	if end != .Nonzero_Exit || !fc.plan_repeatable(plan, worker) {return false}
	if source.mixed.present {
		target, routed := mixed_route(s,plan,r.event.key.ticket)
		if !routed || !target.retry_failed || s.mixed.launched[0] != 1 ||
		   s.mixed.dispatch[0].key != r.event.key {return false}
	} else if !source.retry_failed {return false}
	// The remaining items, this retry and the join each need a reserve,
	// dispatch and completion. Live siblings need at least their closure.
	remaining := u64(s.scheduler.wave.pending) + 2
	records := 3*remaining + u64(s.scheduler.live_n) - 1
	return r.revision <= MAX_REVISION && records <= MAX_REVISION-r.revision &&
		s.highest_attempt + remaining <= u64(s.header.limit) + MAX_REPLACEMENTS
}

@(private)
dependency_after_settlement :: proc(s: ^Workspace, r: ^Record, t: fc.Ticket, joins: u32) {
	if fc.sched_terminal(&s.scheduler) {
		freeze(s, r, .Failed, s.dyn.decisive)
		return
	}
	if s.scheduler.joins == joins {return}
	if s.scheduler.wave.has_losses {
		if !partial_join(s, t.wave) {
			s.scheduler.joins = joins
			freeze(s, r, .Failed, r.event.key)
			s.dyn.refusal = .Join_Size
			return
		}
	} else if !(mixed_join(s,t) if s.mixed.source.ticket.serial != 0 else dynamic_join(s)) {
		freeze(s, r, .Internal, r.event.key)
		return
	}
	s.dyn = {}
	s.source_step = 0
}

@(private)
Partial_Writer :: struct {
	dst: []u8,
	n: int,
	ok: bool,
}

@(private)
partial_put :: proc "contextless" (w: ^Partial_Writer, text: string) {
	if !w.ok || len(text) > fc.MAX_JOINED_BYTES - w.n {
		w.ok = false
		return
	}
	if w.dst != nil {copy(w.dst[w.n:], text)}
	w.n += len(text)
}

@(private)
partial_quote :: proc "contextless" (w: ^Partial_Writer, text: string) {
	partial_put(w, `"`)
	hex := "0123456789abcdef"
	for b in transmute([]u8)text {
		if b == '"' || b == 92 {
			escape := [2]u8{92, b}
			partial_put(w, string(escape[:]))
		} else if b < 32 {
			escape := [6]u8{92, 'u', '0', '0', hex[b >> 4], hex[b & 15]}
			partial_put(w, string(escape[:]))
		} else {
			byte := [1]u8{b}
			partial_put(w, string(byte[:]))
		}
	}
	partial_put(w, `"`)
}

@(private)
partial_render :: proc(s: ^Workspace, wave: u32, w: ^Partial_Writer) {
	rows := fc.dependency_rows(&s.scheduler, wave)
	for losses in ([2]bool{false, true}) {
		partial_put(w, `],"failedBranches":[` if losses else `{"branches":[`)
		comma := false
		for &row, i in rows {
			if !(branch_lost(row.status) if losses else row.status == .Completed) {continue}
			if comma {partial_put(w, ",")}
			comma = true
			index: [3]u8
			partial_put(w, `{"index":`)
			partial_put(w, strconv.write_int(index[:], i64(i), 10))
			partial_put(w, `,"branchId":`)
			partial_quote(w, fc.branch_id(&row))
			if losses {
				partial_put(w, `,"status":"skipped","blockedBy":[` if row.status == .Skipped else `,"status":"failed","blockedBy":[`)
				blocked := false
				for &parent, j in rows {
					if !branch_lost(parent.status) || !fc.branch_has(row.parents, u32(j)) {continue}
					if blocked {partial_put(w, ",")}
					blocked = true
					partial_quote(w, fc.branch_id(&parent))
				}
				partial_put(w, "]}")
			} else {
				span := s.dyn.results[i]
				if span.len == 0 || span.off > s.dyn.used || span.len > s.dyn.used - span.off {
					w.ok = false
					return
				}
				partial_put(w, `,"result":`)
				partial_quote(w, string(s.arena[span.off:][:span.len]))
				partial_put(w, "}")
			}
		}
	}
	partial_put(w, "]}")
}

@(private)
partial_join :: proc(s: ^Workspace, wave: u32) -> bool {
	size := Partial_Writer{ok = true}
	partial_render(s, wave, &size)
	if !size.ok {return false}
	out := Partial_Writer{dst = s.text[:], ok = true}
	partial_render(s, wave, &out)
	if !out.ok || out.n != size.n {return false}
	s.input = result_ref(s.text[:out.n])
	return true
}
