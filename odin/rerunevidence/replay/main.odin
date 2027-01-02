package main

// ITF replay runner for odin/rerunevidence/rerunevidence.qnt.
//
// Trace text is untrusted data. Every operation name is decoded to an enum and
// every integer and word is range-checked against the model alphabet, so an
// unknown name or an out-of-range value is a decode fault with a fixed message
// and no trace string reaches production code or a diagnostic.
//
// The source history, the child lifecycle and the guards are mirrored here from
// the design text. Admission, the ordered origins, the delivery identities, the
// selectable producer and the counts run through the production rerunevidence
// decide, deliveries, selectable_producer and tally. Actual observables come
// only from this state. Expected fields are decoded on their own, compared and
// never written into the state.
//
// Targeted mutants build this runner with -define:RE_MUTANT=NAME. Each swaps
// one production decision for a defective one in mutant.odin, and replaying a
// correct trace through it must diverge at the intended observable.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import re ".."

STATE_VARS := [?]string{"inp", "st", "acc"}
INP_FIELDS := [?]string{"op", "who", "arg"}
P_FIELDS := [?]string{"cnt", "last", "old", "rev"}
ST_FIELDS := [?]string {
	"clock", "pt", "pa", "pb", "grant",
	"child", "sel", "admit", "reason", "blk",
	"org0", "org1", "dl0", "dl1", "key0", "key1",
	"total", "outcome", "outstanding", "crashed",
	"reserved", "executed", "accepted", "imports", "prefix",
}

OUTCOME_WORDS := [?]string{"none", "success", "failure", "open", "uncertain", "revoked"}
REASON_WORDS := [?]string{"none", "missing", "failed", "open", "revoked", "uncertain", "bad_id", "denied"}
SEL_WORDS := [?]string{"none", "join", "worker"}
GRANT_WORDS := [?]string{"valid", "revoked"}
STAGE_WORDS := [?]string{"none", "ready", "running", "pass", "cancelled", "ambiguous"}

MUTANT :: #config(RE_MUTANT, "")
CLOCK_MAX :: 64
ID_MAX :: 3
SOURCE_ID :: 2
MAX_HIST :: 8
MAX_RECORDS :: 32
TICKETS_JOIN :: 1
TICKETS_WORKER :: 3

// Trigger, first worker and second worker of the model.
INSTANCES := [3]re.Instance{{1, 0, 0}, {2, 1, 0}, {2, 1, 1}}

Op :: enum u8 {
	Init, Prepare, Replace, Settle, Revoke, Create, Revoke_Grant, Issue, Accept, Cancel, Crash, Reopen,
	Prefix_Prepare, Prefix_Stage, Prefix_Select, Prefix_Ack, Prefix_Reserve, Prefix_Dispatch,
	Prefix_Consume, Prefix_Cut, Prefix_Reopen,
}

Action :: struct {
	op:        Op,
	who, arg:  int,
}

P_Obs :: struct {
	cnt:       int,
	last, old: string,
	rev:       int,
}

PREFIX_NAMES := [?]string{"prefixPrepare", "prefixStage", "prefixSelect", "prefixAck",
	"prefixReserve", "prefixDispatch", "prefixConsume", "prefixCut", "prefixReopen"}

Prefix_Obs :: struct {
	phase: int,
	preserve: bool,
	parent_clock, limit, first, second, received, published, starts: int,
}

PREFIX_FIELDS := [?]string{"phase", "preserve", "parentClock", "limit", "first", "second", "received", "published", "starts"}

// The model state, field for field.
Obs :: struct {
	clock:                                 int,
	pt, pa, pb:                            P_Obs,
	grant:                                 string,
	child:                                 int,
	sel:                                   string,
	admit:                                 bool,
	reason:                                string,
	blk:                                   int,
	org0, org1, dl0, dl1, key0, key1:      int,
	total:                                 int,
	outcome:                               string,
	outstanding:                           int,
	crashed:                               bool,
	reserved, executed, accepted, imports: int,
	prefix: Prefix_Obs,
}

State :: struct {
	obs:      Obs,
	accepted: bool,
	hist:     [MAX_HIST]re.Attempt,
	hn:       int,
	records:  [MAX_RECORDS]re.Record,
	rn:       int,
}

Expected :: struct {
	accepted: bool,
	obs:      Obs,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(v: q.Value, lo, hi: int, detail: string) -> (out: int, err: q.Decode_Error) {
	x := q.expect_int(v, int) or_return
	if x < lo || x > hi {return 0, fault(detail)}
	return x, nil
}

word :: proc(v: q.Value, allowed: []string, detail: string) -> (out: string, err: q.Decode_Error) {
	x := q.expect_string(v) or_return
	for a in allowed {
		if x == a {return a, nil}
	}
	return "", fault(detail)
}

decode_op :: proc(name: string) -> (Op, bool) {
	switch name {
	case "init": return .Init, true
	case "prepare": return .Prepare, true
	case "replace": return .Replace, true
	case "settle": return .Settle, true
	case "revoke": return .Revoke, true
	case "create": return .Create, true
	case "revokeGrant": return .Revoke_Grant, true
	case "issue": return .Issue, true
	case "accept": return .Accept, true
	case "cancel": return .Cancel, true
	case "crash": return .Crash, true
	case "reopen": return .Reopen, true
	}
	for label, i in PREFIX_NAMES {
		if label == name {return Op(int(Op.Prefix_Prepare) + i), true}
	}
	return .Init, false
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (Action, q.Decode_Error) {
	if e := q.require_exact_fields(row, STATE_VARS[:]); e != nil {return {}, e}
	inp, e_inp := q.expect_record(q.field_value(row, "inp"))
	if e_inp != nil {return {}, q.in_field(e_inp, "inp")}
	if e := q.require_exact_fields(inp, INP_FIELDS[:]); e != nil {return {}, q.in_field(e, "inp")}
	name, e_op := q.expect_string(q.field_value(inp, "op"))
	if e_op != nil {return {}, q.in_field(e_op, "op")}
	op, known := decode_op(name)
	if !known {return {}, fault("unknown op")}
	who, e_who := ranged(q.field_value(inp, "who"), 0, 2, "who outside the model alphabet")
	if e_who != nil {return {}, q.in_field(e_who, "who")}
	arg, e_arg := ranged(q.field_value(inp, "arg"), 0, ID_MAX, "arg outside the model alphabet")
	if e_arg != nil {return {}, q.in_field(e_arg, "arg")}
	switch op {
	case .Prepare, .Replace, .Revoke:
		if arg != 0 {return {}, fault("action carries an input it does not take")}
	case .Settle:
		if arg < 1 {return {}, fault("settle needs an outcome")}
	case .Create:
		if who < 1 {return {}, fault("create needs a selection")}
	case .Prefix_Prepare:
		if who > 1 {return {}, fault("invalid history intent")}
	case .Prefix_Select:
		if who != 0 {return {}, fault("invalid selection input")}
	case .Init, .Revoke_Grant, .Issue, .Accept, .Cancel, .Crash, .Reopen,
	     .Prefix_Stage, .Prefix_Ack, .Prefix_Reserve, .Prefix_Dispatch, .Prefix_Consume, .Prefix_Cut, .Prefix_Reopen:
		if who != 0 || arg != 0 {return {}, fault("action carries an input it does not take")}
	}
	return Action{op = op, who = who, arg = arg}, nil
}

decode_p :: proc(v: q.Value) -> (p: P_Obs, err: q.Decode_Error) {
	r := q.expect_record(v) or_return
	q.require_exact_fields(r, P_FIELDS[:]) or_return
	p.cnt = ranged(q.field_value(r, "cnt"), 0, 2, "cnt outside the model alphabet") or_return
	p.last = word(q.field_value(r, "last"), OUTCOME_WORDS[:], "unknown last outcome") or_return
	p.old = word(q.field_value(r, "old"), OUTCOME_WORDS[:], "unknown old outcome") or_return
	p.rev = ranged(q.field_value(r, "rev"), 0, CLOCK_MAX, "rev outside the model alphabet") or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	r.accepted = q.expect_bool(q.field_value(row, "acc")) or_return
	st := q.expect_record(q.field_value(row, "st")) or_return
	q.require_exact_fields(st, ST_FIELDS[:]) or_return
	o := &r.obs
	o.clock = ranged(q.field_value(st, "clock"), 0, CLOCK_MAX, "clock outside the model alphabet") or_return
	o.pt = decode_p(q.field_value(st, "pt")) or_return
	o.pa = decode_p(q.field_value(st, "pa")) or_return
	o.pb = decode_p(q.field_value(st, "pb")) or_return
	o.grant = word(q.field_value(st, "grant"), GRANT_WORDS[:], "unknown grant") or_return
	o.child = ranged(q.field_value(st, "child"), 0, ID_MAX, "child outside the model alphabet") or_return
	o.sel = word(q.field_value(st, "sel"), SEL_WORDS[:], "unknown selection") or_return
	o.admit = q.expect_bool(q.field_value(st, "admit")) or_return
	o.reason = word(q.field_value(st, "reason"), REASON_WORDS[:], "unknown reason") or_return
	o.blk = ranged(q.field_value(st, "blk"), -1, 2, "blk outside the model alphabet") or_return
	o.org0 = ranged(q.field_value(st, "org0"), -1, CLOCK_MAX, "org0 outside the model alphabet") or_return
	o.org1 = ranged(q.field_value(st, "org1"), -1, CLOCK_MAX, "org1 outside the model alphabet") or_return
	o.dl0 = ranged(q.field_value(st, "dl0"), -1, CLOCK_MAX, "dl0 outside the model alphabet") or_return
	o.dl1 = ranged(q.field_value(st, "dl1"), -1, CLOCK_MAX, "dl1 outside the model alphabet") or_return
	o.key0 = ranged(q.field_value(st, "key0"), -1, ID_MAX * 10 + 2, "key0 outside the model alphabet") or_return
	o.key1 = ranged(q.field_value(st, "key1"), -1, ID_MAX * 10 + 2, "key1 outside the model alphabet") or_return
	o.total = ranged(q.field_value(st, "total"), 0, TICKETS_WORKER, "total outside the model alphabet") or_return
	o.outcome = word(q.field_value(st, "outcome"), STAGE_WORDS[:], "unknown outcome") or_return
	o.outstanding = ranged(q.field_value(st, "outstanding"), 0, 1, "outstanding outside the model alphabet") or_return
	o.crashed = q.expect_bool(q.field_value(st, "crashed")) or_return
	o.reserved = ranged(q.field_value(st, "reserved"), 0, TICKETS_WORKER, "reserved outside the model alphabet") or_return
	o.executed = ranged(q.field_value(st, "executed"), 0, TICKETS_WORKER, "executed outside the model alphabet") or_return
	o.accepted = ranged(q.field_value(st, "accepted"), 0, TICKETS_WORKER, "accepted outside the model alphabet") or_return
	o.imports = ranged(q.field_value(st, "imports"), 0, 2, "imports outside the model alphabet") or_return
	p := q.expect_record(q.field_value(st, "prefix")) or_return
	q.require_exact_fields(p, PREFIX_FIELDS[:]) or_return
	o.prefix.phase = ranged(q.field_value(p, "phase"), 0, 9, "prefix phase") or_return
	o.prefix.preserve = q.expect_bool(q.field_value(p, "preserve")) or_return
	o.prefix.parent_clock = ranged(q.field_value(p, "parentClock"), 0, CLOCK_MAX, "prefix clock") or_return
	o.prefix.limit = ranged(q.field_value(p, "limit"), 0, 3, "prefix limit") or_return
	o.prefix.first = ranged(q.field_value(p, "first"), -1, CLOCK_MAX, "first origin") or_return
	o.prefix.second = ranged(q.field_value(p, "second"), -1, CLOCK_MAX, "second origin") or_return
	o.prefix.received = ranged(q.field_value(p, "received"), -1, CLOCK_MAX, "received input") or_return
	o.prefix.published = ranged(q.field_value(p, "published"), 0, 1, "prefix publications") or_return
	o.prefix.starts = ranged(q.field_value(p, "starts"), 0, 1, "prefix starts") or_return
	return
}

initial :: proc() -> Obs {
	none := P_Obs{last = "none", old = "none"}
	return Obs{
		pt = none, pa = none, pb = none, grant = "valid", sel = "none", reason = "none", blk = -1,
		org0 = -1, org1 = -1, dl0 = -1, dl1 = -1, key0 = -1, key1 = -1, outcome = "none",
		prefix = {first = -1, second = -1, received = -1},
	}
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != .Init {return false}
	s^ = State{}
	s.obs = initial()
	s.accepted = true
	return true
}

outcome_text :: proc(o: re.Outcome) -> string {
	switch o {
	case .Open: return "open"
	case .Success: return "success"
	case .Failure: return "failure"
	case .Revoked: return "revoked"
	case .Uncertain: return "uncertain"
	}
	return "none"
}

reason_text :: proc(r: re.Reason) -> string {
	switch r {
	case .Missing: return "missing"
	case .Latest_Failed: return "failed"
	case .Latest_Open: return "open"
	case .Latest_Revoked: return "revoked"
	case .Latest_Uncertain: return "uncertain"
	case .None, .No_Slots, .Too_Many, .Duplicate_Slot, .Disordered, .Bad_Depth: return "other"
	}
	return "other"
}

producer_index :: proc(who: re.Instance) -> int {
	for inst, i in INSTANCES {
		if re.same_instance(inst, who) {return i}
	}
	return -1
}

// Index of the latest attempt of a producer in the revision-ordered history.
latest_of :: proc(s: ^State, who: int) -> int {
	at := -1
	for a, i in s.hist[:s.hn] {
		if re.same_instance(a.instance, INSTANCES[who]) {at = i}
	}
	return at
}

count_of :: proc(s: ^State, who: int) -> int {
	n := 0
	for a in s.hist[:s.hn] {
		if re.same_instance(a.instance, INSTANCES[who]) {n += 1}
	}
	return n
}

push_attempt :: proc(s: ^State, who: int, attempt: u32, outcome: re.Outcome) {
	digest: [32]u8
	digest[0] = u8(s.obs.clock)
	digest[1] = u8(who)
	rev := u64(s.obs.clock)
	s.hist[s.hn] = re.Attempt{
		revision = rev, instance = INSTANCES[who], attempt = attempt, serial = u32(rev),
		outcome = outcome, ref_size = 4, ref_digest = digest,
	}
	s.hn += 1
}

// A settlement or revocation commits a newer revision for the latest attempt.
rewrite_latest :: proc(s: ^State, who: int, outcome: re.Outcome) {
	at := latest_of(s, who)
	a := s.hist[at]
	copy(s.hist[at:s.hn - 1], s.hist[at + 1:s.hn])
	s.hn -= 1
	s.obs.clock += 1
	s.hist[s.hn] = a
	s.hist[s.hn].revision = u64(s.obs.clock)
	s.hist[s.hn].outcome = outcome
	s.hist[s.hn].ref_digest[0] = u8(s.obs.clock)
	s.hn += 1
}

do_prepare :: proc(s: ^State, who: int) -> bool {
	if s.obs.child != 0 || count_of(s, who) != 0 {return false}
	s.obs.clock += 1
	push_attempt(s, who, 1, .Open)
	return true
}

do_replace :: proc(s: ^State, who: int) -> bool {
	if s.obs.child != 0 || count_of(s, who) != 1 {return false}
	if s.hist[latest_of(s, who)].outcome == .Open {return false}
	s.obs.clock += 1
	push_attempt(s, who, 2, .Open)
	return true
}

do_settle :: proc(s: ^State, who, arg: int) -> bool {
	if s.obs.child != 0 {return false}
	at := latest_of(s, who)
	if at < 0 || s.hist[at].outcome != .Open {return false}
	to := re.Outcome.Success
	switch arg {
	case 2: to = .Failure
	case 3: to = .Uncertain
	}
	rewrite_latest(s, who, to)
	return true
}

do_revoke :: proc(s: ^State, who: int) -> bool {
	if s.obs.child != 0 {return false}
	at := latest_of(s, who)
	if at < 0 {return false}
	if s.hist[at].outcome != .Open && s.hist[at].outcome != .Success {return false}
	rewrite_latest(s, who, .Revoked)
	return true
}

refuse :: proc(o: ^Obs, reason: string, blk: int) {
	o.admit, o.reason, o.blk = false, reason, blk
	o.org0, o.org1, o.dl0, o.dl1, o.key0, o.key1 = -1, -1, -1, -1, -1, -1
}

delivery_key :: proc(d: re.Delivery) -> int {
	return int(d.child) * 10 + int(d.slot) + 1
}

// Recount through the production tally. Outstanding is dispatched minus accepted.
recount :: proc(s: ^State) {
	c, _ := re.tally(s.records[:s.rn])
	o := &s.obs
	o.reserved, o.executed, o.accepted, o.imports = int(c.reservations), int(c.executed), int(c.accepted), int(c.imports)
	o.outstanding = o.executed - o.accepted
}

push_record :: proc(s: ^State, kind: re.Record_Kind, serial: u32) {
	s.records[s.rn] = re.Record{kind = kind, serial = serial}
	s.rn += 1
}

do_create :: proc(s: ^State, sel, cid: int) -> bool {
	o := &s.obs
	if o.child != 0 {return false}
	slots: [2]re.Instance
	ns := 1
	slots[0] = INSTANCES[0]
	if sel == 1 {
		slots[0], slots[1] = INSTANCES[1], INSTANCES[2]
		ns = 2
	}
	o.sel = "join" if sel == 1 else "worker"
	view: [MAX_HIST]re.Attempt
	history := mutant_history(s.hist[:s.hn], view[:])
	origins: [2]re.Origin
	n, d := re.decide(history, slots[:ns], origins[:])
	if !d.ok {
		blk := -1
		if who, can := re.selectable_producer(d); can {blk = producer_index(who)}
		refuse(o, reason_text(d.reason), blk)
		return true
	}
	mutant_origins(origins[:n])
	deliveries: [2]re.Delivery
	m, delivered := re.deliveries(u64(cid), SOURCE_ID, origins[:n], deliveries[:])
	if !delivered {
		refuse(o, "bad_id", -1)
		return true
	}
	if o.grant != "valid" {
		refuse(o, "denied", -1)
		return true
	}
	mutant_deliveries(deliveries[:m])
	o.child, o.admit, o.reason, o.blk = cid, true, "none", -1
	o.org0, o.dl0, o.key0 = int(origins[0].attempt.revision), int(deliveries[0].origin.attempt.revision), delivery_key(deliveries[0])
	o.org1, o.dl1, o.key1 = -1, -1, -1
	if m == 2 {
		o.org1, o.dl1, o.key1 = int(origins[1].attempt.revision), int(deliveries[1].origin.attempt.revision), delivery_key(deliveries[1])
	}
	o.total = TICKETS_JOIN if sel == 1 else TICKETS_WORKER
	o.outcome = "ready"
	for i in 0 ..< n {
		push_record(s, mutant_kind(.Import), u32(100 + i))
	}
	recount(s)
	return true
}

do_issue :: proc(s: ^State) -> bool {
	o := &s.obs
	if o.child == 0 || o.crashed || o.grant != "valid" || o.executed >= o.total {return false}
	if !(o.outcome == "ready" || (o.outcome == "running" && mutant_duplicate_issue())) {return false}
	serial := u32(o.executed + 1)
	push_record(s, .Reserve, serial)
	push_record(s, .Dispatch, serial)
	recount(s)
	o.outcome = "running"
	return true
}

do_accept :: proc(s: ^State) -> bool {
	o := &s.obs
	if o.child == 0 || o.crashed || o.outcome != "running" {return false}
	push_record(s, .Accept, u32(o.accepted + 1))
	recount(s)
	o.outcome = "pass" if o.accepted == o.total else "ready"
	return true
}

do_cancel :: proc(s: ^State) -> bool {
	o := &s.obs
	if o.child == 0 || !(o.outcome == "ready" || o.outcome == "running") {return false}
	o.outcome = "cancelled"
	return true
}

do_crash :: proc(s: ^State) -> bool {
	o := &s.obs
	if o.child == 0 || o.crashed || !(o.outcome == "ready" || o.outcome == "running") {return false}
	o.crashed = true
	return true
}

do_reopen :: proc(s: ^State) -> bool {
	o := &s.obs
	if o.child == 0 {return false}
	if o.crashed {
		o.crashed = false
		if o.outcome == "running" {o.outcome = "ambiguous"}
	}
	return true
}

// Refresh the per producer view from the mirrored history.
summarize :: proc(s: ^State) {
	for who in 0 ..< 3 {
		p := P_Obs{last = "none", old = "none"}
		for a in s.hist[:s.hn] {
			if re.same_instance(a.instance, INSTANCES[who]) {
				p.cnt += 1
				p.old = p.last
				p.last = outcome_text(a.outcome)
				p.rev = int(a.revision)
			}
		}
		switch who {
		case 0: s.obs.pt = p
		case 1: s.obs.pa = p
		case 2: s.obs.pb = p
		}
	}
}

advance_prefix :: proc(p: ^Prefix_Obs, prior, next_phase: int) -> bool {
	if p.phase != prior {return false}
	p.phase = next_phase
	return true
}

apply_prefix :: proc(s: ^State, a: Action) -> bool {
	p := &s.obs.prefix
	origins: [2]re.Origin
	#partial switch a.op {
	case .Prefix_Prepare:
		if p.phase != 0 || !re.prefix_budget(0, 1, 1, u32(a.arg), 3, 1) {return false}
		_, verified := re.decide(s.hist[:s.hn], INSTANCES[1:3], origins[:])
		if !verified.ok {return false}
		p.phase, p.preserve, p.parent_clock, p.limit = 1, a.who == 1, s.obs.clock, a.arg
		return true
	case .Prefix_Stage: return advance_prefix(p, 1, 2)
	case .Prefix_Select:
		if p.phase != 2 || !re.prefix_fence(p.parent_clock == s.obs.clock && a.arg != 1,
		   a.arg != 3, a.arg != 2, p.published == 0) {return false}
		_, verified := re.decide(s.hist[:s.hn], INSTANCES[1:3], origins[:])
		if !verified.ok {return false}
		deliveries: [1]re.Delivery
		last := origins[1]
		last.slot = 0
		slot := [1]re.Origin{last}
		if _, ok := re.deliveries(1, SOURCE_ID, slot[:], deliveries[:]); !ok {return false}
		p.received = int(deliveries[0].origin.attempt.revision)
		if p.preserve {p.first, p.second = int(origins[0].attempt.revision), int(last.attempt.revision)}
		p.phase, p.published = 3, 1
		return true
	case .Prefix_Ack: return advance_prefix(p, 3, 4)
	case .Prefix_Reserve: return advance_prefix(p, 4, 5)
	case .Prefix_Dispatch: return advance_prefix(p, 5, 6)
	case .Prefix_Consume:
		if p.phase != 6 || p.starts != 0 || !re.prefix_budget(0, 1, 1, u32(p.limit), 3, 1) {return false}
		p.phase, p.starts = 7, 1
		return true
	case .Prefix_Cut:
		if p.phase == 2 {return advance_prefix(p, 2, 9)}
		return advance_prefix(p, 3, 8)
	case .Prefix_Reopen:
		if p.phase == 8 || p.phase == 3 {p.phase = 4}
		return p.published == 1
	}
	return false
}

apply_step :: proc(s: ^State, action: Action) -> bool {
	// Bounded by the model, so a full buffer is an implementation fault.
	if s.hn + 1 > len(s.hist) || s.rn + 4 > len(s.records) {return false}
	switch action.op {
	case .Init: return false
	case .Prepare: s.accepted = do_prepare(s, action.who)
	case .Replace: s.accepted = do_replace(s, action.who)
	case .Settle: s.accepted = do_settle(s, action.who, action.arg)
	case .Revoke: s.accepted = do_revoke(s, action.who)
	case .Create: s.accepted = do_create(s, action.who, action.arg)
	case .Revoke_Grant:
		s.obs.grant = "revoked"
		s.accepted = true
	case .Issue: s.accepted = do_issue(s)
	case .Accept: s.accepted = do_accept(s)
	case .Cancel: s.accepted = do_cancel(s)
	case .Crash: s.accepted = do_crash(s)
	case .Reopen: s.accepted = do_reopen(s)
	case .Prefix_Prepare, .Prefix_Stage, .Prefix_Select, .Prefix_Ack, .Prefix_Reserve,
	     .Prefix_Dispatch, .Prefix_Consume, .Prefix_Cut, .Prefix_Reopen:
		s.accepted = apply_prefix(s, action)
	}
	summarize(s)
	return true
}

P_NAMES := [3][4]string{
	{"pt.cnt", "pt.last", "pt.old", "pt.rev"},
	{"pa.cnt", "pa.last", "pa.old", "pa.rev"},
	{"pb.cnt", "pb.last", "pb.old", "pb.rev"},
}

compare_p :: proc(diffs: ^[dynamic]q.Field_Diff, names: [4]string, e, a: P_Obs) -> bool {
	ok := q.check_field(diffs, names[0], e.cnt, a.cnt)
	ok = q.check_field(diffs, names[1], e.last, a.last) && ok
	ok = q.check_field(diffs, names[2], e.old, a.old) && ok
	ok = q.check_field(diffs, names[3], e.rev, a.rev) && ok
	return ok
}

compare :: proc(s: ^State, expected: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	// The expected row is an immutable parameter, so read it through a local copy.
	want := expected
	a, e := &s.obs, &want.obs
	ok := q.check_field(diffs, "accepted", want.accepted, s.accepted)
	ok = q.check_field(diffs, "clock", e.clock, a.clock) && ok
	ok = compare_p(diffs, P_NAMES[0], e.pt, a.pt) && ok
	ok = compare_p(diffs, P_NAMES[1], e.pa, a.pa) && ok
	ok = compare_p(diffs, P_NAMES[2], e.pb, a.pb) && ok
	ok = q.check_field(diffs, "grant", e.grant, a.grant) && ok
	ok = q.check_field(diffs, "child", e.child, a.child) && ok
	ok = q.check_field(diffs, "sel", e.sel, a.sel) && ok
	ok = q.check_field(diffs, "admit", e.admit, a.admit) && ok
	ok = q.check_field(diffs, "reason", e.reason, a.reason) && ok
	ok = q.check_field(diffs, "blk", e.blk, a.blk) && ok
	ok = q.check_field(diffs, "org0", e.org0, a.org0) && ok
	ok = q.check_field(diffs, "org1", e.org1, a.org1) && ok
	ok = q.check_field(diffs, "dl0", e.dl0, a.dl0) && ok
	ok = q.check_field(diffs, "dl1", e.dl1, a.dl1) && ok
	ok = q.check_field(diffs, "key0", e.key0, a.key0) && ok
	ok = q.check_field(diffs, "key1", e.key1, a.key1) && ok
	ok = q.check_field(diffs, "total", e.total, a.total) && ok
	ok = q.check_field(diffs, "outcome", e.outcome, a.outcome) && ok
	ok = q.check_field(diffs, "outstanding", e.outstanding, a.outstanding) && ok
	ok = q.check_field(diffs, "crashed", e.crashed, a.crashed) && ok
	ok = q.check_field(diffs, "reserved", e.reserved, a.reserved) && ok
	ok = q.check_field(diffs, "executed", e.executed, a.executed) && ok
	ok = q.check_field(diffs, "accepted_count", e.accepted, a.accepted) && ok
	ok = q.check_field(diffs, "imports", e.imports, a.imports) && ok
	ok = q.check_field(diffs, "prefix.phase", e.prefix.phase, a.prefix.phase) && ok
	ok = q.check_field(diffs, "prefix.preserve", e.prefix.preserve, a.prefix.preserve) && ok
	ok = q.check_field(diffs, "prefix.parentClock", e.prefix.parent_clock, a.prefix.parent_clock) && ok
	ok = q.check_field(diffs, "prefix.limit", e.prefix.limit, a.prefix.limit) && ok
	ok = q.check_field(diffs, "prefix.first", e.prefix.first, a.prefix.first) && ok
	ok = q.check_field(diffs, "prefix.second", e.prefix.second, a.prefix.second) && ok
	ok = q.check_field(diffs, "prefix.received", e.prefix.received, a.prefix.received) && ok
	ok = q.check_field(diffs, "prefix.published", e.prefix.published, a.prefix.published) && ok
	ok = q.check_field(diffs, "prefix.starts", e.prefix.starts, a.prefix.starts) && ok
	return ok
}

action_name :: proc(action: Action) -> string {
	switch action.op {
	case .Init: return "init"
	case .Prepare: return "prepare"
	case .Replace: return "replace"
	case .Settle: return "settle"
	case .Revoke: return "revoke"
	case .Create: return "create"
	case .Revoke_Grant: return "revokeGrant"
	case .Issue: return "issue"
	case .Accept: return "accept"
	case .Cancel: return "cancel"
	case .Crash: return "crash"
	case .Reopen: return "reopen"
	case .Prefix_Prepare, .Prefix_Stage, .Prefix_Select, .Prefix_Ack, .Prefix_Reserve,
	     .Prefix_Dispatch, .Prefix_Consume, .Prefix_Cut, .Prefix_Reopen:
		return PREFIX_NAMES[int(action.op) - int(Op.Prefix_Prepare)]
	}
	return "?"
}

cleanup :: proc(s: ^State) {}

main :: proc() {
	driver := q.Driver(State, Expected, Action){
		name            = "rerunevidence",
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
