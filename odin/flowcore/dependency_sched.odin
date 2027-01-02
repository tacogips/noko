package flowcore

Dependency_Window :: struct {
	start, count: u16,
	present: bool,
}

// Rows survive the wave and are indexed by the source's issue serial. Across
// completed waves their total cannot exceed the issue budget.
Dependency_History :: struct {
	rows: Dependency_Graph,
	windows: [MAX_BUDGET]Dependency_Window,
	used: u32,
}

dependency_rows :: proc "contextless" (s: ^Sched, source: u32) -> []Dependency_Branch {
	if source == 0 || source > len(s.dependencies.windows) {return nil}
	w := s.dependencies.windows[source-1]
	return s.dependencies.rows[int(w.start):][:w.count]
}

sched_open_dependency :: proc "contextless" (
	s: ^Sched, t: Ticket, r: Route, graph: ^Dependency_Graph, policy: Failure_Policy,
) -> bool {
	if s.phase != .Running || s.has_wave || !sched_is_live(s, t) || r.kind != .Fanout {return false}
	if graph == nil || r.n > MAX_DYNAMIC_ITEMS || r.c < 1 || r.c > MAX_CONCURRENCY {return false}
	if s.used > s.limit || r.n + 1 > s.limit - s.used {
		finish(s, .Step_Limit)
		return true
	}
	for &row, i in graph[:r.n] {
		if row.mapped && (r.n != 2 || row.worker >= MAX_STEPS ||
		   (i == 0 && u32(row.worker) != r.worker) || (i == 1 && u32(row.worker) == r.worker)) {return false}
	}
	if r.n == 2 && graph[0].mapped != graph[1].mapped {return false}
	h := &s.dependencies
	if r.n > u32(len(h.rows)) - h.used {return false}
	h.windows[t.serial-1] = {start = u16(h.used), count = u16(r.n), present = true}
	copy(h.rows[h.used:][:r.n], graph[:r.n])
	h.used += r.n
	if !sched_open_dynamic(s, t, r) {return false}
	if r.n != 0 {
		s.wave.dependencies = true
		s.wave.failure_policy = policy
		s.wave.pending = r.n
	}
	return true
}

@(private)
dependency_issue :: proc "contextless" (s: ^Sched) -> (Ticket, bool) {
	w := &s.wave
	if s.live_n >= w.c || w.pending == 0 {return {}, false}
	if s.used > s.limit || w.pending + 1 > s.limit - s.used {
		finish(s, .Step_Limit)
		return {}, false
	}
	for &row, i in dependency_rows(s, w.id) {
		if row.status != .Pending || !branch_ready(row.parents, w.accepted) {continue}
		step := dependency_worker(row, w.worker)
		if step >= MAX_STEPS {return {}, false}
		s.used += 1
		w.pending -= 1
		t := Ticket{run_id = s.run_id, serial = s.used, step = step, wave = w.id, item = u32(i)}
		row.status = .Live
		sched_add_live(s, t)
		return t, true
	}
	return {}, false
}

@(private)
dependency_worker :: proc "contextless" (row: Dependency_Branch, fallback: u32) -> u32 {
	return u32(row.worker) if row.mapped else fallback
}

// Checked also on dispatch and settlement, before either can use a worker key.
sched_dependency_live :: proc "contextless" (s: ^Sched, t: Ticket) -> bool {
	if !s.has_wave || !s.wave.dependencies || t.wave != s.wave.id || !sched_is_live(s, t) {return false}
	rows := dependency_rows(s, t.wave)
	return int(t.item) < len(rows) && rows[t.item].status == .Live &&
		(!rows[t.item].mapped || t.step == dependency_worker(rows[t.item], s.wave.worker)) && branch_ready(rows[t.item].parents, s.wave.accepted)
}

@(private)
dependency_finish_if_drained :: proc "contextless" (s: ^Sched) {
	w := &s.wave
	if s.live_n != 0 || w.pending != 0 {return}
	if w.has_losses && w.failure_policy == .Collect_All {
		finish(s, .Failed)
		return
	}
	s.has_ready, s.ready = true, w.join
	s.has_wave = false
	s.joins += 1
}

@(private)
dependency_success :: proc "contextless" (s: ^Sched, t: Ticket) -> bool {
	if !sched_dependency_live(s, t) {return false}
	row := &dependency_rows(s, t.wave)[t.item]
	row.status, row.success_serial = .Completed, u16(t.serial)
	branch_add(&s.wave.accepted, t.item)
	sched_remove_live(s, t)
	dependency_finish_if_drained(s)
	return true
}

sched_dependency_fail :: proc "contextless" (s: ^Sched, t: Ticket, may_retry: bool) -> bool {
	if !sched_dependency_live(s, t) {return false}
	w := &s.wave
	rows := dependency_rows(s, t.wave)
	row := &rows[t.item]
	sched_remove_live(s, t)
	if may_retry && !row.retried && s.used <= s.limit && w.pending + 2 <= s.limit - s.used {
		row.status, row.retried = .Pending, true
		w.pending += 1
		return true
	}
	row.status = .Failed
	w.has_losses = true
	branch_add(&w.lost, t.item)
	for {
		before := w.pending
		for &branch, i in rows {
			if branch.status != .Pending {continue}
			for word in 0 ..< len(w.lost) {
				if branch.parents[word] & w.lost[word] == 0 {continue}
				branch.status = .Skipped
				branch_add(&w.lost, u32(i))
				w.pending -= 1
				break
			}
		}
		if before == w.pending {break}
	}
	if w.failure_policy == .Fail_Fast {finish(s, .Failed)}
	else {dependency_finish_if_drained(s)}
	return true
}
