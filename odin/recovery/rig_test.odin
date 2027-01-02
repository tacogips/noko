#+test
package recovery

import fr "../flowrun"
import rs "../runstate"

// Hand-built scheduler and reservations. These are fixtures for the decision
// package only; the external consumer in tests/recovery uses a real scheduler.
Rig :: struct {
	e, s, tmp: ^Engine,
	sched: fr.Sched,
	active: [2]rs.Active,
	active_n: int,
	head, now, rid, ref, seq, attempt: u64,
	prior_sched: fr.Sched,
	prior_gate: fr.Review_Gate,
	use_gate: bool,
	session: Session,
	teardown: Teardown,
	delay: u64,
}

RIG_START :: 1000

rig_identity :: proc() -> rs.Identity {
	return rs.Identity{run_id = 7, definition = {0 = 1}, policy = {0 = 2}}
}

rig_new :: proc(layers: [4]Layer = {}, deadline_ms: u64 = 1_000_000) -> ^Rig {
	r := new(Rig)
	r.e, r.s, r.tmp = new(Engine), new(Engine), new(Engine)
	l := layers
	if !l[3].stall_s.set {l[3].stall_s = Field{true, 10}}
	if !l[3].check_s.set {l[3].check_s = Field{true, 2}}
	if !l[3].grace_s.set {l[3].grace_s = Field{true, 5}}
	p, st := resolve_policy(l)
	assert(st == .Ok)
	h := rs.Header{identity = rig_identity(), limit = 200, start_ms = RIG_START, deadline_ms = deadline_ms}
	r.now, r.head, r.rid, r.ref = RIG_START, 10, 100, 1000
	r.sched = fr.Sched{admitted = true, run_id = 7, limit = 200, phase = .Running}
	r.session = Session{.Live_Conversational, 9}
	r.attempt = 0
	// The first reservation belongs to init, like any other fresh reservation.
	first := rig_reserve(r)
	assert(init(r.e, h, p, first, r.head, r.now) == .Ok)
	return r
}

rig_free :: proc(r: ^Rig) {
	free(r.e)
	free(r.s)
	free(r.tmp)
	free(r)
}

rig_reserve :: proc(r: ^Rig) -> rs.Key {
	r.attempt += 1
	r.sched.used += 1
	t := fr.Ticket{run_id = 7, serial = r.sched.used}
	key := rs.Key{identity = rig_identity(), ticket = t, attempt = r.attempt}
	r.sched.live[0], r.sched.live_n = t, 1
	r.active[0] = rs.Active{key = key, phase = .Reserved, reservation_revision = 2}
	r.active_n = 1
	r.seq = 0
	return key
}

rig_view :: proc(r: ^Rig) -> View {
	v := View{
		identity = rig_identity(), head_revision = r.head, route = 5, sched = &r.sched,
		active = r.active[:r.active_n], session = r.session, teardown = r.teardown,
		retry_delay_ms = r.delay,
	}
	if r.use_gate {v.prior = Prior{&r.prior_gate, &r.prior_sched}}
	return v
}

// Commit the candidate exactly as a host would after a durable commit.
rig_apply :: proc(r: ^Rig, req: Request, cancel := false) -> Result {
	v := rig_view(r)
	res := prepare(r.e, r.s, r.e.revision, &v, rs.Sample{now_ms = r.now, cancel = cancel}, req)
	if res.committed {
		r.e^ = r.s^
		r.head += 1
	}
	return res
}

rig_id :: proc(r: ^Rig) -> u64 {
	r.rid += 1
	return r.rid
}

rig_auth :: proc(r: ^Rig, id: u64, key: rs.Key, input: u64) -> Auth {
	r.ref += 2
	return Auth{request = id, key = key, input_rev = input, route = 5, revision = r.head, grant_ref = r.ref, charge_ref = r.ref + 1, units = 10, limit = 200}
}

rig_claim :: proc(r: ^Rig, key: rs.Key, input, bytes: u64, op := Op.Claim) -> Result {
	id := rig_id(r)
	req := Request{id = id, op = op, key = key, input_rev = input, final_bytes = bytes}
	if op == .Retry {req.parent = r.e.attempts[r.e.attempt_n - 1].key}
	req.auth = rig_auth(r, id, key, input)
	return rig_apply(r, req)
}

rig_start :: proc(r: ^Rig, key: rs.Key) -> Result {
	r.seq += 1
	res := rig_apply(r, Request{id = rig_id(r), op = .Start, key = key, seq = r.seq})
	if res.status == .Applied {r.active[0].phase = .Dispatched}
	return res
}

rig_beat :: proc(r: ^Rig, key: rs.Key) -> Result {
	r.seq += 1
	return rig_apply(r, Request{id = rig_id(r), op = .Heartbeat, key = key, seq = r.seq})
}

rig_work :: proc(r: ^Rig, key: rs.Key) -> Result {
	r.seq += 1
	return rig_apply(r, Request{id = rig_id(r), op = .Progress, key = key, seq = r.seq, progress = .Tool})
}

rig_done :: proc(r: ^Rig, key: rs.Key, o: Outcome) -> Result {
	r.seq += 1
	return rig_apply(r, Request{id = rig_id(r), op = .Complete, key = key, seq = r.seq, outcome = o})
}

rig_tick :: proc(r: ^Rig) -> Result {
	id := rig_id(r)
	req := Request{id = id, op = .Tick}
	if i := live_index(r.e); i >= 0 {
		a := r.e.attempts[i]
		req.auth = rig_auth(r, id, a.key, a.input_rev)
	}
	return rig_apply(r, req)
}

rig_nudge :: proc(r: ^Rig, key: rs.Key, ordinal: u32, n: Nudge_Result) -> Result {
	return rig_apply(r, Request{id = rig_id(r), op = .Nudge_Result, key = key, ordinal = ordinal, nudge = n})
}

rig_fence :: proc(r: ^Rig, key: rs.Key, good := true) -> Result {
	r.teardown = Teardown{key = key, exited = good, joined = good, retired = good, effects = Effects_State.None_Outstanding}
	if !good {r.teardown.effects = .Unknown}
	return rig_apply(r, Request{id = rig_id(r), op = .Stop_Confirmed, key = key})
}

rig_usage :: proc(r: ^Rig, key: rs.Key, present: bool, units: u64) -> Result {
	return rig_apply(r, Request{id = rig_id(r), op = .Usage, key = key, cost = Cost{present, units}})
}

// Reach a started, dispatched first attempt.
rig_running :: proc(r: ^Rig) -> rs.Key {
	key := r.e.first
	res := rig_claim(r, key, 1, 100)
	assert(res.status == .Applied && res.effect.kind == .Launch)
	res = rig_start(r, key)
	assert(res.status == .Applied)
	return key
}
