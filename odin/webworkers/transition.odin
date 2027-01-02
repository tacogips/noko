// Package webworkers owns a bounded pool of local worker threads. This file is
// the pure decision: a value transition over the whole pool state with no
// threads, clock, storage or transport. pool.odin executes its effects.
// See docs/migration/noko-worker-settings.md.
package webworkers

SLOTS_MAX :: 4

Phase :: enum u8 {
	Stopped,
	Starting,
	Running,
	Stopping,
}

// A slot is owned from a committed spawn until its thread is joined.
Slot :: enum u8 {
	Free,
	Spawned, // owned, no readiness observed
	Ready, // live
	Exited, // owned, exit observed, not joined
}

Failure :: enum u8 {
	None,
	Spawn_Failed,
	Ready_Timeout,
	Unexpected_Exit,
}

Op :: enum u8 {
	Read,
	Write,
	Start,
	Stop,
	Shutdown,
	Spawned,
	Spawn_Failed,
	Ready,
	Ready_Timeout,
	Claim,
	Complete,
	Exit,
	Joined,
}

// Calls (Read, Write, Start, Stop) carry the caller's owner and write grant.
// Acknowledgements carry the generation and slot they were observed for.
Event :: struct {
	op:         Op,
	owner:      u64,
	grant:      bool,
	enabled:    bool,
	count:      u8,
	generation: u64,
	slot:       u8,
	result:     u32,
}

State :: struct {
	owner:      u64,
	ceiling:    u64, // last usable generation
	enabled:    bool,
	count:      u8,
	phase:      Phase,
	generation: u64,
	slots:      [SLOTS_MAX]Slot,
	queued:     bool,
	claim:      u8, // one-based slot holding the work item, 0 when none
	completed:  bool,
	result:     u32, // meaningful only when completed
	failure:    Failure,
}

Code :: enum u8 {
	Ok,
	Pending, // accepted, the pool is still starting or stopping
	Conflict,
	Forbidden,
	Invalid,
	Unavailable, // no generation is left
	Stale, // an event that no longer applies; nothing changed
}

// What the pool must do after a committed transition.
Effects :: struct {
	spawn:   bool, // create workers for the new generation
	enqueue: bool, // publish the one self-check item
	cancel:  bool, // wake every worker and ask it to exit
}

Snapshot :: struct {
	enabled:    bool,
	count:      u8,
	phase:      Phase,
	generation: u64,
	owned:      u8,
	live:       u8,
	queued:     u8,
	busy:       u8,
	completed:  u8,
	result:     u32,
	failure:    Failure,
}

// The guard made before every spawn. Proven in proofs/Bound.lean.
reserve :: proc(owned, target: u8) -> (next_owned: u8, ok: bool) {
	if owned < target && target >= 1 && target <= SLOTS_MAX {return owned + 1, true}
	return owned, false
}

initial :: proc(owner: u64, ceiling: u64 = max(u64)) -> State {
	return State{owner = owner, ceiling = ceiling, count = 1}
}

// The value the self-check must produce for a pool of this size.
self_check :: proc(count: u8) -> u32 {
	sum: u32
	for value in 1 ..= u32(count) {
		sum += value
	}
	return sum
}

snapshot_of :: proc(state: State) -> Snapshot {
	view := Snapshot {
		enabled    = state.enabled,
		count      = state.count,
		phase      = state.phase,
		generation = state.generation,
		queued     = 1 if state.queued else 0,
		busy       = 1 if state.claim != 0 else 0,
		completed  = 1 if state.completed else 0,
		result     = state.result,
		failure    = state.failure,
	}
	for slot in state.slots {
		if slot != .Free {view.owned += 1}
		if slot == .Ready {view.live += 1}
	}
	return view
}

@(private)
all_slots :: proc(state: State, want: Slot) -> bool {
	for i in 0 ..< int(state.count) {
		if state.slots[i] != want {return false}
	}
	return true
}

// Close admission to work and start reclaiming. A pool that owns nothing is
// stopped at once.
@(private)
begin_stop :: proc(state: ^State, why: Failure) -> Effects {
	if why != .None {state.failure = why}
	state.queued = false
	state.phase = .Stopping
	if all_slots(state^, .Free) {
		state.claim = 0
		state.phase = .Stopped
	}
	return {cancel = true}
}

// One decision. The input state is never changed. A refusal returns it as is.
transition :: proc(current: State, event: Event) -> (after: State, code: Code, effects: Effects) {
	state := current
	switch event.op {
	case .Read, .Write, .Start, .Stop:
		if event.owner != current.owner {return current, .Forbidden, {}}
		if event.op != .Read && !event.grant {return current, .Forbidden, {}}
	case .Shutdown:
	case .Spawned, .Spawn_Failed, .Ready, .Ready_Timeout, .Claim, .Complete, .Exit, .Joined:
		if event.owner != current.owner || event.generation != current.generation || current.phase == .Stopped {
			return current, .Stale, {}
		}
	}
	slot := int(event.slot)
	in_range := slot < int(current.count)

	switch event.op {
	case .Read:
		return current, .Ok, {}
	case .Write:
		if event.count < 1 || event.count > SLOTS_MAX {return current, .Invalid, {}}
		if current.phase != .Stopped || !all_slots(current, .Free) {return current, .Conflict, {}}
		state.enabled, state.count = event.enabled, event.count
		return state, .Ok, {}
	case .Start:
		switch current.phase {
		case .Starting: return current, .Pending, {}
		case .Running: return current, .Ok, {}
		case .Stopping: return current, .Conflict, {}
		case .Stopped:
		}
		if !current.enabled {return current, .Conflict, {}}
		if current.generation >= current.ceiling {return current, .Unavailable, {}}
		state.generation += 1
		state.phase = .Starting
		state.queued, state.completed = false, false
		state.claim, state.result = 0, 0
		state.failure = .None
		return state, .Pending, {spawn = true}
	case .Stop, .Shutdown:
		switch current.phase {
		case .Stopped: return current, .Ok, {}
		case .Stopping: return current, .Pending, {}
		case .Starting, .Running:
		}
		effects = begin_stop(&state, .None)
		code = .Pending
		if state.phase == .Stopped {code = .Ok}
		return state, code, effects
	case .Spawned:
		if current.phase != .Starting || !in_range || current.slots[slot] != .Free {return current, .Stale, {}}
		if _, room := reserve(snapshot_of(current).owned, current.count); !room {return current, .Stale, {}}
		state.slots[slot] = .Spawned
		return state, .Ok, {}
	case .Spawn_Failed:
		if current.phase != .Starting {return current, .Stale, {}}
		effects = begin_stop(&state, .Spawn_Failed)
		return state, .Ok, effects
	case .Ready:
		if current.phase != .Starting || !in_range || current.slots[slot] != .Spawned {return current, .Stale, {}}
		state.slots[slot] = .Ready
		if all_slots(state, .Ready) {
			state.phase = .Running
			state.queued = true
			effects.enqueue = true
		}
		return state, .Ok, effects
	case .Ready_Timeout:
		if current.phase != .Starting {return current, .Stale, {}}
		effects = begin_stop(&state, .Ready_Timeout)
		return state, .Ok, effects
	case .Claim:
		if current.phase != .Running || !in_range || !current.queued || current.slots[slot] != .Ready {
			return current, .Stale, {}
		}
		state.queued = false
		state.claim = event.slot + 1
		return state, .Ok, {}
	case .Complete:
		// A claim made before a stop may still drain.
		if !in_range || current.claim != event.slot + 1 || current.slots[slot] != .Ready {return current, .Stale, {}}
		if event.result != self_check(current.count) {return current, .Invalid, {}}
		state.claim = 0
		state.completed = true
		state.result = event.result
		return state, .Ok, {}
	case .Exit:
		if !in_range || (current.slots[slot] != .Spawned && current.slots[slot] != .Ready) {return current, .Stale, {}}
		// The claim is retired before the worker stops counting as live.
		if current.claim == event.slot + 1 {state.claim = 0}
		state.slots[slot] = .Exited
		if current.phase != .Stopping {effects = begin_stop(&state, .Unexpected_Exit)}
		return state, .Ok, effects
	case .Joined:
		if !in_range || current.slots[slot] != .Exited {return current, .Stale, {}}
		state.slots[slot] = .Free
		if state.phase == .Stopping && all_slots(state, .Free) {state.phase = .Stopped}
		return state, .Ok, {}
	}
	return current, .Stale, {}
}
