package main

// ITF replay consumer for odin/runhost/catalog_durable.qnt. Each trace row is
// decoded once into inputs (`inp`) and once into expected observables. The
// consumer runs the inputs through the production decisions in odin/runhost
// and compares what it observes after each step:
//
//   key equality and order   runhost.catalog_coord_valid with catalog_snapshot_encode
//                            and catalog_snapshot_decode over real 16 byte
//                            authorities and IDs
//   committed tuple          runhost.catalog_policy_digest and build_binding_catalog
//                            over real 32 byte digests derived from the model integers
//   reopen and issue check   runhost.catalog_binding_policy_ok over the private file
//                            coordinates against the journal binding
//   launch right             runhost.consume_start with a Start_Observation
//
// The model integers name an authority, a sequence and a pair of digests.
// The consumer derives each digest as SHA-256 of a domain byte and the
// integer, so revision and instance vary independently and every comparison
// runs on real values. Expected observables are never copied into the
// consumer state.
//
// Targeted mutants are compiled in with -define:CATALOG_MUTANT=NAME:
//   stale_head          select accepts an older sequence than the live head
//   ignore_authority    file verification takes the authority from the journal
//   ignore_sequence     file verification takes the sequence from the journal
//   ignore_instance     file verification takes the instance from the journal
//   issue_before_release issue does not require the catalog to be released
//   follow_latest       issue records the live head instead of the committed tuple
//   read_on_resume      reopen reads and opens the catalog
//   stage_after_release stage writes files after the catalog was released
//
// Not covered here, owned by native and process tests: lock, SQLite and
// filesystem behavior, the adapter in cmd/noko, allocation failure and the
// launcher. The select, release and publish ordering is the consumer's own
// transcription of the host contract in runhost/catalog_host.odin, because
// the host entries need real roots.

import "core:crypto/sha2"
import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import rs "../../../odin/runstate"
import runhost "../../../odin/runhost"

MUTANT :: #config(CATALOG_MUTANT, "")

STAGE_WRITES :: 4
CATALOG_ID :: "flow"
KIND_REV :: u8(1)
KIND_INST :: u8(2)
MAGIC_ORDINARY :: 1
MAGIC_MODEL :: 2
MAGIC_PROFILE :: 3
RUN_ID :: 7
BINDING_LIMIT :: 10
BINDING_START_MS :: 100
BINDING_DEADLINE_MS :: 1000
BOOT_BYTE :: u8(1)
FINGERPRINT_BYTE :: u8(5)
MODEL_MAX :: 200

STATE_VARS := [?]string{"inp", "st", "prev", "acc", "reason", "hist"}
INP_FIELDS := [?]string{"op", "a", "seq", "rev", "inst", "target", "adm", "rights", "fresh", "ownerOk", "outcome"}
ST_FIELDS := [?]string {
	"auth", "hSeq", "hRev", "hInst", "live", "rival", "writer", "pin", "open", "phase",
	"sAuth", "sSeq", "sRev", "sInst", "fOk", "fAuth", "fSeq", "fRev", "fInst", "fMagic",
	"jHas", "jAuth", "jSeq", "jRev", "jInst", "jMagic", "relCalls", "relBad", "opened",
	"reads", "opens", "writes", "starts", "limit", "iHas", "iAuth", "iSeq", "iRev", "iInst",
	"lHeld",
}
OPS := [?]string {
	"init", "select", "race", "stage", "publish", "lose_reply", "release", "crash",
	"update", "delete", "tamper", "reopen", "issue",
}
TARGETS := [?]string{"", "on", "off", "authority", "auth", "seq", "rev", "inst", "magic", "restore"}
OUTCOMES := [?]string{"ok", "pre", "fail"}

Tup :: struct {
	auth, seq, rev, inst, magic: i64,
}

Action :: struct {
	op, target, outcome:                string,
	a, seq, rev, inst:                  i64,
	adm, rights, fresh, owner_ok:       bool,
	limit:                              i64, // init only
	head:                               Tup, // init only
}

Expected :: struct {
	acc:                                   bool,
	reason:                                string,
	head:                                  Tup,
	live, rival, writer, pin, open:        bool,
	phase:                                 string,
	sel, file, jrn, iss:                   Tup,
	f_ok, j_has, rel_bad, opened, i_has:   bool,
	l_held:                                bool,
	rel_calls, reads, opens, writes:       i64,
	starts, limit:                         i64,
}

State :: struct {
	initialized:                        bool,
	acc:                                bool,
	reason:                             string,
	head:                               Tup,
	live, rival, writer, pin, open:     bool,
	phase:                              string,
	sel, file, jrn, iss:                Tup,
	f_ok, j_has, rel_bad, opened:       bool,
	i_has, l_held:                      bool,
	rel_calls, reads, opens, writes:    i64,
	starts, limit:                      i64,
	// Real binding material for the committed tuple.
	hdr:                                rs.Header,
	boot:                               [16]u8,
	fp:                                 [32]u8,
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

get_int :: proc(r: q.Record, name: string) -> (i64, q.Decode_Error) {
	x, e := q.expect_int(q.field_value(r, name), i64)
	if e != nil {
		return 0, q.in_field(e, name)
	}
	if x < 0 || x > MODEL_MAX {
		return 0, q.in_field(fault("outside the model alphabet"), name)
	}
	return x, nil
}

get_str :: proc(r: q.Record, name: string, allowed: []string) -> (string, q.Decode_Error) {
	v, e := q.expect_string(q.field_value(r, name))
	if e != nil {
		return "", q.in_field(e, name)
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

get_tuple :: proc(r: q.Record, auth, seq, rev, inst, magic: string) -> (t: Tup, err: q.Decode_Error) {
	if len(auth) > 0 {
		t.auth = get_int(r, auth) or_return
	}
	if len(seq) > 0 {
		t.seq = get_int(r, seq) or_return
	}
	if len(rev) > 0 {
		t.rev = get_int(r, rev) or_return
	}
	if len(inst) > 0 {
		t.inst = get_int(r, inst) or_return
	}
	if len(magic) > 0 {
		t.magic = get_int(r, magic) or_return
	}
	return t, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	act.op = get_str(inp, "op", OPS[:]) or_return
	act.a = get_int(inp, "a") or_return
	act.seq = get_int(inp, "seq") or_return
	act.rev = get_int(inp, "rev") or_return
	act.inst = get_int(inp, "inst") or_return
	act.target = get_str(inp, "target", TARGETS[:]) or_return
	act.adm = get_bool(inp, "adm") or_return
	act.rights = get_bool(inp, "rights") or_return
	act.fresh = get_bool(inp, "fresh") or_return
	act.owner_ok = get_bool(inp, "ownerOk") or_return
	act.outcome = get_str(inp, "outcome", OUTCOMES[:]) or_return
	if act.op == "init" {
		stv := q.expect_record(q.field_value(row, "st")) or_return
		act.limit = get_int(stv, "limit") or_return
		act.head = get_tuple(stv, "auth", "hSeq", "hRev", "hInst", "") or_return
		if act.limit < 1 || act.head.auth < 1 || act.head.seq < 1 {
			return {}, fault("init needs a positive limit, authority and sequence")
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
	e.head = get_tuple(stv, "auth", "hSeq", "hRev", "hInst", "") or_return
	e.live = get_bool(stv, "live") or_return
	e.rival = get_bool(stv, "rival") or_return
	e.writer = get_bool(stv, "writer") or_return
	e.pin = get_bool(stv, "pin") or_return
	e.open = get_bool(stv, "open") or_return
	e.phase = get_str(stv, "phase", nil) or_return
	e.sel = get_tuple(stv, "sAuth", "sSeq", "sRev", "sInst", "") or_return
	e.f_ok = get_bool(stv, "fOk") or_return
	e.file = get_tuple(stv, "fAuth", "fSeq", "fRev", "fInst", "fMagic") or_return
	e.j_has = get_bool(stv, "jHas") or_return
	e.jrn = get_tuple(stv, "jAuth", "jSeq", "jRev", "jInst", "jMagic") or_return
	e.rel_calls = get_int(stv, "relCalls") or_return
	e.rel_bad = get_bool(stv, "relBad") or_return
	e.opened = get_bool(stv, "opened") or_return
	e.reads = get_int(stv, "reads") or_return
	e.opens = get_int(stv, "opens") or_return
	e.writes = get_int(stv, "writes") or_return
	e.starts = get_int(stv, "starts") or_return
	e.limit = get_int(stv, "limit") or_return
	e.i_has = get_bool(stv, "iHas") or_return
	e.iss = get_tuple(stv, "iAuth", "iSeq", "iRev", "iInst", "") or_return
	e.l_held = get_bool(stv, "lHeld") or_return
	return e, nil
}

// SHA-256 of a domain byte and the model integer.
salt :: proc(kind: u8, n: i64) -> [32]u8 {
	buf: [9]u8
	buf[0] = kind
	v := u64(n)
	for i in 0 ..< 8 {
		buf[1 + i] = u8(v >> uint(8 * i))
	}
	ctx: sha2.Context_256
	out: [32]u8
	sha2.init_256(&ctx)
	sha2.update(&ctx, buf[:])
	sha2.final(&ctx, out[:])
	return out
}

make_coord :: proc(auth, seq: i64) -> runhost.Catalog_Coord {
	c := runhost.Catalog_Coord {
		id       = CATALOG_ID,
		sequence = seq,
	}
	for i in 0 ..< 16 {
		c.authority[i] = u8(auth)
	}
	return c
}

kind_of :: proc(magic: i64) -> (runhost.Binding_Kind, bool) {
	switch magic {
	case MAGIC_ORDINARY: return .Ordinary, true
	case MAGIC_MODEL: return .Model, true
	case MAGIC_PROFILE: return .Profile, true
	}
	return .Invalid, false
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
		head        = action.head,
		live        = true,
		phase       = "none",
		limit       = action.limit,
	}
	for i in 0 ..< len(s.boot) {
		s.boot[i] = BOOT_BYTE
	}
	for i in 0 ..< len(s.fp) {
		s.fp[i] = FINGERPRINT_BYTE
	}
	// The ID grammar the model's keys rely on, through the production check.
	if !runhost.catalog_id_valid(CATALOG_ID) || runhost.catalog_id_valid("") || runhost.catalog_id_valid("a..b") ||
	   runhost.catalog_id_valid(".flow") || runhost.catalog_id_valid("fl ow") {
		return false
	}
	return true
}

// Exact key comparison through the production codec. Order is the decoded
// sequence, equality of authority the decoded authority.
compare_keys :: proc(token, head: runhost.Catalog_Coord) -> (same_authority: bool, order: int, ok: bool) {
	tb, hb: [runhost.CATALOG_SNAPSHOT_MAX]u8
	tn, tok := runhost.catalog_snapshot_encode(token, &tb)
	hn, hok := runhost.catalog_snapshot_encode(head, &hb)
	if !tok || !hok {
		return false, 0, false
	}
	tc, tdok := runhost.catalog_snapshot_decode(tb[:tn])
	hc, hdok := runhost.catalog_snapshot_decode(hb[:hn])
	if !tdok || !hdok {
		return false, 0, false
	}
	switch {
	case tc.sequence < hc.sequence: order = -1
	case tc.sequence > hc.sequence: order = 1
	}
	return tc.authority == hc.authority, order, true
}

// Builds the journal binding for the staged tuple. Real digests, real policy.
commit_material :: proc(s: ^State) -> bool {
	kind, kok := kind_of(s.file.magic)
	if !kok {
		return false
	}
	rev := salt(KIND_REV, s.file.rev)
	inst := salt(KIND_INST, s.file.inst)
	h := rs.Header {
		identity    = {run_id = RUN_ID, definition = rev},
		limit       = BINDING_LIMIT,
		start_ms    = BINDING_START_MS,
		deadline_ms = BINDING_DEADLINE_MS,
	}
	base := runhost.policy_digest(s.fp, s.boot, h.limit, h.start_ms, h.deadline_ms, h.stall_ms)
	policy, pok := runhost.catalog_policy_digest(kind, make_coord(s.file.auth, s.file.seq), rev, inst, base)
	if !pok {
		return false
	}
	h.identity.policy = policy
	// The journal bytes classify as the staged kind through both public
	// classifiers and decode through the receipt envelope to the same identity.
	bytes, bok := runhost.build_binding_catalog(kind, h, s.boot, s.fp)
	if !bok || runhost.catalog_binding_kind(bytes[:]) != kind || runhost.binding_kind_any(bytes[:]) != kind {
		return false
	}
	dh, dboot, dfp, dok := runhost.decode_binding_catalog(bytes[:])
	if !dok || dh.identity.definition != rev || dh.identity.policy != policy || dboot != s.boot || dfp != s.fp {
		return false
	}
	s.hdr = h
	return true
}

commit :: proc(s: ^State, phase: string) -> bool {
	if !commit_material(s) {
		return false
	}
	s.phase = phase
	s.writes += 1
	s.j_has = true
	s.jrn = s.file
	s.opened = phase == "committed"
	s.acc = true
	return true
}

// Verifies the private files against the journal binding with the production
// policy check. The private bytes are rebuilt from the file coordinates only.
files_match :: proc(s: ^State) -> bool {
	if !s.f_ok || !s.j_has {
		return false
	}
	kind, kok := kind_of(s.file.magic)
	if !kok {
		return false
	}
	f := s.file
	if MUTANT == "ignore_authority" {
		f.auth = s.jrn.auth
	}
	if MUTANT == "ignore_sequence" {
		f.seq = s.jrn.seq
	}
	if MUTANT == "ignore_instance" {
		f.inst = s.jrn.inst
	}
	snap: [runhost.CATALOG_SNAPSHOT_MAX]u8
	n, sok := runhost.catalog_snapshot_encode(make_coord(f.auth, f.seq), &snap)
	if !sok {
		return false
	}
	bytes, bok := runhost.build_binding_catalog(kind, s.hdr, s.boot, s.fp)
	if !bok {
		return false
	}
	return runhost.catalog_binding_policy_ok(bytes[:], snap[:n], salt(KIND_REV, f.rev), salt(KIND_INST, f.inst))
}

held :: proc(s: ^State) -> bool {
	return s.writer || s.pin || s.open
}

// Writer, shared pin and open handle all still owned. Stage and commit need
// every one of them, so a release, failed or not, ends the selection.
owns :: proc(s: ^State) -> bool {
	return s.writer && s.pin && s.open
}

// One launch through the production one-use gate.
start_gate :: proc(s: ^State, fresh, owner_ok: bool) -> bool {
	key: rs.Key
	right := runhost.Right {
		key               = key,
		dispatch_revision = 1,
		present           = true,
	}
	obs := runhost.Start_Observation {
		live_key          = key,
		has_live          = true,
		dispatch_revision = 1,
		owner_ok          = owner_ok,
		has_authority     = fresh,
		clock_ok          = true,
		remaining_ok      = s.starts < s.limit,
	}
	return runhost.consume_start(&right, obs)
}

apply_step :: proc(s: ^State, action: Action) -> bool {
	if !s.initialized {
		return false
	}
	s.acc = false
	s.reason = ""
	switch action.op {
	case "select":
		if s.phase != "none" {
			refuse(s, "exists")
			return true
		}
		if !action.rights {
			refuse(s, "unauthorized")
			return true
		}
		if s.rival {
			refuse(s, "busy")
			return true
		}
		if !s.live {
			refuse(s, "missing")
			return true
		}
		token := make_coord(action.a, action.seq)
		if !runhost.catalog_coord_valid(token) {
			return false
		}
		same, order, ok := compare_keys(token, make_coord(s.head.auth, s.head.seq))
		if !ok {
			return false
		}
		if !same {
			refuse(s, "missing")
			return true
		}
		if order < 0 && MUTANT != "stale_head" {
			refuse(s, "conflict")
			return true
		}
		if order > 0 {
			refuse(s, "missing")
			return true
		}
		s.writer, s.pin, s.open = true, true, true
		s.phase = "selected"
		s.sel = {s.head.auth, s.head.seq, s.head.rev, s.head.inst, 0}
		s.reads += 1
		s.opens += 1
		s.acc = true
	case "race":
		switch action.target {
		case "on":
			if s.writer {
				refuse(s, "busy")
				return true
			}
			s.rival = true
		case "off":
			s.rival = false
		case:
			refuse(s, "target")
			return true
		}
		s.acc = true
	case "stage":
		if s.phase != "selected" {
			refuse(s, "order")
			return true
		}
		if !owns(s) && MUTANT != "stage_after_release" {
			refuse(s, "no_catalog")
			return true
		}
		if !action.adm {
			s.phase = "refused"
			refuse(s, "denied")
			return true
		}
		s.phase = "staged"
		s.writes += STAGE_WRITES
		s.f_ok = true
		s.file = {s.sel.auth, s.sel.seq, s.sel.rev, s.sel.inst, MAGIC_ORDINARY}
		s.acc = true
	case "publish", "lose_reply":
		if s.phase != "staged" {
			refuse(s, "order")
			return true
		}
		if !owns(s) {
			refuse(s, "no_catalog")
			return true
		}
		if !action.owner_ok {
			s.phase = "refused"
			refuse(s, "stale_owner")
			return true
		}
		if !s.live || s.head.auth != s.sel.auth || s.head.seq != s.sel.seq {
			s.phase = "refused"
			refuse(s, "conflict")
			return true
		}
		if action.op == "publish" && action.outcome == "pre" {
			s.phase = "refused"
			refuse(s, "io")
			return true
		}
		if !commit(s, "committed" if action.op == "publish" else "unknown") {
			return false
		}
	case "release":
		if !held(s) {
			refuse(s, "no_catalog")
			return true
		}
		s.writer, s.pin, s.open = false, false, false
		s.rel_calls += 1
		if action.outcome == "fail" {
			s.rel_bad = true
			s.opened = false
			refuse(s, "release_failed")
			return true
		}
		s.acc = true
	case "crash":
		s.writer, s.pin, s.open, s.rival, s.opened = false, false, false, false, false
		if s.phase != "none" {
			s.phase = "crashed"
		}
		s.acc = true
	case "update":
		if s.writer || s.rival {
			refuse(s, "busy")
			return true
		}
		if action.target == "authority" {
			s.head = {action.a, action.seq, action.rev, action.inst, 0}
			s.live = true
		} else if !s.live {
			refuse(s, "missing")
			return true
		} else {
			s.head.seq += 1
			s.head.rev, s.head.inst = action.rev, action.inst
		}
		s.acc = true
	case "delete":
		if s.writer || s.rival {
			refuse(s, "busy")
			return true
		}
		if !s.live {
			refuse(s, "missing")
			return true
		}
		s.live = false
		s.acc = true
	case "tamper":
		if !s.j_has {
			refuse(s, "no_run")
			return true
		}
		switch action.target {
		case "auth": s.file.auth = action.a
		case "seq": s.file.seq = action.seq
		case "rev": s.file.rev = action.rev
		case "inst": s.file.inst = action.inst
		case "magic": s.file.magic = action.a
		case "restore":
			s.f_ok = true
			s.file = s.jrn
		case:
			refuse(s, "target")
			return true
		}
		s.acc = true
	case "reopen":
		if !s.j_has {
			refuse(s, "no_run")
			return true
		}
		if held(s) {
			refuse(s, "catalog_held")
			return true
		}
		if MUTANT == "read_on_resume" {
			s.reads += 1
			s.opens += 1
		}
		if !action.adm {
			s.opened = false
			refuse(s, "denied")
			return true
		}
		if !files_match(s) {
			s.opened = false
			refuse(s, "pin_mismatch")
			return true
		}
		s.opened = true
		s.rel_bad = false
		if s.phase == "unknown" {
			s.phase = "committed"
		}
		s.acc = true
	case "issue":
		if !s.j_has {
			refuse(s, "no_run")
			return true
		}
		if s.rel_bad {
			refuse(s, "release_failed")
			return true
		}
		if held(s) && MUTANT != "issue_before_release" {
			refuse(s, "catalog_held")
			return true
		}
		if !s.opened {
			refuse(s, "not_opened")
			return true
		}
		if !files_match(s) {
			refuse(s, "pin_mismatch")
			return true
		}
		if !start_gate(s, action.fresh, action.owner_ok) {
			switch {
			case !action.fresh: refuse(s, "stale_authority")
			case !action.owner_ok: refuse(s, "stale_owner")
			case: refuse(s, "budget")
			}
			return true
		}
		s.starts += 1
		s.writes += 1
		s.i_has = true
		s.iss = s.jrn
		if MUTANT == "follow_latest" {
			s.iss = s.head
		}
		s.iss.magic = 0
		s.l_held = held(s)
		s.acc = true
	case:
		return false
	}
	return true
}

compare_tuple :: proc(diffs: ^[dynamic]q.Field_Diff, e, a: Tup, auth, seq, rev, inst, magic: string) -> bool {
	ok := true
	if len(auth) > 0 {
		ok = q.check_field(diffs, auth, e.auth, a.auth) && ok
	}
	if len(seq) > 0 {
		ok = q.check_field(diffs, seq, e.seq, a.seq) && ok
	}
	if len(rev) > 0 {
		ok = q.check_field(diffs, rev, e.rev, a.rev) && ok
	}
	if len(inst) > 0 {
		ok = q.check_field(diffs, inst, e.inst, a.inst) && ok
	}
	if len(magic) > 0 {
		ok = q.check_field(diffs, magic, e.magic, a.magic) && ok
	}
	return ok
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "acc", e.acc, s.acc)
	ok = q.check_field(diffs, "reason", e.reason, s.reason) && ok
	ok = compare_tuple(diffs, e.head, s.head, "auth", "hSeq", "hRev", "hInst", "") && ok
	ok = q.check_field(diffs, "live", e.live, s.live) && ok
	ok = q.check_field(diffs, "rival", e.rival, s.rival) && ok
	ok = q.check_field(diffs, "writer", e.writer, s.writer) && ok
	ok = q.check_field(diffs, "pin", e.pin, s.pin) && ok
	ok = q.check_field(diffs, "open", e.open, s.open) && ok
	ok = q.check_field(diffs, "phase", e.phase, s.phase) && ok
	ok = compare_tuple(diffs, e.sel, s.sel, "sAuth", "sSeq", "sRev", "sInst", "") && ok
	ok = q.check_field(diffs, "fOk", e.f_ok, s.f_ok) && ok
	ok = compare_tuple(diffs, e.file, s.file, "fAuth", "fSeq", "fRev", "fInst", "fMagic") && ok
	ok = q.check_field(diffs, "jHas", e.j_has, s.j_has) && ok
	ok = compare_tuple(diffs, e.jrn, s.jrn, "jAuth", "jSeq", "jRev", "jInst", "jMagic") && ok
	ok = q.check_field(diffs, "relCalls", e.rel_calls, s.rel_calls) && ok
	ok = q.check_field(diffs, "relBad", e.rel_bad, s.rel_bad) && ok
	ok = q.check_field(diffs, "opened", e.opened, s.opened) && ok
	ok = q.check_field(diffs, "reads", e.reads, s.reads) && ok
	ok = q.check_field(diffs, "opens", e.opens, s.opens) && ok
	ok = q.check_field(diffs, "writes", e.writes, s.writes) && ok
	ok = q.check_field(diffs, "starts", e.starts, s.starts) && ok
	ok = q.check_field(diffs, "limit", e.limit, s.limit) && ok
	ok = q.check_field(diffs, "iHas", e.i_has, s.i_has) && ok
	ok = compare_tuple(diffs, e.iss, s.iss, "iAuth", "iSeq", "iRev", "iInst", "") && ok
	ok = q.check_field(diffs, "lHeld", e.l_held, s.l_held) && ok
	return ok
}

action_name :: proc(action: Action) -> string {
	return action.op
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "catalog-durable",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
