package placement

// Deterministic placement kernel for bounded offline workers (docs/migration/noko-worker-placement.md).
//
// One batch holds up to MAX_JOBS jobs and SLOTS worker slots. `step` takes the
// state and one typed event and returns the decision, the effect the host must
// carry out and the binding it concerns. Time and evidence are inputs. The
// package has no imports, no IO and no mutable globals.
//
// A slot stays owned from reservation until a verified stop, even after the
// job has published. Timeout, EOF and a stop message alone never free a slot.

MAX_JOBS :: 16
SLOTS :: 2
MAX_ATTEMPTS :: 2
MAX_CHARGES :: 32
MAX_LAUNCHES :: 32
ATTEMPT_MS :: 5000

Digest :: [32]u8

Phase :: enum u8 {
	Queued,
	Reserved,
	Ready,
	Charged,
	Lost,
	Done,
	Cancelled,
	Exhausted,
}

// A dispatch binding. Every live event carries the whole value.
Binding :: struct {
	idx:      u8,
	slot:     u8,
	epoch:    u32,
	attempt:  u8,
	gen:      u32,
	deadline: u64,
}

Job :: struct {
	phase:     Phase,
	b:         Binding, // the latest dispatch binding, zero before the first reservation
	charged:   u8,
	published: u8, // fresh publications of this job, at most one
	code:      u16, // classification result, valid when published
	digest:    Digest,
}

State :: struct {
	open:     bool,
	cancel:   bool,
	n:        u8,
	epoch:    u32,
	next_gen: u32,
	launches: u8,
	charges:  u8,
	jobs:     [MAX_JOBS]Job,
	owner:    [SLOTS]i8, // job index or -1, valid when open
}

Kind :: enum u8 {
	Open, // n jobs, epoch
	Takeover, // a new controller epoch
	Schedule, // now
	Ready, // b
	Authorize, // b, now
	Result, // b, now, code, digest
	Lost, // b
	Stopped, // b, a verified stop
	Cancel,
}

Event :: struct {
	kind:   Kind,
	b:      Binding,
	now:    u64,
	code:   u16,
	digest: Digest,
	n:      u8,
	epoch:  u32,
}

Decision :: enum u8 {
	Invalid,
	Opened,
	Epoch_Advanced,
	Reserved,
	Idle,
	Accepted,
	Fenced,
	Authorized,
	Refused_State,
	Refused_Cancelled,
	Refused_Late,
	Refused_Limit,
	Published,
	Duplicate,
	Conflict,
	Rejected_Cancelled,
	Rejected_Late,
	Marked_Lost,
	Stop_Freed,
	Retry_Queued,
	Cancelled_Job,
	Exhausted_Job,
	Cancel_Recorded,
	Cancel_Repeat,
}

Effect :: enum u8 {
	None,
	Launch, // start the worker for the returned binding
	Send_Go, // the charge is durable
	Send_Stop, // stop every active worker of the batch or the returned binding
	Ack, // the receipt is durable
}

terminal :: proc "contextless" (p: Phase) -> bool {
	return p == .Done || p == .Cancelled || p == .Exhausted
}

active :: proc "contextless" (p: Phase) -> bool {
	return p == .Reserved || p == .Ready || p == .Charged
}

// All jobs have a terminal row and no slot is held.
settled :: proc "contextless" (s: ^State) -> bool {
	if !s.open {return false}
	for i in 0 ..< int(s.n) {
		if !terminal(s.jobs[i].phase) {return false}
	}
	return s.owner[0] < 0 && s.owner[1] < 0
}

// The value of every fresh publication and charge counter is bounded and consistent.
invariant :: proc "contextless" (s: ^State) -> bool {
	if !s.open {return true}
	if s.n < 1 || s.n > MAX_JOBS {return false}
	charges: u32
	launches: u32
	for i in 0 ..< int(s.n) {
		j := &s.jobs[i]
		if (j.phase == .Done) != (j.published == 1) || j.published > 1 {return false}
		if j.charged > j.b.attempt || j.b.attempt > MAX_ATTEMPTS {return false}
		if j.phase == .Queued && j.b.attempt > 0 && j.b.attempt >= MAX_ATTEMPTS {return false}
		if s.cancel && j.phase == .Queued {return false}
		if j.phase == .Queued && (s.owner[0] == i8(i) || s.owner[1] == i8(i)) {return false}
		if (active(j.phase) || j.phase == .Lost) && (j.b.slot >= SLOTS || s.owner[j.b.slot] != i8(i)) {return false}
		charges += u32(j.charged)
		launches += u32(j.b.attempt)
	}
	for k in 0 ..< SLOTS {
		o := s.owner[k]
		if o >= 0 && (o >= i8(s.n) || s.jobs[o].b.slot != u8(k)) {return false}
	}
	return charges == u32(s.charges) && charges <= MAX_CHARGES && launches == u32(s.launches) && launches <= MAX_LAUNCHES
}

// Exactly equal to the latest binding of a job that is known to the batch.
@(private)
current :: proc "contextless" (s: ^State, b: Binding) -> bool {
	return s.open && int(b.idx) < int(s.n) && s.jobs[b.idx].b == b && b.attempt > 0
}

step :: proc "contextless" (s: ^State, ev: Event) -> (Decision, Effect, Binding) {
	switch ev.kind {
	case .Open:
		if s.open || ev.n < 1 || ev.n > MAX_JOBS {return .Invalid, .None, {}}
		s^ = State{open = true, n = ev.n, epoch = ev.epoch, owner = {-1, -1}}
		return .Opened, .None, {}
	case .Takeover:
		if !s.open || ev.epoch <= s.epoch {return .Invalid, .None, {}}
		s.epoch = ev.epoch
		// Work of the previous controller is fenced. Only a verified stop frees its slot.
		for i in 0 ..< int(s.n) {
			if active(s.jobs[i].phase) {s.jobs[i].phase = .Lost}
		}
		return .Epoch_Advanced, .Send_Stop, {}
	case .Schedule:
		if !s.open || s.cancel {return .Idle, .None, {}}
		idx := -1
		for i in 0 ..< int(s.n) {
			if s.jobs[i].phase == .Queued {
				idx = i
				break
			}
		}
		slot := -1
		for k in 0 ..< SLOTS {
			if s.owner[k] < 0 {
				slot = k
				break
			}
		}
		if idx < 0 || slot < 0 {return .Idle, .None, {}}
		j := &s.jobs[idx]
		if s.launches >= MAX_LAUNCHES || j.b.attempt >= MAX_ATTEMPTS || ev.now > max(u64) - ATTEMPT_MS {
			return .Refused_Limit, .None, {}
		}
		s.next_gen += 1
		s.launches += 1
		j.phase = .Reserved
		j.b = Binding {
			idx      = u8(idx),
			slot     = u8(slot),
			epoch    = s.epoch,
			attempt  = j.b.attempt + 1,
			gen      = s.next_gen,
			deadline = ev.now + ATTEMPT_MS,
		}
		s.owner[slot] = i8(idx)
		return .Reserved, .Launch, j.b
	case .Ready:
		if !s.open || int(ev.b.idx) >= int(s.n) {return .Fenced, .None, {}}
		j := &s.jobs[ev.b.idx]
		if j.b != ev.b || ev.b.attempt == 0 {return .Fenced, .None, {}}
		#partial switch j.phase {
		case .Reserved:
			j.phase = .Ready
			return .Accepted, .None, ev.b
		case .Ready, .Charged, .Done:
			return .Duplicate, .None, ev.b
		}
		return .Refused_State, .None, ev.b
	case .Authorize:
		if !current(s, ev.b) {return .Fenced, .None, {}}
		j := &s.jobs[ev.b.idx]
		#partial switch j.phase {
		case .Ready:
			if s.cancel {return .Refused_Cancelled, .None, ev.b}
			if ev.now >= j.b.deadline {return .Refused_Late, .None, ev.b}
			if s.charges >= MAX_CHARGES {return .Refused_Limit, .None, ev.b}
			// The charge is acknowledged work. No later event refunds it.
			j.charged += 1
			s.charges += 1
			j.phase = .Charged
			return .Authorized, .Send_Go, ev.b
		case .Charged, .Done:
			return .Duplicate, .None, ev.b
		}
		return .Refused_State, .None, ev.b
	case .Result:
		if !current(s, ev.b) {return .Fenced, .None, {}}
		j := &s.jobs[ev.b.idx]
		#partial switch j.phase {
		case .Done:
			if j.code == ev.code && j.digest == ev.digest {return .Duplicate, .Ack, ev.b}
			return .Conflict, .None, ev.b
		case .Charged:
			// Cancellation outranks a result that arrives in the same turn.
			if s.cancel {return .Rejected_Cancelled, .Send_Stop, ev.b}
			if ev.now >= j.b.deadline {return .Rejected_Late, .None, ev.b}
			j.phase = .Done
			j.published = 1
			j.code = ev.code
			j.digest = ev.digest
			return .Published, .Ack, ev.b
		}
		return .Refused_State, .None, ev.b
	case .Lost:
		if !current(s, ev.b) {return .Fenced, .None, {}}
		j := &s.jobs[ev.b.idx]
		if !active(j.phase) {return .Refused_State, .None, ev.b}
		j.phase = .Lost
		return .Marked_Lost, .Send_Stop, ev.b
	case .Stopped:
		if !current(s, ev.b) || s.owner[ev.b.slot] != i8(ev.b.idx) {return .Fenced, .None, {}}
		j := &s.jobs[ev.b.idx]
		s.owner[ev.b.slot] = -1
		if j.phase == .Done {return .Stop_Freed, .None, ev.b}
		// Verified stop. Work that never published may be retried or finalized.
		if s.cancel {
			j.phase = .Cancelled
			return .Cancelled_Job, .None, ev.b
		}
		if j.b.attempt < MAX_ATTEMPTS {
			j.phase = .Queued
			return .Retry_Queued, .None, ev.b
		}
		j.phase = .Exhausted
		return .Exhausted_Job, .None, ev.b
	case .Cancel:
		if !s.open {return .Invalid, .None, {}}
		if s.cancel {return .Cancel_Repeat, .Send_Stop, {}}
		s.cancel = true
		for i in 0 ..< int(s.n) {
			if s.jobs[i].phase == .Queued {s.jobs[i].phase = .Cancelled}
		}
		return .Cancel_Recorded, .Send_Stop, {}
	}
	return .Invalid, .None, {}
}
