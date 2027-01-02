package main

// ITF replay runner for odin/runprogress/model.qnt. It is an external
// consumer of the public packages. Each row decodes its operation and inputs
// once from `inp` and the expected observables once from `s`. Operations run
// through production runstate.prepare, recovery.prepare, runprogress.admit and
// runprogress.replacement_allowed against a real scheduler, a real monitored
// header and a real bound engine, exactly in the order the live coordinator
// uses them. The replacement facts, the evidence binding, the recovery view
// and every compared field are derived here from the actual previous state
// and the row inputs. No expected value is copied into the runner state. A
// reopen rebuilds the runstate head from the journal records the runner itself
// kept and restores the engine from its exported image, then continues on the
// reopened state. Malformed rows, unknown operations, missing or surplus
// fields and values outside the model alphabet are decode faults.

import "core:mem"
import "core:os"
import fr "../../flowrun"
import rc "../../recovery"
import rs "../../runstate"
import q "../../../vendor/raven/quint-odin"
import rp ".."

STATE_VARS := [?]string{"s", "inp"}
INP_FIELDS := [?]string{"op", "lim", "c", "safe"}
S_FIELDS := [?]string{
	"now", "gen", "lim", "clk", "eclk", "rs_rev", "en_rev", "jr", "rcpt", "att", "akey", "act", "lp",
	"ph", "elp", "seq", "cause", "next", "plan", "stopr", "term", "used", "repl", "launches", "att_n",
	"late", "nudges", "root", "fenced", "conf", "stat", "eff", "deny", "reopens",
}
OPS := [?]string{
	"init", "adv", "transfer", "reserve", "claim", "start", "beat", "out", "snap", "ev_stale_gen",
	"ev_stale_key", "ev_dup_seq", "ev_inactive", "stale_tick", "poll", "tick", "confirm", "dup_confirm",
	"late", "try_replace", "complete_ok", "cancel", "expire", "reopen",
}
ACTS := [?]string{"none", "reserved", "dispatched"}
PHASES := [?]string{"none", "claimed", "started", "stopping"}
CAUSES := [?]string{"none", "succeeded", "cancelled", "timeout", "stalled", "uncertain", "exhausted", "internal"}
NEXTS := [?]string{"none", "rerun", "handover", "explicit"}
STOPS := [?]string{"none", "stall", "cancelled", "deadline", "uncertain"}
TERMS := [?]string{"none", "succeeded", "failed", "step_limit", "timeout", "cancelled", "stalled", "ambiguous", "exhausted", "internal", "oom"}
STATS := [?]string{
	"ok", "idle", "ignored", "stale_gen", "stale_key", "bad_seq", "inactive", "stale_rev", "late", "denied",
	"latched", "blocked", "replaced", "frozen", "reopened", "transferred", "cancelled", "timeout",
	"duplicate", "conflict", "invalid", "stale_identity", "capacity", "superseded", "no_target",
	"rs_refused", "init_refused", "reopen_failed", "prepared", "stale", "rejected",
}
EFFS := [?]string{"none", "launch", "stop", "nudge"}
DENIES := [?]string{
	"none", "cancelled", "expired", "latched", "not_confirmed", "unsafe_effects", "not_eligible",
	"attempt_bound", "allowance", "root_limit",
}

TICK :: 1000
START :: 1000
DEADLINE_TICKS :: 8
ROUTE :: 5
JOURNAL_MAX :: 96
PAYLOAD :: "ok"
PLAN :: `{"format":"noko-local-v1","id":"progress","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"a","nodeId":"ag"}],"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"a"}}]}`

Action :: struct {
	op: string,
	lim, c, safe: i64,
}

Expected :: struct {
	now, gen, lim, clk, eclk, rs_rev, en_rev, jr, rcpt, att, akey, lp, elp, seq, used, repl, launches: i64,
	att_n, late, nudges, root, fenced, reopens: i64,
	act, ph, cause, next, plan, stopr, term, stat, eff, deny: string,
	conf: bool,
}

Rig :: struct {
	plan: ^fr.Plan,
	header: rs.Header,
	policy: rc.Policy,
	cur, scr, spare: ^rs.Workspace,
	eng, eng2, etmp: ^rc.Engine,
	image, image2: []u8,
	records: [JOURNAL_MAX]rs.Record,
	has_payload: [JOURNAL_MAX]bool,
	jn: int,
	teardown: rc.Teardown,
	rid, ref, now, gen: u64,
	reopens: i64,
	stat, eff, deny: string,
}

State :: struct {
	rig: ^Rig,
}

Tamper :: enum u8 {None, Stale_Generation, Stale_Key, Duplicate_Seq}

identity :: proc() -> rs.Identity {
	return rs.Identity{run_id = 7, definition = {0 = 1}, policy = {0 = 2}}
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(v: q.Value, lo, hi: i64, detail: string) -> (out: i64, err: q.Decode_Error) {
	x := q.expect_int(v, i64) or_return
	if x < lo || x > hi {
		return 0, fault(detail)
	}
	return x, nil
}

member :: proc(v: q.Value, set: []string, detail: string) -> (out: string, err: q.Decode_Error) {
	x := q.expect_string(v) or_return
	for item in set {
		if item == x {return x, nil}
	}
	return "", fault(detail)
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp, e := q.expect_record(q.field_value(row, "inp"))
	if e != nil {
		return act, q.in_field(e, "inp")
	}
	if e2 := q.require_exact_fields(inp, INP_FIELDS[:]); e2 != nil {
		return act, q.in_field(e2, "inp")
	}
	act.op = member(q.field_value(inp, "op"), OPS[:], "unknown op") or_return
	act.lim = ranged(q.field_value(inp, "lim"), 0, 3, "lim outside the model alphabet") or_return
	act.c = ranged(q.field_value(inp, "c"), 0, 1, "c outside the model alphabet") or_return
	act.safe = ranged(q.field_value(inp, "safe"), 0, 1, "safe outside the model alphabet") or_return
	if (act.op == "init") != (act.lim != 0) || (act.lim != 0 && act.lim < 2) {
		return act, fault("lim belongs to init only and is 2 or 3")
	}
	if act.c != 0 && act.op != "try_replace" {
		return act, fault("c belongs to try_replace only")
	}
	if act.safe != 0 && act.op != "confirm" {
		return act, fault("safe belongs to confirm only")
	}
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	st := q.expect_record(q.field_value(row, "s")) or_return
	q.require_exact_fields(st, S_FIELDS[:]) or_return
	e.now = ranged(q.field_value(st, "now"), 0, DEADLINE_TICKS, "now outside the model alphabet") or_return
	e.gen = ranged(q.field_value(st, "gen"), 1, 3, "gen outside the model alphabet") or_return
	e.lim = ranged(q.field_value(st, "lim"), 2, 3, "lim outside the model alphabet") or_return
	e.clk = ranged(q.field_value(st, "clk"), 0, DEADLINE_TICKS, "clk outside the model alphabet") or_return
	e.eclk = ranged(q.field_value(st, "eclk"), 0, DEADLINE_TICKS, "eclk outside the model alphabet") or_return
	e.rs_rev = ranged(q.field_value(st, "rs_rev"), 1, 200, "rs_rev outside the model alphabet") or_return
	e.en_rev = ranged(q.field_value(st, "en_rev"), 0, 200, "en_rev outside the model alphabet") or_return
	e.jr = ranged(q.field_value(st, "jr"), 0, 200, "jr outside the model alphabet") or_return
	e.rcpt = ranged(q.field_value(st, "rcpt"), 0, 64, "rcpt outside the model alphabet") or_return
	e.att = ranged(q.field_value(st, "att"), 0, 8, "att outside the model alphabet") or_return
	e.akey = ranged(q.field_value(st, "akey"), 0, 8, "akey outside the model alphabet") or_return
	e.lp = ranged(q.field_value(st, "lp"), 0, DEADLINE_TICKS, "lp outside the model alphabet") or_return
	e.elp = ranged(q.field_value(st, "elp"), 0, DEADLINE_TICKS, "elp outside the model alphabet") or_return
	e.seq = ranged(q.field_value(st, "seq"), 0, 200, "seq outside the model alphabet") or_return
	e.used = ranged(q.field_value(st, "used"), 0, 1, "used outside the model alphabet") or_return
	e.repl = ranged(q.field_value(st, "repl"), 0, 1, "repl outside the model alphabet") or_return
	e.launches = ranged(q.field_value(st, "launches"), 0, 4, "launches outside the model alphabet") or_return
	e.att_n = ranged(q.field_value(st, "att_n"), 0, 4, "att_n outside the model alphabet") or_return
	e.late = ranged(q.field_value(st, "late"), 0, 99, "late outside the model alphabet") or_return
	e.nudges = ranged(q.field_value(st, "nudges"), 0, 0, "nudges must stay zero for a one shot provider") or_return
	e.root = ranged(q.field_value(st, "root"), 1, 4, "root outside the model alphabet") or_return
	e.fenced = ranged(q.field_value(st, "fenced"), 0, 4, "fenced outside the model alphabet") or_return
	e.reopens = ranged(q.field_value(st, "reopens"), 0, 10, "reopens outside the model alphabet") or_return
	e.act = member(q.field_value(st, "act"), ACTS[:], "act outside the model alphabet") or_return
	e.ph = member(q.field_value(st, "ph"), PHASES[:], "ph outside the model alphabet") or_return
	e.cause = member(q.field_value(st, "cause"), CAUSES[:], "cause outside the model alphabet") or_return
	e.next = member(q.field_value(st, "next"), NEXTS[:], "next outside the model alphabet") or_return
	e.plan = member(q.field_value(st, "plan"), NEXTS[:], "plan outside the model alphabet") or_return
	e.stopr = member(q.field_value(st, "stopr"), STOPS[:], "stopr outside the model alphabet") or_return
	e.term = member(q.field_value(st, "term"), TERMS[:], "term outside the model alphabet") or_return
	e.stat = member(q.field_value(st, "stat"), STATS[:], "stat outside the model alphabet") or_return
	e.eff = member(q.field_value(st, "eff"), EFFS[:], "eff outside the model alphabet") or_return
	e.deny = member(q.field_value(st, "deny"), DENIES[:], "deny outside the model alphabet") or_return
	e.conf = q.expect_bool(q.field_value(st, "conf")) or_return
	return
}

// ---- names derived from production values -------------------------------------

cause_name :: proc(c: rc.Cause) -> string {
	switch c {
	case .None: return "none"
	case .Succeeded: return "succeeded"
	case .Cancelled: return "cancelled"
	case .Timeout: return "timeout"
	case .Stalled: return "stalled"
	case .Uncertain: return "uncertain"
	case .Exhausted: return "exhausted"
	case .Internal: return "internal"
	}
	return "?"
}

term_name :: proc(c: rs.Cause) -> string {
	switch c {
	case .None: return "none"
	case .Succeeded: return "succeeded"
	case .Failed: return "failed"
	case .Step_Limit: return "step_limit"
	case .Timeout: return "timeout"
	case .Cancelled: return "cancelled"
	case .Stalled: return "stalled"
	case .Ambiguous: return "ambiguous"
	case .Exhausted: return "exhausted"
	case .Internal: return "internal"
	case .Out_Of_Memory: return "oom"
	}
	return "?"
}

next_name :: proc(n: rc.Next) -> string {
	switch n {
	case .None: return "none"
	case .Rerun: return "rerun"
	case .Handover: return "handover"
	case .Explicit: return "explicit"
	}
	return "?"
}

stop_name :: proc(r: rc.Stop_Reason) -> string {
	switch r {
	case .None: return "none"
	case .Stall: return "stall"
	case .Cancelled: return "cancelled"
	case .Deadline: return "deadline"
	case .Uncertain: return "uncertain"
	}
	return "?"
}

phase_name :: proc(p: rc.Phase) -> string {
	switch p {
	case .Claimed: return "claimed"
	case .Started: return "started"
	case .Stopping: return "stopping"
	case .None, .Fenced, .Closed: return "none"
	}
	return "?"
}

effect_name :: proc(k: rc.Effect_Kind) -> string {
	switch k {
	case .None: return "none"
	case .Launch: return "launch"
	case .Send_Nudge: return "nudge"
	case .Stop_Attempt: return "stop"
	}
	return "?"
}

status_name :: proc(st: rc.Status) -> string {
	switch st {
	case .Applied: return "ok"
	case .Idle: return "idle"
	case .Duplicate: return "duplicate"
	case .Conflict: return "conflict"
	case .Invalid: return "invalid"
	case .Stale_Identity: return "stale_identity"
	case .Stale_Revision: return "stale_rev"
	case .Stale_Key: return "stale_key"
	case .Bad_Sequence: return "bad_seq"
	case .Capacity: return "capacity"
	case .Denied: return "denied"
	case .Frozen: return "frozen"
	case .Late: return "late"
	case .Superseded: return "superseded"
	case .Latched: return "latched"
	}
	return "?"
}

rs_status_name :: proc(st: rs.Status) -> string {
	switch st {
	case .Prepared: return "prepared"
	case .Idle: return "idle"
	case .Frozen: return "frozen"
	case .Stale: return "stale"
	case .Invalid: return "invalid"
	case .Rejected_Identity, .Rejected_Revision: return "rejected"
	}
	return "?"
}

deny_name :: proc(d: rp.Deny) -> string {
	switch d {
	case .None: return "none"
	case .Cancelled: return "cancelled"
	case .Expired: return "expired"
	case .Latched: return "latched"
	case .Not_Confirmed: return "not_confirmed"
	case .Unsafe_Effects: return "unsafe_effects"
	case .Not_Eligible: return "not_eligible"
	case .Attempt_Bound: return "attempt_bound"
	case .Allowance: return "allowance"
	case .Root_Limit: return "root_limit"
	}
	return "?"
}

// ---- rig ----------------------------------------------------------------------

now_ms :: proc(r: ^Rig) -> u64 {
	return START + r.now * TICK
}

ms_tick :: proc(ms: u64) -> i64 {
	if ms < START {return 0}
	return i64((ms - START) / TICK)
}

next_id :: proc(r: ^Rig) -> u64 {
	r.rid += 1
	return r.rid
}

// One runstate decision against the actual head. The scratch becomes the head
// only when it is prepared, and the record joins the runner's own journal.
rs_step :: proc(r: ^Rig, ev: rs.Event, payload: []u8 = nil, cancel := false) -> rs.Status {
	if r.jn >= JOURNAL_MAX {return .Invalid}
	d := rs.prepare(
		r.cur, r.plan, r.header.identity, r.cur.revision,
		rs.Sample{now_ms = now_ms(r), cancel = cancel}, rs.Command{event = ev, payload = payload}, r.scr,
	)
	if d.status == .Prepared {
		r.records[r.jn] = d.record
		r.has_payload[r.jn] = len(payload) > 0
		r.jn += 1
		r.cur, r.scr = r.scr, r.cur
	}
	return d.status
}

// One recovery decision with the view taken from the actual runstate head.
eng_step :: proc(r: ^Rig, req: rc.Request, cancel := false, stale := false) -> rc.Result {
	v := rc.View{
		identity = r.header.identity, head_revision = r.cur.revision, route = ROUTE,
		sched = &r.cur.scheduler, active = rs.active_view(r.cur), teardown = r.teardown,
		session = rc.Session{state = .Absent},
	}
	want := r.eng.revision
	if stale {want -= 1}
	res := rc.prepare(r.eng, r.eng2, want, &v, rs.Sample{now_ms = now_ms(r), cancel = cancel}, req)
	if res.committed {r.eng, r.eng2 = r.eng2, r.eng}
	return res
}

auth_for :: proc(r: ^Rig, id: u64, key: rs.Key, input: u64) -> rc.Auth {
	r.ref += 2
	return rc.Auth{
		request = id, key = key, input_rev = input, route = ROUTE, revision = r.cur.revision,
		grant_ref = r.ref, charge_ref = r.ref + 1, units = 10, limit = 200,
	}
}

live_idx :: proc(en: ^rc.Engine) -> int {
	for k in 0 ..< int(en.attempt_n) {
		#partial switch en.attempts[k].phase {
		case .Claimed, .Started, .Stopping: return k
		}
	}
	return -1
}

// Last attempt in one of two phases, or -1.
last_in :: proc(en: ^rc.Engine, first, second: rc.Phase) -> int {
	for k := int(en.attempt_n) - 1; k >= 0; k -= 1 {
		ph := en.attempts[k].phase
		if ph == first || ph == second {return k}
	}
	return -1
}

replace_count :: proc(r: ^Rig) -> u32 {
	n: u32
	for k in 0 ..< r.jn {
		if r.records[k].event.op == .Replace_Reserve {n += 1}
	}
	return n
}

// A committed engine decision rides on one runstate Progress record.
ride :: proc(r: ^Rig) {
	if r.cur.terminal.cause != .None || r.cur.active_n == 0 {return}
	entry := r.cur.active[0]
	if entry.phase != .Dispatched {return}
	rs_step(r, rs.Event{op = .Progress, key = entry.key})
}

// The coordinator's view of the one worker slot, from actual state only.
bound_of :: proc(r: ^Rig) -> rp.Bound {
	b := rp.Bound{generation = r.gen}
	k := live_idx(r.eng)
	if k < 0 {return b}
	a := r.eng.attempts[k]
	b.live, b.key, b.last_seq = true, a.key, a.last_seq
	b.started = a.phase == .Started
	for j in 0 ..< r.cur.active_n {
		entry := r.cur.active[j]
		if entry.key == a.key && entry.phase == .Dispatched {b.dispatched = true}
	}
	return b
}

// Replacement facts, derived from the engine, the head, the journal and the
// teardown evidence this runner recorded. The sample supplies cancel and time.
facts_of :: proc(r: ^Rig, key: rs.Key, cancel: bool) -> rp.Stop_Facts {
	en := r.eng
	_, in_time := fr.remaining_ms(r.header.start_ms, now_ms(r), r.header.deadline_ms)
	f := rp.Stop_Facts{
		cancelled = cancel, expired = !in_time, latched = en.cause != .None,
		next_eligible = en.next == .Rerun, old_attempt = en.attempt_n,
		attempt_bound = 1 + r.policy.max_replacements, allowance_used = en.allowance_used,
		max_replacements = r.policy.max_replacements,
		root_used = r.cur.scheduler.used + replace_count(r), root_limit = r.header.limit,
	}
	for k in 0 ..< int(en.attempt_n) {
		if en.attempts[k].key == key {f.stop_confirmed = en.attempts[k].phase == .Fenced}
	}
	td := r.teardown
	f.effects_safe = td.key == key && td.exited && td.joined && td.retired &&
	                 (td.effects == .None_Outstanding || td.effects == .Reconciled)
	return f
}

// Teardown evidence from the public job outcome mapping. A completed receipt
// is safe and silence is not.
teardown_for :: proc(key: rs.Key, receipt: bool) -> rc.Teardown {
	m := rp.map_job(fr.Job_Scalars{
		valid = true, reason = .Cancelled, cleanup = .Succeeded, turn_ran = true, turn_completed = receipt,
	})
	return rc.Teardown{key = key, exited = true, joined = true, retired = true, effects = m.effects}
}

// ---- operations ---------------------------------------------------------------

op_reserve :: proc(r: ^Rig) {
	if rs_step(r, rs.Event{op = .Reserve}) != .Prepared || r.cur.active_n != 1 {
		r.stat = "rs_refused"
		return
	}
	first := r.cur.active[0].key
	if rc.init(r.eng, r.header, r.policy, first, r.cur.revision, now_ms(r)) != .Ok {
		r.stat = "init_refused"
	}
}

op_claim :: proc(r: ^Rig) {
	if r.cur.active_n != 1 {
		r.stat = "no_target"
		return
	}
	key := r.cur.active[0].key
	req := rc.Request{id = next_id(r), op = .Claim, key = key, input_rev = 1, final_bytes = 5}
	req.auth = auth_for(r, req.id, key, req.input_rev)
	res := eng_step(r, req)
	r.stat, r.eff = status_name(res.status), effect_name(res.effect.kind)
	if res.committed && res.status == .Applied && res.effect.kind == .Launch {
		if rs_step(r, rs.Event{op = .Dispatch, key = key}) != .Prepared {r.stat = "rs_refused"}
	}
}

op_start :: proc(r: ^Rig) {
	k := live_idx(r.eng)
	if k < 0 || r.eng.attempts[k].phase != .Claimed {
		r.stat = "no_target"
		return
	}
	a := r.eng.attempts[k]
	res := eng_step(r, rc.Request{id = next_id(r), op = .Start, key = a.key, seq = a.last_seq + 1})
	r.stat = status_name(res.status)
	if res.committed && res.status == .Applied {ride(r)}
}

// Evidence goes through the public admission decision first. Only an admitted
// envelope becomes an engine request.
op_evidence :: proc(r: ^Rig, kind: rp.Kind, tamper: Tamper) {
	b := bound_of(r)
	ev := rp.Evidence{kind = kind, generation = b.generation, key = b.key, seq = b.last_seq + 1, text_len = 3}
	switch tamper {
	case .None:
	case .Stale_Generation: ev.generation -= 1
	case .Stale_Key: ev.key.attempt -= 1
	case .Duplicate_Seq: ev.seq = b.last_seq
	}
	req, verdict := rp.admit(b, ev, next_id(r))
	switch verdict {
	case .Progress, .Liveness:
		res := eng_step(r, req)
		r.stat = status_name(res.status)
		if res.committed && res.status == .Applied && verdict == .Progress {ride(r)}
	case .Ignored: r.stat = "ignored"
	case .Inactive: r.stat = "inactive"
	case .Stale_Generation: r.stat = "stale_gen"
	case .Stale_Key: r.stat = "stale_key"
	case .Bad_Sequence: r.stat = "bad_seq"
	}
}

op_tick :: proc(r: ^Rig, stale: bool) {
	res := eng_step(r, rc.Request{id = next_id(r), op = .Tick}, false, stale)
	r.stat, r.eff = status_name(res.status), effect_name(res.effect.kind)
	if res.committed && res.status == .Applied {ride(r)}
}

op_confirm :: proc(r: ^Rig, receipt: bool) {
	k := last_in(r.eng, .Stopping, .Stopping)
	if k < 0 {
		r.stat = "no_target"
		return
	}
	key := r.eng.attempts[k].key
	r.teardown = teardown_for(key, receipt)
	res := eng_step(r, rc.Request{id = next_id(r), op = .Stop_Confirmed, key = key})
	r.stat = status_name(res.status)
	if res.committed {ride(r)}
}

op_dup_confirm :: proc(r: ^Rig) {
	k := last_in(r.eng, .Fenced, .Fenced)
	if k < 0 {
		r.stat = "no_target"
		return
	}
	key := r.eng.attempts[k].key
	r.teardown = teardown_for(key, true)
	res := eng_step(r, rc.Request{id = next_id(r), op = .Stop_Confirmed, key = key})
	r.stat = status_name(res.status)
	if res.committed {ride(r)}
}

// A result from a fenced attempt goes to the engine only. It is never
// published to runstate.
op_late :: proc(r: ^Rig) {
	k := last_in(r.eng, .Stopping, .Fenced)
	if k < 0 {
		r.stat = "no_target"
		return
	}
	a := r.eng.attempts[k]
	res := eng_step(r, rc.Request{id = next_id(r), op = .Complete, key = a.key, seq = a.last_seq + 1, outcome = .Success})
	r.stat = status_name(res.status)
}

op_replace :: proc(r: ^Rig, cancel: bool) {
	if r.cur.active_n != 1 || r.cur.active[0].phase != .Dispatched {
		r.stat = "no_target"
		return
	}
	key := r.cur.active[0].key
	verdict := rp.replacement_allowed(facts_of(r, key, cancel))
	r.deny = deny_name(verdict)
	if verdict != .None {
		r.stat = "blocked"
		return
	}
	if rs_step(r, rs.Event{op = .Replace_Reserve, key = key}, nil, cancel) != .Prepared {
		r.stat = "rs_refused"
		return
	}
	r.stat = "replaced"
	if r.cur.terminal.cause != .None {r.stat = "frozen"}
}

op_complete :: proc(r: ^Rig) {
	k := live_idx(r.eng)
	if k < 0 || r.eng.attempts[k].phase != .Started {
		r.stat = "no_target"
		return
	}
	a := r.eng.attempts[k]
	res := eng_step(r, rc.Request{id = next_id(r), op = .Complete, key = a.key, seq = a.last_seq + 1, outcome = .Success})
	r.stat = status_name(res.status)
	if res.committed && res.status == .Applied {
		if rs_step(r, rs.Event{op = .Complete, key = a.key, outcome = .Success}, transmute([]u8)string(PAYLOAD)) != .Prepared {
			r.stat = "rs_refused"
		}
	}
}

// Cancel or the deadline. The engine latches once and runstate freezes.
op_end :: proc(r: ^Rig, cancel: bool) {
	res := eng_step(r, rc.Request{id = next_id(r), op = .Tick}, cancel)
	r.eff = effect_name(res.effect.kind)
	if rs_step(r, rs.Event{op = .Poll}, nil, cancel) != .Prepared {
		r.stat = "rs_refused"
		return
	}
	r.stat = term_name(r.cur.terminal.cause)
}

Cursor :: struct {
	r: ^Rig,
	pos: int,
}

read_next :: proc(ctx: rawptr) -> (record: rs.Record, payload: []u8, status: rs.Read_Status) {
	c := (^Cursor)(ctx)
	if c.pos >= c.r.jn {return {}, nil, .End}
	k := c.pos
	c.pos += 1
	if c.r.has_payload[k] {payload = transmute([]u8)string(PAYLOAD)}
	return c.r.records[k], payload, .Next
}

// Reopen. The head is rebuilt from the journal and must equal the live head.
// The engine is restored from its exported image and must export the same
// commitment. The run then continues on the reopened state.
op_reopen :: proc(r: ^Rig) {
	cursor := Cursor{r = r}
	head, rebuilt := rs.rebuild(r.scr, r.spare, r.plan, r.header, r.header.identity, r.cur.revision, read_next, &cursor)
	if !rebuilt || head == nil || head^ != r.cur^ {
		r.stat = "reopen_failed"
		return
	}
	if r.eng.ready {
		n, commitment, exported := rc.export(r.eng, r.image)
		if !exported {
			r.stat = "reopen_failed"
			return
		}
		want := rc.Restore_Expect{identity = r.header.identity, head_revision = r.eng.head, commitment = commitment}
		if rc.restore(r.eng2, r.etmp, r.image[:n], want) != .Ok {
			r.stat = "reopen_failed"
			return
		}
		n2, again, ok2 := rc.export(r.eng2, r.image2)
		if !ok2 || n2 != n || again != commitment {
			r.stat = "reopen_failed"
			return
		}
		r.eng, r.eng2 = r.eng2, r.eng
	}
	old := r.cur
	if head == r.scr {
		r.cur, r.scr = r.scr, old
	} else {
		r.cur, r.spare = r.spare, old
	}
	r.reopens += 1
	r.stat = "reopened"
}

// ---- driver -------------------------------------------------------------------

apply_init :: proc(s: ^State, act: Action) -> bool {
	if act.op != "init" || (act.lim != 2 && act.lim != 3) {return false}
	r := new(Rig)
	s.rig = r
	plan, code := fr.plan_compile(transmute([]u8)string(PLAN), context.allocator)
	if code != .None || plan == nil {return false}
	r.plan = plan
	policy, status := rp.request_policy(2, 1, DEADLINE_TICKS * TICK)
	if status != .Ok {return false}
	r.policy = policy
	r.header = rs.Header{
		identity = identity(), limit = u32(act.lim), start_ms = START, deadline_ms = DEADLINE_TICKS * TICK,
		stall_ms = policy.stall_ms, monitored = true,
	}
	r.cur, r.scr, r.spare = new(rs.Workspace), new(rs.Workspace), new(rs.Workspace)
	r.eng, r.eng2, r.etmp = new(rc.Engine), new(rc.Engine), new(rc.Engine)
	r.image, r.image2 = make([]u8, rc.IMAGE_MAX), make([]u8, rc.IMAGE_MAX)
	r.rid, r.ref, r.gen = 100, 1000, 1
	r.stat, r.eff, r.deny = "ok", "none", "none"
	if !rs.create(r.cur, plan, r.header) {return false}
	// The seed step of the plan runs before the first model row.
	if rs_step(r, rs.Event{op = .Reserve}) != .Prepared || r.cur.active_n != 1 {return false}
	seed := r.cur.active[0].key
	if rs_step(r, rs.Event{op = .Dispatch, key = seed}) != .Prepared {return false}
	if rs_step(r, rs.Event{op = .Complete, key = seed, outcome = .Success}) != .Prepared {return false}
	return true
}

apply_step :: proc(s: ^State, act: Action) -> bool {
	r := s.rig
	if r == nil || r.cur == nil {return false}
	r.stat, r.eff = "ok", "none"
	switch act.op {
	case "init": return false
	case "adv": r.now += 1
	case "transfer":
		r.gen += 1
		r.stat = "transferred"
	case "reserve": op_reserve(r)
	case "claim": op_claim(r)
	case "start": op_start(r)
	case "beat": op_evidence(r, .Heartbeat, .None)
	case "out": op_evidence(r, .Output, .None)
	case "snap": op_evidence(r, .Snapshot, .None)
	case "ev_stale_gen": op_evidence(r, .Output, .Stale_Generation)
	case "ev_stale_key": op_evidence(r, .Output, .Stale_Key)
	case "ev_dup_seq": op_evidence(r, .Output, .Duplicate_Seq)
	case "ev_inactive": op_evidence(r, .Output, .None)
	case "stale_tick": op_tick(r, true)
	case "poll": r.stat = rs_status_name(rs_step(r, rs.Event{op = .Poll}))
	case "tick": op_tick(r, false)
	case "confirm": op_confirm(r, act.safe == 1)
	case "dup_confirm": op_dup_confirm(r)
	case "late": op_late(r)
	case "try_replace": op_replace(r, act.c == 1)
	case "complete_ok": op_complete(r)
	case "cancel": op_end(r, true)
	case "expire": op_end(r, false)
	case "reopen": op_reopen(r)
	case: return false
	}
	return true
}

cleanup :: proc(s: ^State) {
	r := s.rig
	if r == nil {return}
	if r.plan != nil {fr.plan_release(&r.plan)}
	free(r.cur)
	free(r.scr)
	free(r.spare)
	free(r.eng)
	free(r.eng2)
	free(r.etmp)
	delete(r.image)
	delete(r.image2)
	free(r)
	s.rig = nil
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	r := s.rig
	w, en := r.cur, r.eng
	act, akey, lp := "none", i64(0), i64(0)
	if w.active_n > 0 {
		entry := w.active[0]
		akey = i64(entry.key.attempt)
		act = "reserved"
		if entry.phase == .Dispatched {
			act = "dispatched"
			lp = ms_tick(entry.last_progress_ms)
		}
	}
	ph, plan, stopr := "none", "none", "none"
	conf := false
	elp, seq, late, nudges, fenced, eclk: i64
	sum := rc.inspect(en)
	if en.ready {
		eclk = ms_tick(en.last_ms)
		if k := live_idx(en); k >= 0 {ph = phase_name(en.attempts[k].phase)}
		for k in 0 ..< int(en.attempt_n) {
			a := en.attempts[k]
			late += i64(a.late_results)
			nudges += i64(a.nudges)
			if a.phase == .Fenced {fenced += 1}
		}
		if en.attempt_n > 0 {
			a := en.attempts[en.attempt_n - 1]
			elp, seq = ms_tick(a.last_progress_ms), i64(a.last_seq)
			plan, stopr, conf = next_name(a.plan), stop_name(a.stop), a.phase == .Fenced
		}
	}
	repl := i64(replace_count(r))
	ok := q.check_field(diffs, "now", e.now, i64(r.now))
	ok = q.check_field(diffs, "gen", e.gen, i64(r.gen)) && ok
	ok = q.check_field(diffs, "lim", e.lim, i64(w.header.limit)) && ok
	ok = q.check_field(diffs, "clk", e.clk, ms_tick(w.last_ms)) && ok
	ok = q.check_field(diffs, "eclk", e.eclk, eclk) && ok
	ok = q.check_field(diffs, "rs_rev", e.rs_rev, i64(w.revision)) && ok
	ok = q.check_field(diffs, "en_rev", e.en_rev, i64(en.revision)) && ok
	ok = q.check_field(diffs, "jr", e.jr, i64(r.jn)) && ok
	ok = q.check_field(diffs, "rcpt", e.rcpt, i64(en.receipt_n)) && ok
	ok = q.check_field(diffs, "att", e.att, i64(w.highest_attempt)) && ok
	ok = q.check_field(diffs, "akey", e.akey, akey) && ok
	ok = q.check_field(diffs, "act", e.act, act) && ok
	ok = q.check_field(diffs, "lp", e.lp, lp) && ok
	ok = q.check_field(diffs, "ph", e.ph, ph) && ok
	ok = q.check_field(diffs, "elp", e.elp, elp) && ok
	ok = q.check_field(diffs, "seq", e.seq, seq) && ok
	ok = q.check_field(diffs, "cause", e.cause, cause_name(sum.cause)) && ok
	ok = q.check_field(diffs, "next", e.next, next_name(sum.next)) && ok
	ok = q.check_field(diffs, "plan", e.plan, plan) && ok
	ok = q.check_field(diffs, "stopr", e.stopr, stopr) && ok
	ok = q.check_field(diffs, "term", e.term, term_name(w.terminal.cause)) && ok
	ok = q.check_field(diffs, "used", e.used, i64(sum.allowance_used)) && ok
	ok = q.check_field(diffs, "repl", e.repl, repl) && ok
	ok = q.check_field(diffs, "launches", e.launches, i64(sum.totals.launches)) && ok
	ok = q.check_field(diffs, "att_n", e.att_n, i64(sum.attempts)) && ok
	ok = q.check_field(diffs, "late", e.late, late) && ok
	ok = q.check_field(diffs, "nudges", e.nudges, nudges) && ok
	ok = q.check_field(diffs, "root", e.root, i64(w.scheduler.used) + repl) && ok
	ok = q.check_field(diffs, "fenced", e.fenced, fenced) && ok
	ok = q.check_field(diffs, "conf", e.conf, conf) && ok
	ok = q.check_field(diffs, "stat", e.stat, r.stat) && ok
	ok = q.check_field(diffs, "eff", e.eff, r.eff) && ok
	ok = q.check_field(diffs, "deny", e.deny, r.deny) && ok
	ok = q.check_field(diffs, "reopens", e.reopens, r.reopens) && ok
	ok = q.check_field(diffs, "valid", true, !en.ready || rc.validate(en)) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.op
}

main :: proc() {
	driver := q.Driver(State, Expected, Action){
		name            = "runprogress",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
		cleanup         = cleanup,
	}
	os.exit(q.run_cli(driver))
}
