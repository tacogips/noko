package appmodel

import "core:mem"
import "core:mem/virtual"
import "core:sync"

import appservice "../appservice"

// Heap allocated; the worker and the main thread hold its address. sources,
// env and allocator are set before the worker starts and never change.
Hub :: struct {
	signal:       appservice.Signal,
	allocator:    mem.Allocator,
	env:          Env,
	sources:      []Source, // owned copy
	count:        int,

	mutex:        sync.Mutex,
	author_input: Author_Input,
	// Everything below is guarded by mutex.
	desktop_input: Desktop_Input,
	desktop_running: u64,
	worker_selection: Desktop_Stamp, // feed thread only
	pending:      [MAX_SECTIONS]^Snapshot,
	health:       [MAX_SECTIONS]Health,
	read_selection: [MAX_SECTIONS]Desktop_Stamp,
	health_dirty: Sections,
	finished:     [MAX_SECTIONS]u64, // ticket of the last action that ran
	queue:        [MAX_ACTIONS]Action,
	queue_first:  int,
	queued:       int,
	running:      int,
	outcomes:     [MAX_ACTIONS]Outcome,
	outcome_first: int,
	outcome_count: int,
	next_ticket:  u64,
	revision:     u64,
	refresh:      Sections,
	visible:      bool,
	room:         int, // MAX_ACTIONS; a replay may narrow it
	stopped:      bool, // no action is accepted or started again
	abandoned:    int, // queued actions that hub_stop settled unrun

	fresh:        bool, // atomic: the model has something to take
}

// Copies sources. Refuses more than MAX_SECTIONS, an empty or repeated id, a
// nil open, read or close, and a period outside the limits. A section is the
// index in sources.
hub_create :: proc(env: Env, sources: []Source, a: mem.Allocator) -> (^Hub, bool) {
	if len(sources) > MAX_SECTIONS {return nil, false}
	for source, i in sources {
		if source.id == "" || source.open == nil || source.read == nil || source.close == nil {return nil, false}
		for period in ([2]int{source.visible_ms, source.hidden_ms}) {
			if period < MIN_PERIOD_MS || period > MAX_PERIOD_MS {return nil, false}
		}
		for other in sources[:i] {
			if other.id == source.id {return nil, false}
		}
	}
	h, herr := new(Hub, a)
	if herr != nil {return nil, false}
	copied, cerr := make([]Source, len(sources), a)
	if cerr != nil {
		free(h, a)
		return nil, false
	}
	copy(copied, sources)
	h.allocator = a
	h.env = env
	h.env.desktop_hub = h if env.desktop != nil else nil
	h.env.authoring_hub = h if env.workflow_authoring else nil
	h.sources = copied
	h.count = len(copied)
	h.room = MAX_ACTIONS
	return h, true
}

// Only after the supervisor joined the worker, and after model_destroy.
hub_destroy :: proc(h: ^Hub) {
	if h == nil {return}
	for i in 0 ..< h.count {
		snapshot_free(h.pending[i], h.allocator)
		h.pending[i] = nil
	}
	author_input_clear(h)
	desktop_input_clear(h)
	a := h.allocator
	delete(h.sources, a)
	free(h, a)
}

// An empty snapshot for a source to fill, and the draft that names its arena.
snapshot_begin :: proc(h: ^Hub) -> (snapshot: ^Snapshot, draft: Draft, ok: bool) {
	s, err := new(Snapshot, h.allocator)
	if err != nil {return nil, {}, false}
	if virtual.arena_init_growing(&s.arena) != nil {
		free(s, h.allocator)
		return nil, {}, false
	}
	return s, Draft{allocator = virtual.arena_allocator(&s.arena)}, true
}

snapshot_free :: proc(s: ^Snapshot, a: mem.Allocator) {
	if s == nil {return}
	virtual.arena_destroy(&s.arena)
	free(s, a)
}

// Takes ownership of snapshot. A pending snapshot that was not taken is replaced
// and freed.
hub_publish :: proc(h: ^Hub, section: int, snapshot: ^Snapshot, draft: Draft) {
	if section < 0 || section >= h.count || draft.data == nil {
		snapshot_free(snapshot, h.allocator)
		return
	}
	snapshot.data = draft.data
	snapshot.type = draft.type
	sync.mutex_lock(&h.mutex)
	h.revision += 1
	snapshot.revision = h.revision
	snapshot.selection = h.worker_selection
	when MUTANT == "revision_skew" {
		snapshot.revision = h.revision + 1
	}
	old := h.pending[section]
	h.pending[section] = snapshot
	sync.atomic_store_explicit(&h.fresh, true, .Release)
	sync.mutex_unlock(&h.mutex)
	snapshot_free(old, h.allocator)
}

@(private)
set_health :: proc(h: ^Hub, section: int, health: Health) {
	sync.mutex_lock(&h.mutex)
	defer sync.mutex_unlock(&h.mutex)
	health := health
	// One worker runs actions and reads in turn, so what has finished by now
	// finished before this read began.
	health.acted = h.finished[section]
	health.failures = h.health[section].failures
	if health.failed && !h.health[section].failed && health.failures < max(u64) {health.failures += 1}
	if h.health[section] == health && h.read_selection[section] == h.worker_selection {return}
	h.read_selection[section] = h.worker_selection
	h.health[section] = health
	h.health_dirty += {section}
	sync.atomic_store_explicit(&h.fresh, true, .Release)
}

// Ends the admission and start of actions. Each queued action gets one outcome
// with CODE_STOPPED instead of running; a running one still finishes. Returns
// how many were settled that way, the same on every later call.
hub_stop :: proc(h: ^Hub) -> (abandoned: int) {
	sync.mutex_lock(&h.mutex)
	if !h.stopped {
		h.stopped = true
		author_input_clear(h)
		desktop_input_clear(h)
		// hub_post keeps room for the outcome of every accepted action.
		for h.queued > 0 && h.outcome_count < MAX_ACTIONS {
			action := h.queue[h.queue_first]
			h.queue_first = (h.queue_first + 1) % MAX_ACTIONS
			h.queued -= 1
			push_outcome(h, action, CODE_STOPPED)
			h.abandoned += 1
		}
	}
	abandoned = h.abandoned
	sync.mutex_unlock(&h.mutex)
	appservice.signal_notify(&h.signal)
	return
}

// The caller holds h.mutex and has room for the outcome.
@(private)
push_outcome :: proc(h: ^Hub, action: Action, code: u8, desktop := Desktop_Outcome{}) {
	desktop := desktop
	if action.desktop != {} {
		if desktop.key != {} && desktop.key != action.desktop {desktop = {state = .Stale}}
		desktop.key = action.desktop
		if desktop.run != nil && !run_reference_valid(desktop.run) {desktop = {key = action.desktop, state = .Indeterminate}}
		if desktop.state == .None {desktop.state = .Refused}
	}
	h.outcomes[(h.outcome_first + h.outcome_count) % MAX_ACTIONS] = {
		ticket  = action.ticket,
		section = action.section,
		code    = code,
		desktop = desktop,
		selection = action.selection,
		key     = action.key,
	}
	h.outcome_count += 1
	sync.atomic_store_explicit(&h.fresh, true, .Release)
}

// False when there is no room or after hub_stop: an accepted action always gets
// one outcome.
hub_post :: proc(h: ^Hub, section: int, verb: u8, key: u64, expected := Desktop_Stamp{}) -> (ticket: u64, ok: bool) {
	if section < 0 || section >= h.count {return 0, false}
	{
		sync.mutex_lock(&h.mutex)
		defer sync.mutex_unlock(&h.mutex)
		stamp := desktop_observe(h.env.desktop)
		if h.stopped || h.next_ticket == max(u64) || (expected != {} && stamp != expected) {return 0, false}
		used := h.queued + h.running + h.outcome_count
		when MUTANT == "queue_room" {
			used = h.queued
		}
		if used >= h.room || h.queued >= MAX_ACTIONS {return 0, false}
		h.next_ticket += 1
		ticket = h.next_ticket
		h.queue[(h.queue_first + h.queued) % MAX_ACTIONS] = {ticket = ticket, section = section, verb = verb, key = key, selection = stamp}
		h.queued += 1
	}
	appservice.signal_notify(&h.signal)
	return ticket, true
}

// The oldest queued action, now counted as running.
hub_begin_action :: proc(h: ^Hub) -> (action: Action, ok: bool) {
	sync.mutex_lock(&h.mutex)
	defer sync.mutex_unlock(&h.mutex)
	if h.stopped || h.queued == 0 {return {}, false}
	action = h.queue[h.queue_first]
	h.queue_first = (h.queue_first + 1) % MAX_ACTIONS
	h.queued -= 1
	h.running += 1
	if action.desktop != {} {h.desktop_running = action.ticket}
	return action, true
}

hub_finish_action :: proc(h: ^Hub, action: Action, code: u8, desktop := Desktop_Outcome{}) {
	sync.mutex_lock(&h.mutex)
	defer sync.mutex_unlock(&h.mutex)
	h.running -= 1
	if h.desktop_running == action.ticket {h.desktop_running = 0}
	if h.desktop_input.action.ticket == action.ticket {desktop_input_clear(h)}
	if h.author_input.action.ticket == action.ticket {author_input_clear(h)}
	if action.section >= 0 && action.section < MAX_SECTIONS {h.finished[action.section] = action.ticket}
	// hub_post keeps room for this; the test only matters for a broken caller.
	if h.outcome_count >= MAX_ACTIONS {return}
	push_outcome(h, action, code, desktop)
}

// The next read of every section is full.
hub_refresh :: proc(h: ^Hub) {
	sync.mutex_lock(&h.mutex)
	for i in 0 ..< h.count {
		h.refresh += {i}
	}
	sync.mutex_unlock(&h.mutex)
	appservice.signal_notify(&h.signal)
}

// Request a full read of the one local source that published an effect.
hub_refresh_source :: proc(h: ^Hub, id: string) {
	for i in 0..<h.count {
		if h.sources[i].id != id {continue}
		sync.mutex_lock(&h.mutex)
		h.refresh += {i}
		sync.mutex_unlock(&h.mutex)
		appservice.signal_notify(&h.signal)
		return
	}
}

hub_set_visible :: proc(h: ^Hub, visible: bool) {
	sync.mutex_lock(&h.mutex)
	changed := h.visible != visible
	h.visible = visible
	sync.mutex_unlock(&h.mutex)
	if changed {appservice.signal_notify(&h.signal)}
}

// Main thread only.
Model :: struct {
	hub:     ^Hub, // lifetime: the hub outlives the model
	current: [MAX_SECTIONS]^Snapshot,
	selection: Desktop_Stamp,
	health:  [MAX_SECTIONS]Health,
}

@(private)
nothing_left :: proc(h: ^Hub) -> bool {
	// Caller holds h.mutex.
	if h.outcome_count > 0 || h.health_dirty != {} {return false}
	for i in 0 ..< h.count {
		if h.pending[i] != nil {return false}
	}
	return true
}

// Moves the finished snapshots into the model. The sections that changed hold
// other data or health than before; every earlier borrow of theirs is over.
model_take :: proc(m: ^Model) -> (changed: Sections) {
	h := m.hub
	stamp := desktop_observe(h.env.desktop)
	selection_changed := stamp != m.selection
	if !selection_changed && !sync.atomic_load_explicit(&h.fresh, .Acquire) {return {}}
	m.selection = stamp
	old, stale: [MAX_SECTIONS]^Snapshot
	sync.mutex_lock(&h.mutex)
	for i in 0 ..< h.count {
		if h.pending[i] != nil && h.pending[i].selection != stamp {
			stale[i], h.pending[i] = h.pending[i], nil
		}
		if h.pending[i] != nil || selection_changed {
			old[i] = m.current[i]
			m.current[i] = h.pending[i]
			h.pending[i] = nil
			changed += {i}
		}
		if selection_changed {m.health[i] = {}}
		if i in h.health_dirty && h.read_selection[i] == stamp && m.health[i] != h.health[i] {
			m.health[i] = h.health[i]
			changed += {i}
		}
	}
	h.health_dirty = {}
	if h.outcome_count == 0 {sync.atomic_store_explicit(&h.fresh, false, .Release)}
	sync.mutex_unlock(&h.mutex)
	for snapshot in old {
		snapshot_free(snapshot, h.allocator)
	}
	for snapshot in stale {snapshot_free(snapshot, h.allocator)}
	return
}

model_outcome :: proc(m: ^Model) -> (Outcome, bool) {
	h := m.hub
	if !sync.atomic_load_explicit(&h.fresh, .Acquire) {return {}, false}
	sync.mutex_lock(&h.mutex)
	defer sync.mutex_unlock(&h.mutex)
	if h.outcome_count == 0 {return {}, false}
	outcome := h.outcomes[h.outcome_first]
	h.outcome_first = (h.outcome_first + 1) % MAX_ACTIONS
	h.outcome_count -= 1
	if nothing_left(h) {sync.atomic_store_explicit(&h.fresh, false, .Release)}
	return outcome, true
}

// nil: no data yet.
@(private)
snapshot_of :: proc(m: ^Model, id: string) -> ^Snapshot {
	for i in 0 ..< m.hub.count {
		if m.hub.sources[i].id == id {return m.current[i]}
	}
	return nil
}

// The data of the source with this id, borrowed until the next model_take.
// False: no data yet, or another type.
model_data :: proc(m: ^Model, id: string, $T: typeid) -> (^T, bool) {
	snapshot := snapshot_of(m, id)
	if snapshot == nil || snapshot.type != typeid_of(T) {return nil, false}
	return (^T)(snapshot.data), true
}

// The health of the source with this id, borrowed until the next model_take.
// False: there is no such source.
model_health :: proc(m: ^Model, id: string) -> (^Health, bool) {
	for i in 0 ..< m.hub.count {
		if m.hub.sources[i].id == id {return &m.health[i], true}
	}
	return nil, false
}

// The publication number of the data of this source, 0 none. No two
// publications share one, which their addresses may.
model_revision :: proc(m: ^Model, id: string) -> u64 {
	snapshot := snapshot_of(m, id)
	return snapshot.revision if snapshot != nil else 0
}

model_destroy :: proc(m: ^Model) {
	for i in 0 ..< MAX_SECTIONS {
		snapshot_free(m.current[i], m.hub.allocator)
		m.current[i] = nil
	}
}

@(private)
Flags :: struct {
	refresh: Sections,
	visible: bool,
}

@(private)
take_flags :: proc(h: ^Hub) -> (flags: Flags) {
	sync.mutex_lock(&h.mutex)
	defer sync.mutex_unlock(&h.mutex)
	flags = {refresh = h.refresh, visible = h.visible}
	h.refresh = {}
	return
}

// Immutable composition inputs, borrowed for the lifetime of the hub.
hub_env :: proc(h: ^Hub) -> Env {return h.env}
