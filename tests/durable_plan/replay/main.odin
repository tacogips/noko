package main

// ITF replay consumer for odin/runhost/durable_plan.qnt. Each trace row is
// decoded once into inputs (`inp`) and once into expected observables. The
// consumer runs the inputs through the production decisions in odin/runhost
// and flowrun and compares what it observes after each step:
//
//   admission and digests   runhost.plan_digests (the create and reopen path)
//   projected bytes         runhost.plan_project over the real flowplan step
//   pin equality            runhost.plan_pin_matches
//   launch material         runhost.plan_material_ok
//   authority, owner, time  runhost.consume_start with fr.remaining_ms
//
// The model integers name a pair of digests. The consumer derives each
// digest as SHA-256 of a domain byte, the real compiler digest of the
// admitted source and the integer, so revision and instance vary
// independently and every comparison runs on real 32-byte values.
// Expected observables are never copied into the consumer state. The
// admission verdict selects only the source text and consent that the
// production admission must then accept or refuse on its own.
//
// Four mutants are compiled in with -define:DURABLE_MUTANT=NAME:
//   ignore_instance  compares the pin with its own instance
//   raw_input        launches the raw incoming bytes instead of the projection
//   early_write      counts the create writes before admission
//   reissue          launches again when recovery finds confirmed work
//
// Not covered here, owned by native and process tests: the filesystem,
// the clock as an OS call, allocation failure, the launcher and the
// scheduler budget, which the consumer compares as plain counts.

import "core:crypto/sha2"
import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import fr "../../../odin/flowrun"
import rs "../../../odin/runstate"
import runhost "../../../odin/runhost"

MUTANT :: #config(DURABLE_MUTANT, "")

CREATE_WRITES :: 4
TEXT_MAX :: 32
KIND_REV :: u8(1)
KIND_INST :: u8(2)

STATE_VARS := [?]string{"inp", "st", "prev", "acc", "reason", "hist"}
INP_FIELDS := [?]string {
	"op", "adm", "why", "target", "rev", "inst", "projOk", "raw", "proj",
	"fresh", "ownerOk", "now", "outcome",
}
ST_FIELDS := [?]string {
	"created", "opened", "fileOk", "fileRev", "fileInst", "srcRev", "srcInst",
	"pinHas", "pinRev", "pinInst", "oRev", "oInst", "phase", "resvRaw", "resvProj",
	"writes", "launches", "limit", "deadline", "recovery", "lBytes",
	"lPinRev", "lPinInst", "lSrcRev", "lSrcInst", "lFresh", "lOwner", "lNow",
}
OPS := [?]string{"init", "create", "reopen", "replace", "restore", "reserve", "dispatch", "recover"}
WHYS := [?]string{"", "invalid_json", "invalid_plan", "unsupported", "denied"}
TARGETS := [?]string{"", "file", "absent", "source", "pin", "nopin"}
OUTCOMES := [?]string{"confirmed", "pending"}

GOOD :: `{"format":"noko-plan-1","id":"root","extends":"base","steps":[{"id":"work","nodeId":"a","input":{"kind":"prefix","value":"ask-"}}],"bases":[{"id":"base","entryStepId":"seed","nodes":[{"id":"n","kind":"literal","text":"seed"},{"id":"a","kind":"agent"}],"steps":[{"id":"seed","nodeId":"n"}],"transitions":[{"fromStepId":"seed","target":{"kind":"local","toStepId":"work"}}]}]}`
BAD_JSON :: `{"format":"noko-plan-1"`
BAD_PLAN :: `{"format":"noko-plan-1","id":"t","entryStepId":"s","nodes":[],"steps":[{"id":"s","nodeId":"x"}],"transitions":[]}`
ADVISORY :: `{"format":"noko-plan-1","id":"r","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"seed"},{"id":"a","kind":"agent"},{"id":"p","kind":"pass"}],"steps":[{"id":"s","nodeId":"n"},{"id":"work","nodeId":"a","failurePolicy":{"kind":"advisory","text":"fallback"}},{"id":"end","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"work"}},{"fromStepId":"work","target":{"kind":"local","toStepId":"end"}}]}`

Pair :: struct {
	rev, inst: i64,
}

Text :: struct {
	b: [TEXT_MAX]u8,
	n: int,
}

Action :: struct {
	op, why, target, raw, outcome:     string,
	adm, proj_ok, fresh, owner_ok:      bool,
	rev, inst, now:                     i64,
	limit, file_rev, file_inst, deadline: i64, // init only, read from the initial configuration
}

Expected :: struct {
	acc:                                 bool,
	reason:                              string,
	created, opened, file_ok, pin_has:   bool,
	file, src, pin, orig:                Pair,
	phase, recovery:                     string,
	resv_raw, resv_proj, l_bytes:        string,
	writes, launches, limit, deadline:   i64,
	l_pin, l_src:                        Pair,
	l_fresh, l_owner:                    bool,
	l_now:                               i64,
}

State :: struct {
	initialized:                       bool,
	acc:                               bool,
	reason:                            string,
	created, opened, file_ok, pin_has: bool,
	file, src, pin, orig, hyd:         Pair,
	base:                              runhost.Plan_Digests,
	phase, recovery:                   string,
	resv_raw, resv_proj, l_bytes:      Text,
	writes, launches, limit, deadline: i64,
	l_pin, l_src:                      Pair,
	l_fresh, l_owner:                  bool,
	l_now:                             i64,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

get_bool :: proc(r: q.Record, name: string) -> (bool, q.Decode_Error) {
	v, e := q.expect_bool(q.field_value(r, name))
	if e != nil {
		return false, q.in_field(e, name)
	}
	return v, nil
}

get_int :: proc(r: q.Record, name: string, hi: i64) -> (i64, q.Decode_Error) {
	x, e := q.expect_int(q.field_value(r, name), i64)
	if e != nil {
		return 0, q.in_field(e, name)
	}
	if x < 0 || x > hi {
		return 0, q.in_field(fault("outside the model alphabet"), name)
	}
	return x, nil
}

get_str :: proc(r: q.Record, name: string, allowed: []string) -> (string, q.Decode_Error) {
	v, e := q.expect_string(q.field_value(r, name))
	if e != nil {
		return "", q.in_field(e, name)
	}
	if len(v) > TEXT_MAX {
		return "", q.in_field(fault("text too long"), name)
	}
	if len(allowed) > 0 {
		for a in allowed {
			if a == v {
				return v, nil
			}
		}
		return "", q.in_field(fault("outside the model alphabet"), name)
	}
	return v, nil
}

get_pair :: proc(r: q.Record, rev_name, inst_name: string) -> (p: Pair, err: q.Decode_Error) {
	p.rev = get_int(r, rev_name, 200) or_return
	p.inst = get_int(r, inst_name, 200) or_return
	return
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	act.op = get_str(inp, "op", OPS[:]) or_return
	act.adm = get_bool(inp, "adm") or_return
	act.why = get_str(inp, "why", WHYS[:]) or_return
	act.target = get_str(inp, "target", TARGETS[:]) or_return
	act.rev = get_int(inp, "rev", 200) or_return
	act.inst = get_int(inp, "inst", 200) or_return
	act.proj_ok = get_bool(inp, "projOk") or_return
	act.raw = get_str(inp, "raw", nil) or_return
	// The model's own projected text is shape-checked and never used as input.
	if _, perr := get_str(inp, "proj", nil); perr != nil {
		return {}, perr
	}
	act.fresh = get_bool(inp, "fresh") or_return
	act.owner_ok = get_bool(inp, "ownerOk") or_return
	act.now = get_int(inp, "now", 200) or_return
	act.outcome = get_str(inp, "outcome", OUTCOMES[:]) or_return
	if act.op == "init" {
		stv := q.expect_record(q.field_value(row, "st")) or_return
		act.limit = get_int(stv, "limit", 9) or_return
		act.file_rev = get_int(stv, "fileRev", 100) or_return
		act.file_inst = get_int(stv, "fileInst", 100) or_return
		act.deadline = get_int(stv, "deadline", 200) or_return
		if act.limit < 1 || act.deadline < 1 {
			return {}, fault("init needs a positive limit and deadline")
		}
	}
	return act, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	e.acc = q.expect_bool(q.field_value(row, "acc")) or_return
	e.reason = q.expect_string(q.field_value(row, "reason")) or_return
	// History and the previous state are model-only. Their shape is still checked.
	hist := q.expect_list(q.field_value(row, "hist")) or_return
	for entry in hist {
		_ = q.expect_string(entry) or_return
	}
	prev := q.expect_record(q.field_value(row, "prev")) or_return
	q.require_exact_fields(prev, ST_FIELDS[:]) or_return
	stv := q.expect_record(q.field_value(row, "st")) or_return
	q.require_exact_fields(stv, ST_FIELDS[:]) or_return
	e.created = get_bool(stv, "created") or_return
	e.opened = get_bool(stv, "opened") or_return
	e.file_ok = get_bool(stv, "fileOk") or_return
	e.pin_has = get_bool(stv, "pinHas") or_return
	e.file = get_pair(stv, "fileRev", "fileInst") or_return
	e.src = get_pair(stv, "srcRev", "srcInst") or_return
	e.pin = get_pair(stv, "pinRev", "pinInst") or_return
	e.orig = get_pair(stv, "oRev", "oInst") or_return
	e.phase = get_str(stv, "phase", nil) or_return
	e.recovery = get_str(stv, "recovery", nil) or_return
	e.resv_raw = get_str(stv, "resvRaw", nil) or_return
	e.resv_proj = get_str(stv, "resvProj", nil) or_return
	e.l_bytes = get_str(stv, "lBytes", nil) or_return
	e.writes = get_int(stv, "writes", 1000) or_return
	e.launches = get_int(stv, "launches", 100) or_return
	e.limit = get_int(stv, "limit", 9) or_return
	e.deadline = get_int(stv, "deadline", 200) or_return
	e.l_pin = get_pair(stv, "lPinRev", "lPinInst") or_return
	e.l_src = get_pair(stv, "lSrcRev", "lSrcInst") or_return
	e.l_fresh = get_bool(stv, "lFresh") or_return
	e.l_owner = get_bool(stv, "lOwner") or_return
	e.l_now = get_int(stv, "lNow", 200) or_return
	return e, nil
}

text_put :: proc(t: ^Text, s: []u8) {
	t.n = copy(t.b[:], s)
}

text_str :: proc(t: ^Text) -> string {
	return string(t.b[:t.n])
}

// SHA-256 of a domain byte, the real compiler digest and the model integer.
salt :: proc(base: [32]u8, kind: u8, n: i64) -> [32]u8 {
	b := base
	buf: [41]u8
	buf[0] = kind
	copy(buf[1:33], b[:])
	v := u64(n)
	for i in 0 ..< 8 {
		buf[33 + i] = u8(v >> uint(8 * i))
	}
	ctx: sha2.Context_256
	out: [32]u8
	sha2.init_256(&ctx)
	sha2.update(&ctx, buf[:])
	sha2.final(&ctx, out[:])
	return out
}

// The verdict only selects which real source text and consent the
// production admission is asked about.
source_for :: proc(adm: bool, why: string) -> (src: string, agent: bool) {
	if adm {
		return GOOD, true
	}
	switch why {
	case "invalid_plan":
		return BAD_PLAN, true
	case "unsupported":
		return ADVISORY, true
	case "denied":
		return GOOD, false
	}
	return BAD_JSON, true
}

admit :: proc(adm: bool, why: string) -> (d: runhost.Plan_Digests, code: string) {
	src, agent := source_for(adm, why)
	return runhost.plan_digests(transmute([]u8)src, agent, context.allocator)
}

refuse :: proc(s: ^State, why: string) {
	s.acc = false
	s.reason = why
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != "init" {
		return false
	}
	s^ = State {
		initialized = true,
		acc         = true,
		file_ok     = true,
		file        = {action.file_rev, action.file_inst},
		phase       = "none",
		recovery    = "none",
		limit       = action.limit,
		deadline    = action.deadline,
	}
	return true
}

// Pin equality through the production check. The pin binding carries the
// pinned revision and the pin file the pinned instance. The pair admitted
// from the frozen source carries the source integers.
pin_decision :: proc(s: ^State, d: runhost.Plan_Digests) -> (ok: bool, why: string) {
	if d != s.base {
		return false, "pin_mismatch"
	}
	info := runhost.Binding_Info {
		version = .Plan_1,
		kind    = .Ordinary,
	}
	info.header.identity.definition = salt(d.revision, KIND_REV, s.pin.rev)
	pin: Maybe([32]u8)
	if s.pin_has {
		pin = salt(d.instance, KIND_INST, s.pin.inst)
	}
	rev := salt(d.revision, KIND_REV, s.src.rev)
	inst := salt(d.instance, KIND_INST, s.src.inst)
	if MUTANT == "ignore_instance" {
		inst = salt(d.instance, KIND_INST, s.pin.inst)
	}
	if runhost.plan_pin_matches(info, pin, rev, inst) {
		return true, ""
	}
	if !s.pin_has {
		return false, "pin_missing"
	}
	return false, "pin_mismatch"
}

material_ok :: proc(s: ^State, d: runhost.Plan_Digests) -> bool {
	m := runhost.Plan_Material {
		source_digest = salt(d.revision, KIND_REV, s.src.rev),
		definition    = salt(d.revision, KIND_REV, s.pin.rev),
		revision      = salt(d.revision, KIND_REV, s.hyd.rev),
		instance      = salt(d.instance, KIND_INST, s.hyd.inst),
		has_pin       = s.pin_has,
		file_pin      = salt(d.instance, KIND_INST, s.pin.inst),
		session_pin   = salt(d.instance, KIND_INST, s.hyd.inst),
	}
	return runhost.plan_material_ok(m)
}

// One start through the production one-use gate. The label is read from the
// inputs only after the gate has refused.
start_gate :: proc(s: ^State, now: i64, fresh, owner_ok: bool) -> (granted: bool, why: string) {
	key: rs.Key
	right := runhost.Right {
		key               = key,
		dispatch_revision = 1,
		present           = true,
	}
	_, rem_ok := fr.remaining_ms(0, u64(now), u64(s.deadline))
	exhausted := s.launches >= s.limit
	obs := runhost.Start_Observation {
		live_key          = key,
		has_live          = true,
		dispatch_revision = 1,
		owner_ok          = owner_ok,
		has_authority     = fresh,
		clock_ok          = true,
		remaining_ok      = rem_ok && !exhausted,
	}
	if runhost.consume_start(&right, obs) {
		return true, ""
	}
	switch {
	case !fresh:
		return false, "stale_authority"
	case !owner_ok:
		return false, "stale_owner"
	case exhausted:
		return false, "budget"
	}
	return false, "deadline"
}

apply_step :: proc(s: ^State, action: Action) -> bool {
	if !s.initialized {
		return false
	}
	s.acc = false
	s.reason = ""
	switch action.op {
	case "create":
		if MUTANT == "early_write" {
			s.writes += CREATE_WRITES
		}
		if s.created {
			refuse(s, "exists")
			return true
		}
		if !s.file_ok {
			refuse(s, "io")
			return true
		}
		d, code := admit(action.adm, action.why)
		if len(code) != 0 {
			refuse(s, code)
			return true
		}
		s.base = d
		s.created, s.opened, s.pin_has = true, true, true
		s.src, s.pin, s.orig, s.hyd = s.file, s.file, s.file, s.file
		if MUTANT != "early_write" {
			s.writes += CREATE_WRITES
		}
		s.acc = true
	case "reopen":
		if !s.created {
			refuse(s, "no_store")
			return true
		}
		s.opened = false
		d, code := admit(action.adm, action.why)
		if len(code) != 0 {
			refuse(s, code)
			return true
		}
		if ok, why := pin_decision(s, d); !ok {
			refuse(s, why)
			return true
		}
		s.opened = true
		s.hyd = s.src
		s.acc = true
	case "replace":
		s.acc = true
		switch action.target {
		case "file":
			s.file_ok, s.file = true, Pair{action.rev, action.inst}
		case "absent":
			s.file_ok = false
		case:
			if !s.created {
				refuse(s, "no_store")
				return true
			}
			switch action.target {
			case "source":
				s.src = Pair{action.rev, action.inst}
			case "pin":
				s.pin_has, s.pin = true, Pair{action.rev, action.inst}
			case "nopin":
				s.pin_has = false
			case:
				refuse(s, "target")
			}
		}
	case "restore":
		s.acc = true
		if !s.created {
			refuse(s, "no_store")
			return true
		}
		switch action.target {
		case "file":
			s.file_ok, s.file = true, s.orig
		case "source":
			s.src = s.orig
		case "pin":
			s.pin_has, s.pin = true, s.orig
		case:
			refuse(s, "target")
		}
	case "reserve":
		if !s.created {
			refuse(s, "no_store")
			return true
		}
		if !s.opened {
			refuse(s, "not_opened")
			return true
		}
		if s.phase != "none" && s.phase != "confirmed" {
			refuse(s, "busy")
			return true
		}
		incoming := action.raw
		big: []u8
		if !action.proj_ok {
			big = make([]u8, fr.MAX_JOINED_BYTES + 1)
			incoming = string(big)
		}
		defer if big != nil {
			delete(big)
		}
		buf: [TEXT_MAX]u8
		n, code := runhost.plan_project(transmute([]u8)string(GOOD), true, incoming, buf[:], context.allocator)
		if MUTANT == "raw_input" && len(code) == 0 {
			n = copy(buf[:], action.raw)
		}
		if len(code) != 0 {
			refuse(s, code)
			return true
		}
		text_put(&s.resv_raw, transmute([]u8)action.raw)
		text_put(&s.resv_proj, buf[:n])
		s.phase, s.recovery = "reserved", "none"
		s.writes += 1
		s.acc = true
	case "dispatch":
		if !s.created {
			refuse(s, "no_store")
			return true
		}
		if s.phase != "reserved" {
			refuse(s, "not_reserved")
			return true
		}
		if !s.opened {
			refuse(s, "not_opened")
			return true
		}
		d, code := admit(true, "")
		if len(code) != 0 {
			refuse(s, code)
			return true
		}
		if ok, why := pin_decision(s, d); !ok {
			refuse(s, why)
			return true
		}
		if !material_ok(s, d) {
			refuse(s, "pin_mismatch")
			return true
		}
		if granted, why := start_gate(s, action.now, action.fresh, action.owner_ok); !granted {
			refuse(s, why)
			return true
		}
		s.launches += 1
		confirmed := action.outcome == "confirmed"
		s.writes += 2 if confirmed else 1
		s.phase = "confirmed" if confirmed else "dispatched"
		s.recovery = "none"
		s.l_bytes = s.resv_proj
		s.l_pin, s.l_src = s.pin, s.src
		s.l_fresh, s.l_owner, s.l_now = action.fresh, action.owner_ok, action.now
		s.acc = true
	case "recover":
		if !s.created {
			refuse(s, "no_store")
			return true
		}
		s.opened = false
		switch s.phase {
		case "confirmed":
			s.recovery = "replayed"
			if MUTANT == "reissue" {
				if granted, _ := start_gate(s, 50, true, true); granted {
					s.launches += 1
					s.writes += 1
				}
			}
		case "dispatched", "uncertain":
			s.phase, s.recovery = "uncertain", "uncertain"
		case "reserved":
			s.recovery = "reserved"
		case:
			s.recovery = "none"
		}
		s.acc = true
	case:
		return false
	}
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "acc", e.acc, s.acc)
	ok = q.check_field(diffs, "reason", e.reason, s.reason) && ok
	ok = q.check_field(diffs, "created", e.created, s.created) && ok
	ok = q.check_field(diffs, "opened", e.opened, s.opened) && ok
	ok = q.check_field(diffs, "fileOk", e.file_ok, s.file_ok) && ok
	ok = q.check_field(diffs, "fileRev", e.file.rev, s.file.rev) && ok
	ok = q.check_field(diffs, "fileInst", e.file.inst, s.file.inst) && ok
	ok = q.check_field(diffs, "srcRev", e.src.rev, s.src.rev) && ok
	ok = q.check_field(diffs, "srcInst", e.src.inst, s.src.inst) && ok
	ok = q.check_field(diffs, "pinHas", e.pin_has, s.pin_has) && ok
	ok = q.check_field(diffs, "pinRev", e.pin.rev, s.pin.rev) && ok
	ok = q.check_field(diffs, "pinInst", e.pin.inst, s.pin.inst) && ok
	ok = q.check_field(diffs, "oRev", e.orig.rev, s.orig.rev) && ok
	ok = q.check_field(diffs, "oInst", e.orig.inst, s.orig.inst) && ok
	ok = q.check_field(diffs, "phase", e.phase, s.phase) && ok
	ok = q.check_field(diffs, "resvRaw", e.resv_raw, text_str(&s.resv_raw)) && ok
	ok = q.check_field(diffs, "resvProj", e.resv_proj, text_str(&s.resv_proj)) && ok
	ok = q.check_field(diffs, "writes", e.writes, s.writes) && ok
	ok = q.check_field(diffs, "launches", e.launches, s.launches) && ok
	ok = q.check_field(diffs, "limit", e.limit, s.limit) && ok
	ok = q.check_field(diffs, "deadline", e.deadline, s.deadline) && ok
	ok = q.check_field(diffs, "recovery", e.recovery, s.recovery) && ok
	ok = q.check_field(diffs, "lBytes", e.l_bytes, text_str(&s.l_bytes)) && ok
	ok = q.check_field(diffs, "lPinRev", e.l_pin.rev, s.l_pin.rev) && ok
	ok = q.check_field(diffs, "lPinInst", e.l_pin.inst, s.l_pin.inst) && ok
	ok = q.check_field(diffs, "lSrcRev", e.l_src.rev, s.l_src.rev) && ok
	ok = q.check_field(diffs, "lSrcInst", e.l_src.inst, s.l_src.inst) && ok
	ok = q.check_field(diffs, "lFresh", e.l_fresh, s.l_fresh) && ok
	ok = q.check_field(diffs, "lOwner", e.l_owner, s.l_owner) && ok
	ok = q.check_field(diffs, "lNow", e.l_now, s.l_now) && ok
	return ok
}

action_name :: proc(action: Action) -> string {
	return action.op
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "durable-plan",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
