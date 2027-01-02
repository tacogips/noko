package main

// ITF replay runner for odin/consoleview/consoleview.qnt. It applies every
// step to the public decisions of consoleview, consolehost and
// servingadmission. Trace text is untrusted and is decoded to closed sets and
// bounded integers before it reaches production code.
//
// A mutant build adds -define:CV_MUTANT=NAME and swaps one decision. The
// mutants are equal_revision, aliased_binding, bypassed_grant,
// invented_counts, stale_completion, old_retire and empty_inventory.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import cv ".."
import ch "../../consolehost"
import sa "../../servingadmission"

MUTANT :: #config(CV_MUTANT, "")

ROW_VARS := [?]string{"op", "inG", "inK", "inRev", "inArg", "inDt", "clock", "st"}

ST_VARS := [?]string {
	"accepted", "pubResult", "published", "revision", "prevRevision", "attached", "attGen", "gen",
	"retired", "leaseLive", "leaseDeadline", "queued", "running", "ticket", "readGranted", "reads",
	"captured", "capGen", "capK", "capRevision", "status", "seenRunning", "seenQueued", "seenOpen", "result",
}

OPS := [?]string{"init", "publish", "queue", "start", "close", "open", "tick", "read", "reply", "retire", "replace", "finish"}
ARGS := [?]string{"none", "good", "aliased", "wrongKey", "console-read", "session", "absent", "failed", "empty", "run"}
PUB_RESULTS := [?]string{"none", "ok", "invalid", "stale"}
STATUSES := [?]string{"none", "stopped", "running"}
RESULTS := [?]string{"none", "empty", "run", "fail"}

MAX_ID :: 8
MAX_TICK :: 100_000_000_000_000

Action :: struct {
	op, arg:           string, // static members of OPS and ARGS
	g, k, rev, dt:     int,
}

// The observable record shared by the model and production.
View :: struct {
	accepted:                                         bool,
	pub_result:                                       string,
	published:                                        bool,
	revision, prev_revision:                          int,
	attached:                                         bool,
	att_gen, gen:                                     int,
	retired, lease_live:                              bool,
	lease_deadline, queued, running, ticket:          int,
	read_granted:                                     bool,
	reads:                                            int,
	captured:                                         bool,
	cap_gen, cap_k, cap_revision:                     int,
	status:                                           string,
	seen_running, seen_queued:                        int,
	seen_open:                                        bool,
	result:                                           string,
}

State :: struct {
	st:           sa.State,
	pub:          cv.Publication,
	owner:        cv.Controller,
	ticket:       cv.Ticket,
	captured:     bool,
	accepted:     bool,
	pub_result:   string,
	prev:         int,
	reads:        int,
	status:       string,
	seen_running: int,
	seen_queued:  int,
	seen_open:    bool,
	result:       string,
	clock:        u64,
}

// Storage of published candidates. A later attempt never rewrites an earlier
// value.
Slot :: struct {
	definitions: [2]cv.Definition,
	metadata:    [2]cv.Metadata,
	bindings:    [2]cv.Binding,
}

MAX_SLOTS :: 128
slots: [MAX_SLOTS]Slot
used: int

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(v: q.Value, lo, hi: int) -> (out: int, err: q.Decode_Error) {
	x := q.expect_int(v, int) or_return
	if x < lo || x > hi { return 0, fault("integer outside the model alphabet") }
	return x, nil
}

member :: proc(v: q.Value, set: []string) -> (out: string, err: q.Decode_Error) {
	name := q.expect_string(v) or_return
	for item in set {
		if item == name { return item, nil }
	}
	return "", fault("unknown name")
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (out: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, ROW_VARS[:]) or_return
	out.op = member(q.field_value(row, "op"), OPS[:]) or_return
	out.arg = member(q.field_value(row, "inArg"), ARGS[:]) or_return
	out.g = ranged(q.field_value(row, "inG"), 0, MAX_ID) or_return
	out.k = ranged(q.field_value(row, "inK"), 0, MAX_ID) or_return
	out.rev = ranged(q.field_value(row, "inRev"), -MAX_ID, MAX_ID) or_return
	out.dt = ranged(q.field_value(row, "inDt"), 0, MAX_TICK) or_return
	return out, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: View, err: q.Decode_Error) {
	q.require_exact_fields(row, ROW_VARS[:]) or_return
	s := q.expect_record(q.field_value(row, "st")) or_return
	q.require_exact_fields(s, ST_VARS[:]) or_return
	flag :: proc(s: q.Record, name: string) -> (bool, q.Decode_Error) {
		return q.expect_bool(q.field_value(s, name))
	}
	number :: proc(s: q.Record, name: string) -> (int, q.Decode_Error) {
		return ranged(q.field_value(s, name), -MAX_ID, MAX_TICK)
	}
	r.accepted = flag(s, "accepted") or_return
	r.pub_result = member(q.field_value(s, "pubResult"), PUB_RESULTS[:]) or_return
	r.published = flag(s, "published") or_return
	r.revision = number(s, "revision") or_return
	r.prev_revision = number(s, "prevRevision") or_return
	r.attached = flag(s, "attached") or_return
	r.att_gen = number(s, "attGen") or_return
	r.gen = number(s, "gen") or_return
	r.retired = flag(s, "retired") or_return
	r.lease_live = flag(s, "leaseLive") or_return
	r.lease_deadline = number(s, "leaseDeadline") or_return
	r.queued = number(s, "queued") or_return
	r.running = number(s, "running") or_return
	r.ticket = number(s, "ticket") or_return
	r.read_granted = flag(s, "readGranted") or_return
	r.reads = number(s, "reads") or_return
	r.captured = flag(s, "captured") or_return
	r.cap_gen = number(s, "capGen") or_return
	r.cap_k = number(s, "capK") or_return
	r.cap_revision = number(s, "capRevision") or_return
	r.status = member(q.field_value(s, "status"), STATUSES[:]) or_return
	r.seen_running = number(s, "seenRunning") or_return
	r.seen_queued = number(s, "seenQueued") or_return
	r.seen_open = flag(s, "seenOpen") or_return
	r.result = member(q.field_value(s, "result"), RESULTS[:]) or_return
	return
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != "init" { return false }
	used = 0
	s^ = {}
	state, ok := sa.init(1)
	if !ok || !cv.attach(&s.owner, 1) { return false }
	s.st = state
	s.accepted = true
	s.pub_result, s.status, s.result = "none", "none", "none"
	return true
}

publish_step :: proc(s: ^State, a: Action) -> bool {
	if used >= MAX_SLOTS { return false }
	slot := &slots[used]
	used += 1
	slot.definitions = {{id = "a", workflow_id = "w"}, {id = "b", workflow_id = "w"}}
	slot.metadata = {{id = "a"}, {id = "b"}}
	slot.bindings = {{key = "a", bound_to = "a", owner = 1}, {key = "b", bound_to = "b", owner = 2}}
	if a.arg == "aliased" {
		when MUTANT != "aliased_binding" { slot.bindings[1].owner = 1 }
	}
	if a.arg == "wrongKey" { slot.bindings[0].bound_to = "b" }
	candidate := cv.Candidate{
		profile = "p",
		revision = i64(a.rev),
		definitions = slot.definitions[:],
		metadata = slot.metadata[:],
		controllers = slot.bindings[:],
	}
	s.prev = int(s.pub.value.revision)
	result := cv.publish(&s.pub, candidate, "p")
	when MUTANT == "equal_revision" {
		if result == .Stale && i64(a.rev) == s.pub.value.revision {
			s.pub = {published = true, value = candidate}
			result = .Ok
		}
	}
	switch result {
	case .Ok: s.pub_result = "ok"
	case .Invalid: s.pub_result = "invalid"
	case .Stale: s.pub_result = "stale"
	}
	s.accepted = result == .Ok
	return true
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	k := u64(a.k)
	switch a.op {
	case "publish":
		return publish_step(s, a)
	case "queue":
		grant := cv.Grant{scope = a.arg, profile = "p", generation = s.st.generation, run_id = 7}
		admitted := cv.grant_admits(grant, "p", u64(a.g), 7)
		when MUTANT == "bypassed_grant" { admitted = true }
		s.accepted = admitted && sa.queue(&s.st, s.st.generation, k, s.clock)
	case "start":
		s.accepted = sa.start(&s.st, s.st.generation, k, s.clock)
	case "close", "open":
		kind := sa.Control_Kind.Close if a.op == "close" else sa.Control_Kind.Open
		effect := sa.control(&s.st, sa.Control{kind = kind, generation = s.st.generation, request = 1}, s.clock)
		s.accepted = effect.outcome == .Ack
	case "tick":
		s.clock += u64(a.dt)
		s.accepted = true
	case "read":
		s.accepted = sa.read(&s.st, s.st.generation, k)
		if s.accepted {
			s.reads += 1
			s.captured = true
			s.ticket = {generation = s.st.generation, ordinal = k, revision = s.pub.value.revision}
			seen, ok := cv.observe(ch.sample(&s.st, s.owner, s.clock))
			if !ok { return false }
			s.status = "running" if seen.active else "stopped"
			s.seen_running, s.seen_queued, s.seen_open = int(seen.running), int(seen.queued), seen.admission_open
			when MUTANT == "invented_counts" { s.seen_queued += 1 }
			s.result = "none"
		}
	case "reply":
		if !s.captured {
			s.accepted = false
			return true
		}
		reply: cv.Reply
		switch a.arg {
		case "absent": reply = .Absent
		case "failed": reply = .Failed
		case "empty": reply = .Empty
		case "run": reply = .Run
		case: return false
		}
		source := cv.overview_source(reply)
		when MUTANT == "empty_inventory" {
			if reply == .Absent { source = .No_Runs }
		}
		current := cv.Ticket{generation = s.st.generation, ordinal = s.st.ticket, revision = s.pub.value.revision}
		released := cv.release_ok(s.ticket, current, s.owner.attached, s.st.retired)
		when MUTANT == "stale_completion" { released = true }
		s.accepted = released && source != .Unavailable
		s.captured = false
		s.result = "fail"
		if s.accepted { s.result = "run" if source == .One_Run else "empty" }
	case "retire":
		generation := u64(a.g)
		when MUTANT == "old_retire" { generation = s.owner.generation }
		s.accepted = cv.detach(&s.owner, generation)
		if s.accepted { sa.retire(&s.st) }
	case "replace":
		s.accepted = cv.attach(&s.owner, u64(a.g))
		if s.accepted {
			state, ok := sa.init(u64(a.g))
			if !ok { return false }
			s.st = state
		}
	case "finish":
		s.accepted = sa.finish(&s.st, u64(a.g), k)
	case:
		return false
	}
	return true
}

compare :: proc(s: ^State, e: View, diffs: ^[dynamic]q.Field_Diff) -> bool {
	x := &s.st
	ok := q.check_field(diffs, "accepted", e.accepted, s.accepted)
	ok = q.check_field(diffs, "pubResult", e.pub_result, s.pub_result) && ok
	ok = q.check_field(diffs, "published", e.published, s.pub.published) && ok
	ok = q.check_field(diffs, "revision", e.revision, int(s.pub.value.revision)) && ok
	ok = q.check_field(diffs, "prevRevision", e.prev_revision, s.prev) && ok
	ok = q.check_field(diffs, "attached", e.attached, s.owner.attached) && ok
	ok = q.check_field(diffs, "attGen", e.att_gen, int(s.owner.generation)) && ok
	ok = q.check_field(diffs, "gen", e.gen, int(x.generation)) && ok
	ok = q.check_field(diffs, "retired", e.retired, x.retired) && ok
	ok = q.check_field(diffs, "leaseLive", e.lease_live, x.lease_live) && ok
	ok = q.check_field(diffs, "leaseDeadline", e.lease_deadline, int(x.lease_deadline)) && ok
	ok = q.check_field(diffs, "queued", e.queued, int(x.queued)) && ok
	ok = q.check_field(diffs, "running", e.running, int(x.running)) && ok
	ok = q.check_field(diffs, "ticket", e.ticket, int(x.ticket)) && ok
	ok = q.check_field(diffs, "readGranted", e.read_granted, x.read_granted) && ok
	ok = q.check_field(diffs, "reads", e.reads, s.reads) && ok
	ok = q.check_field(diffs, "captured", e.captured, s.captured) && ok
	ok = q.check_field(diffs, "capGen", e.cap_gen, int(s.ticket.generation)) && ok
	ok = q.check_field(diffs, "capK", e.cap_k, int(s.ticket.ordinal)) && ok
	ok = q.check_field(diffs, "capRevision", e.cap_revision, int(s.ticket.revision)) && ok
	ok = q.check_field(diffs, "status", e.status, s.status) && ok
	ok = q.check_field(diffs, "seenRunning", e.seen_running, s.seen_running) && ok
	ok = q.check_field(diffs, "seenQueued", e.seen_queued, s.seen_queued) && ok
	ok = q.check_field(diffs, "seenOpen", e.seen_open, s.seen_open) && ok
	ok = q.check_field(diffs, "result", e.result, s.result) && ok
	if !sa.invariant(x) {
		ok = q.check_field(diffs, "invariant", true, false) && ok
	}
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.op
}

cleanup :: proc(s: ^State) {}

main :: proc() {
	driver := q.Driver(State, View, Action){
		name            = "consoleview",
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
