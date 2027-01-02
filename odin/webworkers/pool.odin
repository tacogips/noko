package webworkers

// The private pool machinery. One thread, the caller, owns every decision: it
// calls, polls, joins and destroys. Workers only write their own mailbox under
// the pool mutex and never decide anything.

import "core:mem"
import "core:sync"
import "core:thread"
import "core:time"

READY_LIMIT :: 5 * time.Second

// Effect injection for tests. A nil hook succeeds. A false result makes that
// one effect fail. No hook can change a decision.
Hooks :: struct {
	user:  rawptr,
	spawn: proc(user: rawptr, slot: int) -> bool, // caller thread, before creating a worker
	start: proc(user: rawptr, slot: int) -> bool, // worker thread, before readiness
	work:  proc(user: rawptr, slot: int) -> bool, // worker thread, while holding the claim
}

Options :: struct {
	owner:       u64,
	ceiling:     u64, // 0 selects the u64 maximum
	ready_limit: time.Duration, // 0 selects READY_LIMIT
	hooks:       Hooks,
}

// Join accounting for observers.
Counts :: struct {
	spawned, joined: u64,
}

// Opaque owner. Release with destroy.
Pool :: struct {
	state: rawptr,
}

@(private)
Worker :: struct {
	pool:       ^Pool_State,
	index:      int,
	handle:     ^thread.Thread,
	// Written by the worker under the mutex.
	ready:      bool,
	claimed:    bool,
	finished:   bool,
	exited:     bool,
	result:     u32,
	// What the caller has already turned into events.
	seen_ready: bool,
	seen_claim: bool,
	seen_done:  bool,
}

@(private)
Pool_State :: struct {
	state:       State,
	allocator:   mem.Allocator,
	ready_limit: time.Duration,
	hooks:       Hooks,
	started:     time.Tick,
	counts:      Counts,
	mutex:       sync.Mutex,
	cond:        sync.Cond,
	// Shared with workers under the mutex.
	cancel:      bool,
	queued:      bool,
	size:        u8,
	workers:     [SLOTS_MAX]Worker,
}

create :: proc(options: Options, allocator := context.allocator) -> (pool: Pool, ok: bool) {
	p, err := new(Pool_State, allocator)
	if err != nil || p == nil {return {}, false}
	p.state = initial(options.owner, options.ceiling if options.ceiling != 0 else max(u64))
	p.allocator = allocator
	p.ready_limit = options.ready_limit if options.ready_limit != 0 else READY_LIMIT
	p.hooks = options.hooks
	return Pool{p}, true
}

// Cancel, join every worker and free the pool. Safe in every phase and on an
// already destroyed pool.
destroy :: proc(pool: ^Pool) {
	p := (^Pool_State)(pool.state)
	if p == nil {return}
	apply(p, Event{op = .Shutdown})
	for p.state.phase != .Stopped {
		observe(p)
		if p.state.phase != .Stopped {time.sleep(time.Millisecond)}
	}
	allocator := p.allocator
	free(p, allocator)
	pool.state = nil
}

// One caller request. Only Read, Write, Start and Stop are accepted, so a
// caller cannot report worker progress. event.generation and slot are ignored.
call :: proc(pool: Pool, event: Event) -> (view: Snapshot, code: Code) {
	p := (^Pool_State)(pool.state)
	if p == nil {return {}, .Unavailable}
	switch event.op {
	case .Read, .Write, .Start, .Stop:
	case .Shutdown, .Spawned, .Spawn_Failed, .Ready, .Ready_Timeout, .Claim, .Complete, .Exit, .Joined:
		return snapshot_of(p.state), .Invalid
	}
	observe(p)
	before := p.state.generation
	code = apply(p, event)
	// A spawn that failed inside this very start is a resource failure.
	if event.op == .Start && p.state.generation != before && p.state.failure == .Spawn_Failed {
		code = .Unavailable
	}
	return snapshot_of(p.state), code
}

// Turn pending worker acknowledgements and deadlines into decisions. It never
// waits for a worker that has not reported its exit.
poll :: proc(pool: Pool) {
	p := (^Pool_State)(pool.state)
	if p != nil {observe(p)}
}

snapshot :: proc(pool: Pool) -> Snapshot {
	p := (^Pool_State)(pool.state)
	if p == nil {return {}}
	return snapshot_of(p.state)
}

counts :: proc(pool: Pool) -> Counts {
	p := (^Pool_State)(pool.state)
	if p == nil {return {}}
	return p.counts
}

@(private)
apply :: proc(p: ^Pool_State, event: Event) -> Code {
	after, code, effects := transition(p.state, event)
	p.state = after
	if effects.cancel || effects.enqueue {
		sync.lock(&p.mutex)
		if effects.cancel {p.cancel, p.queued = true, false}
		if effects.enqueue {p.queued = true}
		sync.cond_broadcast(&p.cond)
		sync.unlock(&p.mutex)
	}
	if effects.spawn {spawn_all(p)}
	return code
}

@(private)
report :: proc(p: ^Pool_State, op: Op, slot: int = 0, result: u32 = 0) {
	apply(p, Event{op = op, owner = p.state.owner, generation = p.state.generation, slot = u8(slot), result = result})
}

@(private)
spawn_all :: proc(p: ^Pool_State) {
	// Every earlier worker is joined, so nothing else reads these fields.
	p.cancel, p.queued, p.size = false, false, p.state.count
	p.started = time.tick_now()
	for i in 0 ..< int(p.state.count) {
		if _, room := reserve(snapshot_of(p.state).owned, p.state.count); !room {return}
		w := &p.workers[i]
		w^ = Worker{pool = p, index = i}
		if p.hooks.spawn == nil || p.hooks.spawn(p.hooks.user, i) {
			context.allocator = p.allocator
			w.handle = thread.create(worker_main)
		}
		if w.handle == nil {
			report(p, .Spawn_Failed)
			return
		}
		w.handle.data = w
		p.counts.spawned += 1
		thread.start(w.handle)
		report(p, .Spawned, i)
	}
}

@(private)
observe :: proc(p: ^Pool_State) {
	for i in 0 ..< SLOTS_MAX {
		w := &p.workers[i]
		if w.handle == nil {continue}
		sync.lock(&p.mutex)
		ready, claimed, finished, exited, result := w.ready, w.claimed, w.finished, w.exited, w.result
		sync.unlock(&p.mutex)
		if ready && !w.seen_ready {
			w.seen_ready = true
			report(p, .Ready, i)
		}
		if claimed && !w.seen_claim {
			w.seen_claim = true
			report(p, .Claim, i)
		}
		if finished && !w.seen_done {
			w.seen_done = true
			report(p, .Complete, i, result)
		}
		if exited {
			report(p, .Exit, i)
			// The exit is acknowledged, so this join only reaps the thread.
			thread.join(w.handle)
			thread.destroy(w.handle)
			w.handle = nil
			p.counts.joined += 1
			report(p, .Joined, i)
		}
	}
	if p.state.phase == .Starting && time.tick_since(p.started) >= p.ready_limit {
		report(p, .Ready_Timeout)
	}
}

@(private)
worker_main :: proc(handle: ^thread.Thread) {
	w := (^Worker)(handle.data)
	p := w.pool
	proceed := p.hooks.start == nil || p.hooks.start(p.hooks.user, w.index)
	sync.lock(&p.mutex)
	if proceed {
		w.ready = true
		for !p.cancel {
			if !p.queued {
				sync.cond_wait(&p.cond, &p.mutex)
				continue
			}
			p.queued, w.claimed = false, true
			size := p.size
			sync.unlock(&p.mutex)
			proceed = p.hooks.work == nil || p.hooks.work(p.hooks.user, w.index)
			value := self_check(size)
			sync.lock(&p.mutex)
			if !proceed {break}
			w.result, w.finished = value, true
		}
	}
	w.exited = true
	sync.unlock(&p.mutex)
}
