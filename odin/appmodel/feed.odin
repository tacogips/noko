// The worker: one job at a time, actions before reads. It alone calls the
// sources.
package appmodel

import "core:time"

import appservice "../appservice"

hub_service :: proc(h: ^Hub) -> appservice.Service {
	return appservice.Service{name = "feed", policy = .On_Failure, run = hub_run, data = h, signal = &h.signal}
}

@(private)
Worker :: struct {
	states: [MAX_SECTIONS]rawptr,
	open:   Sections,
	soon:   Sections, // read as soon as possible
	retry:  Sections, // open was refused: wait the hidden period
	full:   Sections,
	last:   [MAX_SECTIONS]time.Tick, // end of the last read or open attempt
}

@(private)
period_of :: proc(w: ^Worker, h: ^Hub, i: int, visible: bool) -> time.Duration {
	if i in w.soon {return 0}
	ms := h.sources[i].visible_ms if visible && !(i in w.retry) else h.sources[i].hidden_ms
	return time.Duration(ms) * time.Millisecond
}

// The section whose read is due first, and how long until then.
@(private)
next_read :: proc(w: ^Worker, h: ^Hub, visible: bool) -> (section: int, wait: time.Duration) {
	section = -1
	wait = time.Duration(MAX_PERIOD_MS) * time.Millisecond
	now := time.tick_now()
	for i in 0 ..< h.count {
		left := period_of(w, h, i, visible) - time.tick_diff(w.last[i], now)
		if section < 0 || left < wait {
			section, wait = i, left
		}
	}
	return
}

@(private)
failed_health :: proc(text: string) -> Health {
	health := Health{failed = true}
	problem_set(&health.problem, text)
	return health
}

@(private)
read_section :: proc(w: ^Worker, h: ^Hub, i: int, signal: ^appservice.Signal) {
	source := &h.sources[i]
	w.soon -= {i}
	w.retry -= {i}
	defer w.last[i] = time.tick_now()
	if !(i in w.open) {
		state, ok := source.open(h.env, h.allocator)
		if !ok {
			w.retry += {i}
			set_health(h, i, failed_health("This screen could not start."))
			return
		}
		w.states[i] = state
		w.open += {i}
	}
	snapshot, draft, ok := snapshot_begin(h)
	if !ok {
		set_health(h, i, failed_health("Not enough memory."))
		return
	}
	full := i in w.full
	w.full -= {i}
	problem: Problem
	status := source.read(w.states[i], full, signal, &draft, &problem)
	if desktop_observe(h.env.desktop) != h.worker_selection {
		snapshot_free(snapshot, h.allocator)
		return
	}
	read_complete(h, i, snapshot, draft, status, problem)
	#partial switch status {
	case .More: w.soon += {i}
	case .Failed:
		if full {w.full += {i}} // the refresh is not done yet
	}
}

// The end of one read, for the worker and for the tests that drive a source
// themselves. It owns snapshot from here on: it is published or freed. The
// health of the section is that of this read.
read_complete :: proc(h: ^Hub, section: int, snapshot: ^Snapshot, draft: Draft, status: Read_Status, problem: Problem) {
	switch status {
	case .Unchanged:
		snapshot_free(snapshot, h.allocator)
		set_health(h, section, {})
	case .Published, .More:
		hub_publish(h, section, snapshot, draft)
		set_health(h, section, {})
	case .Failed, .Damaged:
		snapshot_free(snapshot, h.allocator)
		set_health(h, section, {failed = true, problem = problem})
	}
}

@(private)
act_on :: proc(w: ^Worker, h: ^Hub, action: Action, signal: ^appservice.Signal) {
	code := CODE_UNSUPPORTED
	i := action.section
	if h.env.desktop != nil && (action.selection == {} || action.selection != h.worker_selection ||
	   action.selection != desktop_observe(h.env.desktop)) {
		hub_finish_action(h, action, CODE_STOPPED, {state = .Stale} if action.desktop != {} else Desktop_Outcome{})
		return
	}
	if action.desktop != {} {
		out := Desktop_Outcome{state = .Stale}
		if action.desktop.stamp == desktop_observe(h.env.desktop) {
			out.state = .Refused
			if i in w.open && h.sources[i].desktop_act != nil {
				out = h.sources[i].desktop_act(w.states[i], action, signal)
			}
		}
		hub_finish_action(h, action, code, out)
		w.soon += {i}
		return
	}
	if i in w.open && h.sources[i].act != nil {
		code = h.sources[i].act(w.states[i], action, signal)
	}
	hub_finish_action(h, action, code)
	w.soon += {i}
}

@(private)
hub_run :: proc(data: rawptr, signal: ^appservice.Signal) -> string {
	h := (^Hub)(data)
	w: Worker
	for i in 0 ..< h.count {
		w.soon += {i}
	}
	for !appservice.signal_stopped(signal) {
		stamp := desktop_observe(h.env.desktop)
		if stamp != h.worker_selection {
			h.worker_selection = stamp
			hub_invalidate_selection(h)
			for i in 0 ..< h.count {
				if i in w.open {
					if reset := h.sources[i].selection_changed; reset != nil {
						reset(w.states[i])
					} else {
						h.sources[i].close(w.states[i])
						w.states[i] = nil
						w.open -= {i}
					}
				}
				w.soon += {i}
				w.full += {i}
			}
		}
		flags := take_flags(h)
		w.soon += flags.refresh
		w.full += flags.refresh
		if action, ok := hub_begin_action(h); ok {
			act_on(&w, h, action, signal)
		} else {
			section, wait := next_read(&w, h, flags.visible)
			if section >= 0 && wait <= 0 && (h.env.desktop == nil || stamp != {}) {
				read_section(&w, h, section, signal)
			} else {
				ms := int((wait + time.Millisecond - 1) / time.Millisecond)
				if h.env.desktop != nil {ms = max(1, min(50, ms))}
				appservice.signal_wait(signal, ms)
				continue
			}
		}
		// hub_run owns this reset.
		free_all(context.temp_allocator)
	}
	// A stop by signal alone also settles what was accepted.
	_ = hub_stop(h)
	for i in 0 ..< h.count {
		if i in w.open {
			h.sources[i].close(w.states[i])
			w.states[i] = nil
		}
	}
	return ""
}
