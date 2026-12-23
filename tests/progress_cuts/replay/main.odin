package main

// ITF replay for tests/progress_cuts/model.qnt, an external consumer of the
// public packages. Production decides priority (runstate.decide_priority),
// evidence selection (runstore chain_accept), receipt publication
// (runhost.receipt_decide), start consumption (runhost.consume_start) and
// replacement (runprogress.replacement_allowed). The host order between them
// (append, acknowledge, accept, receipt, issue) is composed here. No expected
// value is copied into the runner state.

import "core:mem"
import "core:os"
import fr "../../../odin/flowrun"
import rh "../../../odin/runhost"
import rp "../../../odin/runprogress"
import rs "../../../odin/runstate"
import st "../../../odin/runstore"
import q "../../../vendor/raven/quint-odin"

STATE_VARS := [?]string{"s", "inp"}
INP_FIELDS := [?]string{"op", "a", "b"}
S_FIELDS := [?]string{
	"now", "el", "last", "lost", "cancel", "rev", "phase", "staged", "chain", "rcpt", "acked", "right",
	"launches", "repl", "term", "stat", "deny",
}
OPS := [?]string{
	"init", "adv", "rewind", "lose", "cancel", "reserve", "stage", "orphan", "select_orphan", "append",
	"accept", "receipt", "issue", "consume", "reopen", "replace",
}
PHASES := [?]string{"none", "reserved", "dispatched"}
STAGED := [?]string{"none", "good", "foreign"}
RIGHTS := [?]string{"none", "fresh", "spent"}
TERMS := [?]string{"none", "cancelled", "timeout", "ambiguous", "stalled"}
STATS := [?]string{"ok", "latched", "rejected", "refused", "reopened", "replaced", "blocked"}
DENIES := [?]string{"none", "cancelled", "expired", "latched", "not_confirmed", "unsafe_effects", "attempt_bound"}

TICK :: 1000
START :: 1000
DEADLINE :: 4000

Action :: struct {
	op:   string,
	a, b: i64,
}

Expected :: struct {
	now, el, last, rev, chain, rcpt, launches, repl: i64,
	lost, cancel, acked:                             bool,
	phase, staged, right, term, stat, deny:          string,
}

Rig :: struct {
	now, el, last, rev, rcpt, launches, repl: i64,
	lost, cancel, acked:                      bool,
	phase, staged, term, stat, deny:          string,
	chain:                                    st.Chain,
	right:                                    rh.Right,
}

State :: struct {
	rig: ^Rig,
}

identity :: proc() -> rs.Identity {
	return {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}
}

key :: proc(attempt: u64) -> rs.Key {
	return {identity(), {run_id = 7, serial = 2, step = 1}, attempt}
}

header :: proc() -> rs.Header {
	return {identity = identity(), limit = 3, start_ms = START, deadline_ms = DEADLINE, monitored = true}
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

number :: proc(v: q.Value) -> (out: i64, err: q.Decode_Error) {
	x := q.expect_int(v, i64) or_return
	if x < 0 || x > 64 {return 0, fault("integer outside the model alphabet")}
	return x, nil
}

member :: proc(v: q.Value, set: []string) -> (out: string, err: q.Decode_Error) {
	x := q.expect_string(v) or_return
	for item in set {
		if item == x {return item, nil}
	}
	return "", fault("string outside the model alphabet")
}

decode_action :: proc(row: q.Record, _: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	act.op = member(q.field_value(inp, "op"), OPS[:]) or_return
	act.a = number(q.field_value(inp, "a")) or_return
	act.b = number(q.field_value(inp, "b")) or_return
	return
}

decode_expected :: proc(row: q.Record, _: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	s := q.expect_record(q.field_value(row, "s")) or_return
	q.require_exact_fields(s, S_FIELDS[:]) or_return
	e.now = number(q.field_value(s, "now")) or_return
	e.el = number(q.field_value(s, "el")) or_return
	e.last = number(q.field_value(s, "last")) or_return
	e.rev = number(q.field_value(s, "rev")) or_return
	e.chain = number(q.field_value(s, "chain")) or_return
	e.rcpt = number(q.field_value(s, "rcpt")) or_return
	e.launches = number(q.field_value(s, "launches")) or_return
	e.repl = number(q.field_value(s, "repl")) or_return
	e.lost = q.expect_bool(q.field_value(s, "lost")) or_return
	e.cancel = q.expect_bool(q.field_value(s, "cancel")) or_return
	e.acked = q.expect_bool(q.field_value(s, "acked")) or_return
	e.phase = member(q.field_value(s, "phase"), PHASES[:]) or_return
	e.staged = member(q.field_value(s, "staged"), STAGED[:]) or_return
	e.right = member(q.field_value(s, "right"), RIGHTS[:]) or_return
	e.term = member(q.field_value(s, "term"), TERMS[:]) or_return
	e.stat = member(q.field_value(s, "stat"), STATS[:]) or_return
	e.deny = member(q.field_value(s, "deny"), DENIES[:]) or_return
	return
}

now_ms :: proc(r: ^Rig) -> u64 {
	return START + u64(max(r.now, r.el)) * TICK
}

priority :: proc(r: ^Rig, recovering: bool) -> string {
	entries := [1]rs.Active{{key = key(1), phase = .Dispatched}}
	n := r.phase == "dispatched" ? 1 : 0
	g := rs.decide_priority(
		header(), START + u64(r.last) * TICK, entries[:n], {now_ms = now_ms(r), cancel = r.cancel}, r.lost, recovering,
	)
	switch g.priority {
	case .Proceed: return "proceed"
	case .Cancelled: return "cancelled"
	case .Timeout: return "timeout"
	case .Stalled: return "stalled"
	case .Ambiguous: return "ambiguous"
	}
	return "proceed"
}

journal_digest :: proc(revision: i64) -> st.Digest {
	return {0 = 0xa0, 1 = u8(revision)}
}

// Offer one host-only entry to the production chain.
offer :: proc(r: ^Rig, revision: i64, entry_digest: st.Digest) -> bool {
	e := st.Evidence{
		revision = u64(revision), digest = entry_digest, previous = r.chain.commit, sample_ms = now_ms(r),
	}
	_, commit := st.evidence_encode(e)
	return st.chain_accept(&r.chain, e, commit, journal_digest(revision)) == .None
}

commit_next :: proc(r: ^Rig) {
	r.rev += 1
	_ = offer(r, r.rev, journal_digest(r.rev))
}

latch :: proc(r: ^Rig, p: string) {
	r.term, r.stat, r.staged = p, "latched", "none"
	r.right = {}
	commit_next(r)
}

op_consume :: proc(r: ^Rig) {
	obs := rh.Start_Observation{
		live_key = key(1), has_live = true, dispatch_revision = 1, owner_ok = true, has_authority = true,
		cancelled = r.cancel, clock_ok = !r.lost, terminal = r.term != "none",
	}
	_, in_time := fr.remaining_ms(START, now_ms(r), DEADLINE)
	obs.remaining_ok = in_time && now_ms(r) >= START + u64(r.last) * TICK
	if rh.consume_start(&r.right, obs) {
		r.launches += 1
	} else {
		r.stat = "refused"
	}
}

op_replace :: proc(r: ^Rig, confirmed, safe: bool) {
	_, in_time := fr.remaining_ms(START, now_ms(r), DEADLINE)
	deny := rp.replacement_allowed({
		stop_confirmed = confirmed, effects_safe = safe, cancelled = r.cancel, expired = r.lost || !in_time,
		latched = r.term != "none", next_eligible = true, old_attempt = u32(1 + r.repl), attempt_bound = 2,
		allowance_used = u32(r.repl), max_replacements = 1, root_used = u32(1 + r.repl), root_limit = 3,
	})
	switch deny {
	case .None:
		r.repl += 1
		r.phase, r.stat, r.staged, r.deny, r.acked = "reserved", "replaced", "none", "none", false
		r.right = {}
		commit_next(r)
		return
	case .Cancelled: r.deny = "cancelled"
	case .Expired: r.deny = "expired"
	case .Latched: r.deny = "latched"
	case .Not_Confirmed: r.deny = "not_confirmed"
	case .Unsafe_Effects: r.deny = "unsafe_effects"
	case .Attempt_Bound, .Allowance, .Not_Eligible, .Root_Limit: r.deny = "attempt_bound"
	}
	r.stat = "blocked"
}

apply_init :: proc(s: ^State, act: Action) -> bool {
	if act.op != "init" {return false}
	r := new(Rig)
	s.rig = r
	r.rev = 1
	r.phase, r.staged, r.term, r.stat, r.deny = "none", "none", "none", "ok", "none"
	r.chain = st.chain_start({identity = identity(), max_revision = 64, root_limit = 8}, {0 = 9})
	return true
}

apply_step :: proc(s: ^State, act: Action) -> bool {
	r := s.rig
	if r == nil {return false}
	r.stat = "ok"
	switch act.op {
	case "adv":
		r.now += act.a
		r.el += act.b
	case "rewind": r.now, r.el = 0, 0
	case "lose": r.lost = true
	case "cancel": r.cancel = true
	case "reserve":
		if p := priority(r, false); p != "proceed" {
			latch(r, p)
		} else {
			commit_next(r)
			r.phase, r.last = "reserved", max(r.now, r.el)
		}
	case "stage": r.staged = "good"
	case "orphan": r.staged = "foreign"
	case "select_orphan":
		if !offer(r, i64(r.chain.revision) + 1, {0 = 0xbb}) {r.stat = "rejected"}
		r.staged = "none"
	case "append":
		if p := priority(r, false); p != "proceed" {
			latch(r, p)
		} else {
			r.rev += 1
			r.phase, r.last, r.acked = "dispatched", max(r.now, r.el), act.a == 1
		}
	case "accept":
		if !offer(r, r.rev, journal_digest(r.rev)) {r.stat = "rejected"}
		r.staged = "none"
	case "receipt":
		present := r.rcpt > 0
		d := rh.receipt_decide({missing = !present, shape = present, ancestry = present})
		if d == .Install || d == .Replace {r.rcpt = r.rev}
	case "issue": r.right = {key = key(1), dispatch_revision = 1, present = true}
	case "consume": op_consume(r)
	case "reopen":
		r.right = {}
		r.staged, r.acked, r.lost, r.stat = "none", false, false, "reopened"
		// A committed record whose acceptance was lost is selected by reopen.
		if i64(r.chain.revision) < r.rev {_ = offer(r, r.rev, journal_digest(r.rev))}
		if r.term == "none" {
			if p := priority(r, true); p != "proceed" {latch(r, p)}
		}
	case "replace": op_replace(r, act.a == 1, act.b == 1)
	case: return false
	}
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	r := s.rig
	right := !r.right.present ? "none" : (r.right.spent ? "spent" : "fresh")
	ok := q.check_field(diffs, "now", e.now, r.now)
	ok = q.check_field(diffs, "el", e.el, r.el) && ok
	ok = q.check_field(diffs, "last", e.last, r.last) && ok
	ok = q.check_field(diffs, "lost", e.lost, r.lost) && ok
	ok = q.check_field(diffs, "cancel", e.cancel, r.cancel) && ok
	ok = q.check_field(diffs, "rev", e.rev, r.rev) && ok
	ok = q.check_field(diffs, "phase", e.phase, r.phase) && ok
	ok = q.check_field(diffs, "staged", e.staged, r.staged) && ok
	ok = q.check_field(diffs, "chain", e.chain, i64(r.chain.revision)) && ok
	ok = q.check_field(diffs, "rcpt", e.rcpt, r.rcpt) && ok
	ok = q.check_field(diffs, "acked", e.acked, r.acked) && ok
	ok = q.check_field(diffs, "right", e.right, right) && ok
	ok = q.check_field(diffs, "launches", e.launches, r.launches) && ok
	ok = q.check_field(diffs, "repl", e.repl, r.repl) && ok
	ok = q.check_field(diffs, "term", e.term, r.term) && ok
	ok = q.check_field(diffs, "stat", e.stat, r.stat) && ok
	ok = q.check_field(diffs, "deny", e.deny, r.deny) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.op
}

cleanup :: proc(s: ^State) {
	if s.rig != nil {
		free(s.rig)
		s.rig = nil
	}
}

main :: proc() {
	driver := q.Driver(State, Expected, Action){
		name            = "progresscuts",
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
