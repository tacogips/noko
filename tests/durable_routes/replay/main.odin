package main

// ITF replay runner for tests/durable_routes/Grants.qnt. Each row is decoded
// once into its inputs (default, rows, sealed and fresh grant tokens, the
// dispatch revision) and once into the expected observables. The decisions run
// through production code. Selection uses ms.propose_profile and ms.choose.
// The grant check uses the real launch fingerprint, the sealed manifest and
// profile_manifest_authorizes. A start is permitted only by the real one-use
// runhost.consume_start. The runner never copies an expected decision into its
// state. Malformed rows, unknown operations, missing or surplus fields and
// tokens outside the alphabet are decode faults. A start that production
// refuses is an action fault.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import ms "../../../odin/modelswitch"
import runhost "../../../odin/runhost"
import rs "../../../odin/runstate"

STATE_VARS := [?]string{"st", "op"}
ST_FIELDS := [?]string{"dflt", "rows", "sealed", "fresh", "budget", "rights", "starts", "probe", "last"}
ROW_FIELDS := [?]string{"anchor", "target"}
LAST_FIELDS := [?]string{"slot", "d", "sealed", "fresh"}

SLOTS :: 3
MAX_ROWS :: 4
LIMIT :: 3

Token :: struct {
	name:  string,
	id:    ms.Profile_ID,
	model: string,
}

// The model alphabet mapped to real profile IDs and valid explicit models.
TOKENS := [?]Token {
	{"pi-rpc:m1", .Pi_Rpc, "openai/model-one"},
	{"pi-rpc:m2", .Pi_Rpc, "openai/model-two"},
	{"cursor-acp:m1", .Cursor_Acp, "model-one"},
	{"cursor-acp:m2", .Cursor_Acp, "model-two"},
	{"kiro-acp:m1", .Kiro_Acp, "model-one"},
	{"kiro-acp:m2", .Kiro_Acp, "model-two"},
	{"opencode-acp:m1", .OpenCode_Acp, "model-one"},
	{"opencode-acp:m2", .OpenCode_Acp, "model-two"},
	{"muse-acp:m1", .Muse_Acp, "model-one"},
	{"muse-acp:m2", .Muse_Acp, "model-two"},
}

Op :: enum {
	Init,
	Admit,
	Switch,
	Drift,
	Heal,
	Start,
	Restart,
	Refuse,
	Check,
}

Row :: struct {
	anchor, target: int,
}

// One decoded row. As an Action it is the input, as Expected the observables.
Frame :: struct {
	op:                      Op,
	dflt:                    int,
	rows:                    [MAX_ROWS]Row,
	n:                       int,
	sealed, fresh:           [SLOTS]int,
	budget, rights, starts:  int,
	probe:                   int,
	slot, d:                 int,
	last_sealed, last_fresh: int,
}

Action :: Frame
Expected :: Frame

State :: struct {
	initialized:             bool,
	cat:                     ms.Catalog,
	hist:                    ms.History,
	man:                     runhost.Profile_Manifest,
	sealed:                  [SLOTS]int,
	right:                   runhost.Right,
	budget, starts:          int,
	slot, d:                 int,
	last_sealed, last_fresh: int,
	reopen:                  bool,
}

KEY :: rs.Key{identity = rs.Identity{run_id = 1}}
DISPATCH_REVISION :: 1

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(v: q.Value, lo, hi: int, detail: string) -> (out: int, err: q.Decode_Error) {
	x := q.expect_int(v, int) or_return
	if x < lo || x > hi {
		return 0, fault(detail)
	}
	return x, nil
}

token_of :: proc(v: q.Value, allow_none: bool) -> (idx: int, err: q.Decode_Error) {
	name := q.expect_string(v) or_return
	if allow_none && len(name) == 0 {
		return -1, nil
	}
	for t, i in TOKENS {
		if t.name == name {
			return i, nil
		}
	}
	return 0, fault("token outside the model alphabet")
}

token_list :: proc(v: q.Value, out: ^[SLOTS]int) -> q.Decode_Error {
	list := q.expect_list(v) or_return
	if len(list) != SLOTS {
		return fault("grant list needs three slots")
	}
	for item, i in list {
		out[i] = token_of(item, false) or_return
	}
	return nil
}

decode_frame :: proc(row: q.Record, _: mem.Allocator) -> (f: Frame, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	name := q.expect_string(q.field_value(row, "op")) or_return
	switch name {
	case "init": f.op = .Init
	case "admit": f.op = .Admit
	case "switch": f.op = .Switch
	case "drift": f.op = .Drift
	case "heal": f.op = .Heal
	case "start": f.op = .Start
	case "restart": f.op = .Restart
	case "refuse": f.op = .Refuse
	case "check": f.op = .Check
	case: return f, fault("unknown op")
	}
	st := q.expect_record(q.field_value(row, "st")) or_return
	q.require_exact_fields(st, ST_FIELDS[:]) or_return
	f.dflt = ranged(q.field_value(st, "dflt"), 0, SLOTS - 1, "dflt outside the model alphabet") or_return
	rows := q.expect_list(q.field_value(st, "rows")) or_return
	if len(rows) > MAX_ROWS {
		return f, fault("too many rows")
	}
	for item, i in rows {
		rec := q.expect_record(item) or_return
		q.require_exact_fields(rec, ROW_FIELDS[:]) or_return
		f.rows[i].anchor = ranged(q.field_value(rec, "anchor"), 0, 9, "anchor outside the model alphabet") or_return
		f.rows[i].target = ranged(q.field_value(rec, "target"), 0, SLOTS - 1, "target outside the model alphabet") or_return
	}
	f.n = len(rows)
	token_list(q.field_value(st, "sealed"), &f.sealed) or_return
	token_list(q.field_value(st, "fresh"), &f.fresh) or_return
	f.budget = ranged(q.field_value(st, "budget"), 0, LIMIT, "budget outside the model alphabet") or_return
	f.rights = ranged(q.field_value(st, "rights"), 0, 1, "rights outside the model alphabet") or_return
	f.starts = ranged(q.field_value(st, "starts"), 0, LIMIT, "starts outside the model alphabet") or_return
	f.probe = ranged(q.field_value(st, "probe"), 0, 9, "probe outside the model alphabet") or_return
	last := q.expect_record(q.field_value(st, "last")) or_return
	q.require_exact_fields(last, LAST_FIELDS[:]) or_return
	f.slot = ranged(q.field_value(last, "slot"), -1, SLOTS - 1, "slot outside the model alphabet") or_return
	f.d = ranged(q.field_value(last, "d"), 0, 9, "d outside the model alphabet") or_return
	f.last_sealed = token_of(q.field_value(last, "sealed"), true) or_return
	f.last_fresh = token_of(q.field_value(last, "fresh"), true) or_return
	return
}

// Fixed synthetic launch fields. Only the route and the model vary.
grant_of :: proc(idx: int) -> runhost.Profile_Grant {
	t := TOKENS[idx]
	digest: [32]u8
	for i in 0 ..< len(digest) {
		digest[i] = 7
	}
	return runhost.Profile_Grant {
		id           = t.id,
		executable   = "/synthetic/launcher",
		exe_digest   = digest,
		working_dir  = "/synthetic/work",
		private_root = "/synthetic/root",
		model        = t.model,
	}
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != .Init || a.n != 0 || a.budget != LIMIT || a.rights != 0 || a.starts != 0 || a.slot != -1 {
		return false
	}
	ids: [SLOTS]ms.Profile_ID
	fps: [SLOTS][32]u8
	models: [SLOTS]string
	for i in 0 ..< SLOTS {
		ids[i] = TOKENS[a.sealed[i]].id
		fp, ok := runhost.profile_fingerprint(grant_of(a.sealed[i]))
		if !ok {
			return false
		}
		fps[i] = fp
		models[i] = TOKENS[a.sealed[i]].model
	}
	cat, cok := ms.catalog_make(ids[:], ids[a.dflt])
	if !cok {
		return false
	}
	for i in 0 ..< SLOTS {
		if cat.ids[i] != ids[i] { // the model catalog is already in canonical order
			return false
		}
	}
	hist, hok := ms.profile_history(cat)
	man, mok := runhost.profile_manifest_make_models(cat, fps[:], models[:])
	if !hok || !mok {
		return false
	}
	s^ = State {
		initialized = true,
		cat = cat,
		hist = hist,
		man = man,
		sealed = a.sealed,
		budget = LIMIT,
		slot = -1,
		last_sealed = -1,
		last_fresh = -1,
	}
	s.reopen = reopen_ok(s, a.fresh)
	return true
}

// Production whole-set reopen authority for the freshly validated grants.
reopen_ok :: proc(s: ^State, fresh: [SLOTS]int) -> bool {
	list: [SLOTS]runhost.Profile_Grant
	for i in 0 ..< SLOTS {
		list[i] = grant_of(fresh[i])
	}
	return runhost.profile_manifest_authorizes(&s.man, s.cat.default, list[:])
}

step_mask :: proc() -> ms.Mask {
	m: ms.Mask
	ms.mask_set(&m, 0)
	return m
}

// The grant decision of exactly one slot: same fingerprint, route and model as sealed.
slot_grant_ok :: proc(s: ^State, slot, fresh: int) -> bool {
	g := grant_of(fresh)
	fp, ok := runhost.profile_fingerprint(g)
	sealed_model, mok := runhost.profile_manifest_model(&s.man, slot)
	return ok && mok && g.id == s.cat.ids[slot] && g.model == sealed_model && fp == s.man.fps[slot]
}

start_obs :: proc(s: ^State, slot, fresh: int) -> runhost.Start_Observation {
	return runhost.Start_Observation {
		live_key          = KEY,
		has_live          = true,
		dispatch_revision = DISPATCH_REVISION,
		owner_ok          = true,
		has_authority     = slot_grant_ok(s, slot, fresh),
		clock_ok          = true,
		remaining_ok      = s.budget > 0,
	}
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	if !s.initialized || a.op == .Init {
		return false
	}
	switch a.op {
	case .Init:
		return false
	case .Admit:
		if s.right.present {
			return false
		}
		s.right = runhost.Right{key = KEY, dispatch_revision = DISPATCH_REVISION, present = true}
	case .Switch:
		if a.n != int(s.hist.count) + 1 {
			return false
		}
		last := a.rows[a.n - 1]
		next, res := ms.propose_profile(
			s.hist, s.cat, s.hist.count, step_mask(), ms.Target(last.target), u64(last.anchor), {}, step_mask(), false,
		)
		if res.outcome != .Appended {
			return false
		}
		s.hist = next
	case .Drift, .Heal, .Check:
	case .Refuse:
		// Production must refuse this start and keep the right and the budget.
		slot := int(ms.choose(s.hist, 0, u64(a.probe)))
		if slot >= SLOTS {
			return false
		}
		trial := s.right
		if runhost.consume_start(&trial, start_obs(s, slot, a.fresh[slot])) {
			return false
		}
	case .Start:
		slot := int(ms.choose(s.hist, 0, u64(a.d)))
		if slot >= SLOTS {
			return false
		}
		if !runhost.consume_start(&s.right, start_obs(s, slot, a.fresh[slot])) {
			return false
		}
		s.right = {}
		s.budget -= 1
		s.starts += 1
		s.slot, s.d = slot, a.d
		s.last_sealed, s.last_fresh = s.sealed[slot], a.fresh[slot]
	case .Restart:
		s.right = {} // volatile authority never survives a restart
	}
	s.reopen = reopen_ok(s, a.fresh)
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "budget", e.budget, s.budget)
	rights := 1 if s.right.present && !s.right.spent else 0
	ok = q.check_field(diffs, "rights", e.rights, rights) && ok
	ok = q.check_field(diffs, "starts", e.starts, s.starts) && ok
	ok = q.check_field(diffs, "last.slot", e.slot, s.slot) && ok
	ok = q.check_field(diffs, "last.d", e.d, s.d if s.slot >= 0 else 0) && ok
	ok = q.check_field(diffs, "last.sealed", e.last_sealed, s.last_sealed) && ok
	ok = q.check_field(diffs, "last.fresh", e.last_fresh, s.last_fresh) && ok
	dflt := -1
	for i in 0 ..< SLOTS {
		if s.cat.ids[i] == s.cat.default {
			dflt = i
		}
		ok = q.check_field(diffs, "sealed", e.sealed[i], s.sealed[i]) && ok
	}
	ok = q.check_field(diffs, "dflt", e.dflt, dflt) && ok
	ok = q.check_field(diffs, "rows", e.n, int(s.hist.count)) && ok
	if e.n == int(s.hist.count) {
		for i in 0 ..< e.n {
			ok = q.check_field(diffs, "rows.anchor", e.rows[i].anchor, int(s.hist.rows[i].anchor_revision)) && ok
			ok = q.check_field(diffs, "rows.target", e.rows[i].target, int(s.hist.rows[i].target)) && ok
		}
	}
	// Production matches grants to sealed routes by route ID, so the whole set is
	// authorized exactly when the fresh tokens are a permutation of the sealed ones.
	whole := true
	for i in 0 ..< SLOTS {
		sc, fc := 0, 0
		for j in 0 ..< SLOTS {
			if e.sealed[j] == e.sealed[i] {
				sc += 1
			}
			if e.fresh[j] == e.sealed[i] {
				fc += 1
			}
		}
		whole = whole && sc == fc
	}
	ok = q.check_field(diffs, "reopen", whole, s.reopen) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.op == .Start ? "start" : "step"
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "durable-grants",
		decode_action   = decode_frame,
		decode_expected = decode_frame,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
