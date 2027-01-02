package main

import "core:fmt"
import "core:mem"
import "core:os"
import p ".."
import q "../../../vendor/raven/quint-odin"

FIELDS := [?]string{"st", "inp", "decision", "effect"}
INPUT := [?]string{"op", "peer", "instance", "session", "epoch", "policy", "now", "tuple", "challenge", "digest"}
TUPLE := [?]string{"peer", "instance", "epoch", "gen", "deadline", "digest"}
STATE := [?]string{"epoch", "now", "peers", "held", "veto", "tuple", "challenge", "phase", "charges", "publications", "result", "authorizations"}
PEER := [?]string{"instance", "session", "contact"}

Actual :: struct {
	s: p.Lease_State,
	reply: p.Lease_Reply,
}

Expected :: struct {
	decision, effect, phase: string,
	epoch, now, challenge, charges, publications, result: i64,
	held, veto: bool,
	tuple: p.Lease_Tuple,
	peers: [2]p.Lease_Peer,
	authorizations: [2]bool,
}

Action :: struct {
	name: string,
	event: p.Lease_Event,
}

fault :: proc(text: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, text, 0}
}

bounded :: proc(r: q.Record, name: string, max_value: i64) -> (out: i64, err: q.Decode_Error) {
	n := q.expect_int(q.field_value(r, name), i64) or_return
	if n < 0 || n > max_value {return 0, q.in_field(fault("outside model range"), name)}
	return n, nil
}

peer_id :: proc(i: i64) -> p.Lease_Peer_Id {
	return {0 = 'a' + u8(i)}
}

input_digest :: proc(d: u8) -> p.Lease_Input {
	if d == 0 {return {}}
	return {{0 = 4}, 1, 8, {0 = d}, {0 = 5}}
}

decode_tuple :: proc(v: q.Value) -> (out: p.Lease_Tuple, err: q.Decode_Error) {
	r := q.expect_record(v) or_return
	q.require_exact_fields(r, TUPLE[:]) or_return
	peer := bounded(r, "peer", 1) or_return
	inc := bounded(r, "instance", 255) or_return
	epoch := bounded(r, "epoch", 1024) or_return
	gen := bounded(r, "gen", 2) or_return
	deadline := bounded(r, "deadline", 1_000_000) or_return
	digest := bounded(r, "digest", 255) or_return
	if gen == 0 {
		if peer != 0 || inc != 0 || epoch != 0 || deadline != 0 || digest != 0 {return {}, fault("noncanonical empty tuple")}
		return {}, nil
	}
	return {
		binding = {epoch = u32(epoch), attempt = u8(gen), gen = u32(gen), deadline = u64(deadline)},
		realm = {0 = 1}, peer = peer_id(peer), instance = {0 = u8(inc)}, policy = 7,
		policy_digest = {0 = 3}, image = {0 = 4}, attempt_cap = 2, charge_cap = 2,
		input = input_digest(u8(digest)),
	}, nil
}

decode_action :: proc(row: q.Record, _a: mem.Allocator) -> (out: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, FIELDS[:]) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, INPUT[:]) or_return
	name := q.expect_string(q.field_value(r, "op")) or_return
	kind: p.Lease_Kind
	switch name {
	case "init": kind = .Open
	case "takeover": kind = .Takeover
	case "tick": kind = .Tick
	case "join": kind = .Join
	case "contact": kind = .Contact
	case "disconnect": kind = .Disconnect
	case "reserve": kind = .Reserve
	case "ready": kind = .Ready
	case "authorize": kind = .Authorize
	case "result": kind = .Result
	case "cancel": kind = .Cancel
	case "lose": kind = .Lose
	case "challenge": kind = .Challenge
	case "stopped": kind = .Stopped
	case: return {}, fault("unknown op")
	}
	e := p.Lease_Event{kind = kind, boot = {0 = 2}, native_consent = true}
	e.peer = peer_id(bounded(r, "peer", 1) or_return)
	e.epoch = u32(bounded(r, "epoch", 1024) or_return)
	e.now = u64(bounded(r, "now", 1_000_000) or_return)
	e.tuple = decode_tuple(q.field_value(r, "tuple")) or_return
	e.challenge[0] = u8(bounded(r, "challenge", 255) or_return)
	e.digest[0] = u8(bounded(r, "digest", 255) or_return)
	e.input = input_digest(e.digest[0])
	e.evidence = {peer = e.peer, epoch = e.epoch, policy = u32(bounded(r, "policy", 255) or_return),
		policy_digest = {0 = 3}, image = {0 = 4}, capacity = 1, native = true}
	instance := bounded(r, "instance", 255) or_return
	session := bounded(r, "session", 4096) or_return
	e.evidence.instance[0] = u8(instance)
	e.evidence.session[0], e.evidence.session[1] = u8(session), u8(session >> 8)
	if kind == .Open {
		e.config = {realm = {0 = 1}, boot = {0 = 2}, policy = 7, policy_digest = {0 = 3},
			image = {0 = 4}, attempt_cap = 2, charge_cap = 2,
			peers = {{peer_id(0), true}, {peer_id(1), true}}}
	}
	return {name, e}, nil
}

decode_expected :: proc(row: q.Record, _a: mem.Allocator) -> (out: Expected, err: q.Decode_Error) {
	e: Expected
	r := q.expect_record(q.field_value(row, "st")) or_return
	q.require_exact_fields(r, STATE[:]) or_return
	e.decision = q.expect_string(q.field_value(row, "decision")) or_return
	e.effect = q.expect_string(q.field_value(row, "effect")) or_return
	e.phase = q.expect_string(q.field_value(r, "phase")) or_return
	e.now = bounded(r, "now", 1_000_000) or_return
	e.epoch = bounded(r, "epoch", 1024) or_return
	e.challenge = bounded(r, "challenge", 255) or_return
	e.charges = bounded(r, "charges", 2) or_return
	e.publications = bounded(r, "publications", 1) or_return
	e.result = bounded(r, "result", 255) or_return
	e.held = q.expect_bool(q.field_value(r, "held")) or_return
	e.veto = q.expect_bool(q.field_value(r, "veto")) or_return
	e.tuple = decode_tuple(q.field_value(r, "tuple")) or_return
	peers := q.expect_list(q.field_value(r, "peers")) or_return
	charges := q.expect_list(q.field_value(r, "authorizations")) or_return
	if len(peers) != 2 || len(charges) != 2 {return {}, fault("expected two peers and two attempts")}
	for v, i in peers {
		rec := q.expect_record(v) or_return
		q.require_exact_fields(rec, PEER[:]) or_return
		e.peers[i].instance[0] = u8(bounded(rec, "instance", 255) or_return)
		session := bounded(rec, "session", 4096) or_return
		e.peers[i].session[0], e.peers[i].session[1] = u8(session), u8(session >> 8)
		e.peers[i].contact = u64(bounded(rec, "contact", 1_000_000) or_return)
		e.authorizations[i] = q.expect_bool(charges[i]) or_return
	}
	return e, nil
}

apply_init :: proc(a: ^Actual, act: Action) -> bool {
	if act.event.kind != .Open || a.s.batch.open {return false}
	a.reply = p.lease_step(&a.s, act.event)
	return a.s.batch.open
}

apply_step :: proc(a: ^Actual, act: Action) -> bool {
	if act.event.kind == .Open || !a.s.batch.open {return false}
	a.reply = p.lease_step(&a.s, act.event)
	return true
}

binding_text :: proc(t: p.Lease_Tuple) -> string {
	return fmt.tprintf("%v", t)
}

compare :: proc(actual: ^Actual, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	s := &actual.s
	j := &s.batch.jobs[0]
	ok := q.check_field(diffs, "decision", e.decision, fmt.tprintf("%v", actual.reply.decision))
	ok = q.check_field(diffs, "effect", e.effect, fmt.tprintf("%v", actual.reply.effect)) && ok
	ok = q.check_field(diffs, "phase", e.phase, fmt.tprintf("%v", j.phase)) && ok
	ok = q.check_field(diffs, "held", e.held, s.batch.owner[0] == 0) && ok
	ok = q.check_field(diffs, "tuple", binding_text(e.tuple), binding_text(s.tuple)) && ok
	ok = q.check_field(diffs, "veto", e.veto, s.batch.cancel) && ok
	ok = q.check_field(diffs, "epoch", e.epoch, i64(s.batch.epoch)) && ok
	ok = q.check_field(diffs, "clock", e.now, i64(s.now)) && ok
	ok = q.check_field(diffs, "challenge", e.challenge, i64(s.challenge[0])) && ok
	ok = q.check_field(diffs, "charges", e.charges, i64(s.batch.charges)) && ok
	ok = q.check_field(diffs, "publications", e.publications, i64(j.published)) && ok
	ok = q.check_field(diffs, "result", e.result, i64(j.digest[0])) && ok
	for peer, index in s.peers {
		want := e.peers[index]
		ok = q.check_field(diffs, fmt.tprintf("peer%d.instance", index), i64(want.instance[0]), i64(peer.instance[0])) && ok
		ok = q.check_field(diffs, fmt.tprintf("peer%d.session", index), i64(want.session[0]) + 256 * i64(want.session[1]),
			i64(peer.session[0]) + 256 * i64(peer.session[1])) && ok
		ok = q.check_field(diffs, fmt.tprintf("peer%d.contact", index), i64(want.contact), i64(peer.contact)) && ok
		view, good := p.lease_view(s, peer_id(i64(index)), s.now, s.now)
		live := want.session != {} && e.now >= i64(want.contact) && e.now - i64(want.contact) < 1000
		ok = q.check_field(diffs, fmt.tprintf("peer%d.connected", index), live, good && view.liveness == .Connected) && ok
		ok = q.check_field(diffs, fmt.tprintf("attempt%d.charged", index + 1), e.authorizations[index], s.charged[index]) && ok
	}
	ok = q.check_field(diffs, "invariant", true, p.lease_invariant(s)) && ok
	return ok
}

action_name :: proc(a: Action) -> string {return a.name}

main :: proc() {
	driver := q.Driver(Actual, Expected, Action){
		name = "worker-lease",
		decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare, action_name = action_name,
	}
	os.exit(q.run_cli(driver))
}
