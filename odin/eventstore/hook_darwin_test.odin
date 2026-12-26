#+test
#+build darwin
package eventstore

// Native tests of the hook admit transaction over real private stores. The
// gate passes the absolute private directory with -define:EVENTSTORE_TEST_ROOT.
// Without it every test fails closed. Each test makes its own store below that
// root and uses invented identifiers and payloads only.
//
// The decision procedure here is a test double. It follows the approved intake
// rules over the facts and has hostile modes, so the tests exercise the store
// constraints and never a production policy. The fault, cancel and process
// loss tests exist only in a build with -define:EVENTSTORE_FAULTS=true.

import "base:intrinsics"
import "core:fmt"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"

foreign import test_sqlite "../../vendor/hako/.raven/libhako_sqlite.a"

@(private = "file")
foreign test_sqlite {
	sqlite3_stmt_status :: proc "c" (stmt: rawptr, op, reset: i32) -> i32 ---
}

// Keep the posix and time imports used in builds without the fault tests.
@(private = "file")
Pid :: posix.pid_t
@(private = "file")
Tick :: time.Tick

@(private = "file")
hook_fixture: int

@(private = "file")
hook_root :: proc(t: ^testing.T) -> string {
	testing.expect(t, TEST_ROOT != "", "EVENTSTORE_TEST_ROOT must name a private absolute directory")
	hook_fixture += 1
	path := fmt.tprintf("%s/hook%d", TEST_ROOT, hook_fixture)
	made := ev_mkdirat(-2, strings.clone_to_cstring(path, context.temp_allocator), 0o700)
	testing.expect_value(t, made, 0)
	return path
}

@(private = "file")
hook_fresh :: proc(t: ^testing.T) -> string {
	root := hook_root(t)
	testing.expect_value(t, store_init(root, "local"), Error.None)
	return root
}

// Codes of the test double.
@(private = "file")
CODE_NEW :: 0
@(private = "file")
CODE_DUP :: 1
@(private = "file")
CODE_CONFLICT :: 2
@(private = "file")
CODE_PRESSURE :: 3
@(private = "file")
CODE_BLOCKED :: 4

@(private = "file")
Dmode :: enum u8 {
	Honest,
	Force,
	Skip_Seq,
	Skip_Position,
	Wrong_Bind,
	Refusal_Mutation,
	Resolve_Missing,
	Alias_Blind,
	Dead_Position,
	Resolve_And_Apply,
}

@(private = "file")
Ctx :: struct {
	calls: int,
	mode:  Dmode,
}

@(private = "file")
same_content :: proc(r: Hook_Row, q: Hook_Request) -> bool {
	return r.kind == q.kind && r.time == q.time && r.digest == q.digest
}

@(private = "file")
honest :: proc(req: Hook_Request, f: Hook_Facts) -> Hook_Decision {
	if f.replay.found {
		if same_content(f.replay, req) {
			return Hook_Decision{resolve = .Replay, code = CODE_DUP}
		}
		return Hook_Decision{code = CODE_CONFLICT}
	}
	if f.relay.found {
		if !same_content(f.relay, req) {
			return Hook_Decision{code = CODE_CONFLICT}
		}
		if f.keys >= f.key_quota {
			return Hook_Decision{resolve = .Relay, code = CODE_PRESSURE}
		}
		return Hook_Decision{apply = true, mutation = Hook_Mutation{key = .Alias}, code = CODE_DUP}
	}
	if f.outcomes >= f.outcome_quota || f.keys >= f.key_quota {
		return Hook_Decision{code = CODE_PRESSURE}
	}
	m := Hook_Mutation {
		bind_source = f.binding == .Unbound,
		key         = .Original,
		seq         = f.intake_seq + 1,
	}
	if !req.supported {
		m.intake = .Dead
		return Hook_Decision{apply = true, mutation = m, code = CODE_NEW}
	}
	if f.unsettled {
		return Hook_Decision{code = CODE_BLOCKED}
	}
	m.intake = .Pending
	m.position = f.next_position
	return Hook_Decision{apply = true, mutation = m, code = CODE_NEW}
}

@(private = "file")
decide :: proc(ctx: rawptr, req: Hook_Request, f: Hook_Facts) -> Hook_Decision {
	c := (^Ctx)(ctx)
	c.calls += 1
	d := honest(req, f)
	switch c.mode {
	case .Honest:
		return d
	case .Force:
		m := Hook_Mutation {
			bind_source = f.binding == .Unbound,
			key         = .Original,
			intake      = .Pending,
			seq         = f.intake_seq + 1,
			position    = f.cursor + 1,
		}
		return Hook_Decision{apply = true, mutation = m}
	case .Skip_Seq:
		d.mutation.seq += 1
	case .Skip_Position:
		d.mutation.position += 1
	case .Wrong_Bind:
		d.mutation.bind_source = !d.mutation.bind_source
	case .Refusal_Mutation:
		return Hook_Decision{mutation = Hook_Mutation{seq = 1}}
	case .Resolve_Missing:
		return Hook_Decision{resolve = .Replay}
	case .Alias_Blind:
		return Hook_Decision{apply = true, mutation = Hook_Mutation{key = .Alias}}
	case .Dead_Position:
		d.mutation.position = 1
	case .Resolve_And_Apply:
		d.resolve = .Relay
	}
	return d
}

@(private = "file")
Spec :: struct {
	source:  string,
	scope:   string,
	key:     string,
	seed:    u8,
	fp:      u8,
	kind:    string,
	dead:    bool,
	time:    i64,
	profile: u8,
	kq:      i64,
	oq:      i64,
}

@(private = "file")
spec :: proc(source, scope, key: string, seed: u8, fp: u8) -> Spec {
	return Spec{source = source, scope = scope, key = key, seed = seed, fp = fp, kind = "push", time = 100, kq = 100, oq = 100}
}

@(private = "file")
build :: proc(s: Spec) -> Hook_Request {
	r := Hook_Request {
		instance      = "local",
		source        = s.source,
		scope         = s.scope,
		kind          = s.kind,
		profile       = s.profile,
		replay_key    = s.key,
		time          = s.time,
		supported     = !s.dead,
		key_quota     = s.kq,
		outcome_quota = s.oq,
	}
	r.digest[0] = s.seed
	r.fingerprint[0] = s.fp
	for i in 1 ..< HOOK_DIGEST_LEN {
		r.digest[i] = u8(i)
		r.fingerprint[i] = u8(0xA0 + i)
	}
	buf := make([]u8, HOOK_RELAY_LEN, context.temp_allocator)
	hex_of(buf, r.digest)
	r.relay_id = string(buf)
	if !s.dead {
		r.payload = transmute([]u8)string("{\"a\":1}")
	}
	return r
}

@(private = "file")
dead_spec :: proc(s: Spec) -> Spec {
	d := s
	d.dead = true
	d.kind = "other"
	return d
}

@(private = "file")
admit :: proc(root: string, s: Spec, c: ^Ctx) -> (Hook_Result, Error) {
	return hook_admit(root, build(s), decide, c)
}

// Admits and expects a stored outcome. Returns the result.
@(private = "file")
admit_ok :: proc(t: ^testing.T, root: string, s: Spec, c: ^Ctx, applied: bool, code: u8) -> Hook_Result {
	res, err := admit(root, s, c)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, res.applied, applied)
	testing.expect_value(t, res.code, code)
	return res
}

@(private = "file")
hscalar :: proc(root: string, sql: cstring, args: []Arg = nil) -> i64 {
	h: Handle
	if open_handle(&h, root, "local", .Read) != .None {
		return -2
	}
	defer close_handle(&h)
	v, found, err := sql_int(h.db, sql, args)
	if err != .None || !found {
		return -1
	}
	return v
}

// Everything a refusal or a rollback must leave alone.
@(private = "file")
Tally :: struct {
	err:        Error,
	present:    bool,
	intake:     i64,
	keys:       i64,
	checkpoint: i64,
	key_quota:  i64,
	out_quota:  i64,
	events:     i64,
	next_row:   i64,
	sources:    i64,
	bound:      i64,
	cursor:     i64,
}

@(private = "file")
tally :: proc(root: string, source: string = "feeda") -> Tally {
	sum, err := hook_inspect(root, "local")
	r := Tally {
		err        = err,
		present    = sum.present,
		intake     = sum.intake,
		keys       = sum.keys,
		checkpoint = sum.checkpoint,
		key_quota  = sum.key_quota,
		out_quota  = sum.outcome_quota,
		events     = hscalar(root, "SELECT count(*) FROM events"),
		next_row   = hscalar(root, "SELECT next_row FROM meta WHERE singleton=1"),
		sources    = hscalar(root, "SELECT count(*) FROM sources"),
		cursor     = hscalar(root, "SELECT cursor FROM sources WHERE source=?1", []Arg{source}),
	}
	if sum.present {
		r.bound = hscalar(root, "SELECT count(*) FROM hook_sources")
	}
	return r
}

@(private = "file")
raw :: proc(t: ^testing.T, root, sql: string) {
	h: Handle
	testing.expect_value(t, open_handle(&h, root, "local", .Write), Error.None)
	defer close_handle(&h)
	for statement in strings.split(sql, ";", context.temp_allocator) {
		testing.expect_value(t, sql_execute(h.db, strings.clone_to_cstring(statement, context.temp_allocator)), Error.None)
	}
}

// Delivers and acknowledges one admitted event through the R5 operations.
@(private = "file")
settle :: proc(t: ^testing.T, root: string, s: Spec, position: i64) {
	r := build(s)
	id := Ident {
		instance = "local",
		source   = s.source,
		event    = r.relay_id,
	}
	snap, rerr := replay(root, id)
	defer snapshot_destroy(&snap)
	testing.expect_value(t, rerr, Error.None)
	req := Authority_Request {
		ident    = id,
		position = position,
		token    = snap.token,
	}
	d, derr := deliver(root, req)
	snapshot_destroy(&d)
	testing.expect_value(t, derr, Error.None)
	a, aerr := ack(root, req)
	snapshot_destroy(&a)
	testing.expect_value(t, aerr, Error.None)
}

// A store whose bound source z holds one pending row, so the later tests can
// compare a tally taken after the hook tables exist.
@(private = "file")
primed :: proc(t: ^testing.T) -> string {
	root := hook_fresh(t)
	c := Ctx{}
	admit_ok(t, root, spec("feedz", "scopez", "kz", 90, 90), &c, true, CODE_NEW)
	return root
}

@(test)
scoped_identity_receipts_and_positions_are_per_source :: proc(t: ^testing.T) {
	root := hook_fresh(t)
	c := Ctx{}
	// The same replay key and the same relay identity in two sources.
	a := admit_ok(t, root, spec("feeda", "scopea", "k1", 1, 1), &c, true, CODE_NEW)
	b := admit_ok(t, root, spec("feedb", "scopeb", "k1", 1, 2), &c, true, CODE_NEW)
	testing.expect(t, a.receipt == 1 && b.receipt == 2 && a.position == 1 && b.position == 1 && !a.dead && !b.dead)
	// A dead letter takes the next receipt in the same monotone sequence.
	d := admit_ok(t, root, dead_spec(spec("feedc", "scopec", "k1", 1, 3)), &c, true, CODE_NEW)
	testing.expect(t, d.receipt == 3 && d.dead && d.position == 0)
	sum, err := hook_inspect(root, "local")
	testing.expect_value(t, err, Error.None)
	testing.expect(t, sum.present && sum.intake == 3 && sum.keys == 3 && sum.checkpoint == 3 && !sum.stale)
	testing.expect_value(t, hscalar(root, "SELECT count(*) FROM events"), 2)
	testing.expect_value(t, hscalar(root, "SELECT count(*) FROM hook_dead"), 1)
	// Admission never moves a delivery cursor or publishes.
	testing.expect_value(t, hscalar(root, "SELECT count(*) FROM sources WHERE cursor!=0"), 0)
	testing.expect_value(t, hscalar(root, "SELECT count(*) FROM events WHERE phase!=0 OR published!=0"), 0)
	testing.expect_value(t, hscalar(root, "SELECT count(*) FROM receipts"), 0)
	testing.expect_value(t, c.calls, 3)
}

@(test)
duplicate_and_alias_retries_resolve_across_reopen_and_after_ack :: proc(t: ^testing.T) {
	root := hook_fresh(t)
	c := Ctx{}
	first := spec("feeda", "scopea", "k1", 1, 1)
	r1 := admit_ok(t, root, first, &c, true, CODE_NEW)
	testing.expect(t, r1.receipt == 1 && r1.position == 1)
	before := tally(root)
	// Each call reopens the store. An exact retry resolves and writes nothing.
	for _ in 0 ..< 3 {
		again := admit_ok(t, root, first, &c, false, CODE_DUP)
		testing.expect(t, again.receipt == 1 && again.position == 1 && !again.dead)
	}
	testing.expect_value(t, tally(root), before)
	// The same content under a new key binds one alias and keeps the receipt.
	alias := first
	alias.key = "k2"
	r2 := admit_ok(t, root, alias, &c, true, CODE_DUP)
	testing.expect(t, r2.receipt == 1 && r2.position == 1)
	sum, _ := hook_inspect(root, "local")
	testing.expect(t, sum.intake == 1 && sum.keys == 2 && sum.checkpoint == 1)
	admit_ok(t, root, alias, &c, false, CODE_DUP)
	// Deliver and ack in separate operations, then retry both keys.
	settle(t, root, first, 1)
	testing.expect_value(t, hscalar(root, "SELECT cursor FROM sources WHERE source='feeda'"), 1)
	settled := tally(root)
	for key in ([?]string{"k1", "k2"}) {
		again := first
		again.key = key
		res := admit_ok(t, root, again, &c, false, CODE_DUP)
		testing.expect(t, res.receipt == 1 && res.position == 1)
	}
	third := first
	third.key = "k3"
	r3 := admit_ok(t, root, third, &c, true, CODE_DUP)
	testing.expect_value(t, r3.receipt, 1)
	testing.expect_value(t, hscalar(root, "SELECT cursor FROM sources WHERE source='feeda'"), 1)
	testing.expect_value(t, hscalar(root, "SELECT count(*) FROM hook_keys"), 3)
	testing.expect_value(t, hscalar(root, "SELECT count(*) FROM events"), 1)
	testing.expect_value(t, settled.events, 1)
	// A reused key or relay identity with other content conflicts after ack too.
	changed := first
	changed.seed = 2
	admit_ok(t, root, changed, &c, false, CODE_CONFLICT)
	moved := first
	moved.time = 101
	admit_ok(t, root, moved, &c, false, CODE_CONFLICT)
	kind := first
	kind.kind = "other"
	admit_ok(t, root, kind, &c, false, CODE_CONFLICT)
	moved.key = "k9"
	admit_ok(t, root, moved, &c, false, CODE_CONFLICT)
	testing.expect_value(t, hscalar(root, "SELECT count(*) FROM hook_keys"), 3)
	// The next event is released by the ack and takes the next receipt and position.
	next := admit_ok(t, root, spec("feeda", "scopea", "k4", 2, 1), &c, true, CODE_NEW)
	testing.expect(t, next.receipt == 2 && next.position == 2)
	sink, _ := replay(root, Ident{instance = "local", source = "feeda", event = build(first).relay_id})
	defer snapshot_destroy(&sink)
	testing.expect(t, sink.phase == .Confirmed && sink.has_receipt && sink.receipt == 1)
}

@(test)
independent_sources_do_not_block_or_move_each_other :: proc(t: ^testing.T) {
	root := hook_fresh(t)
	c := Ctx{}
	a1 := spec("feeda", "scopea", "k1", 1, 1)
	admit_ok(t, root, a1, &c, true, CODE_NEW)
	// One unsettled row blocks only its own source.
	_, blocked := admit(root, spec("feeda", "scopea", "k2", 2, 1), &c)
	testing.expect_value(t, blocked, Error.None)
	res, _ := admit(root, spec("feeda", "scopea", "k2", 2, 1), &c)
	testing.expect(t, !res.applied && res.code == CODE_BLOCKED && res.receipt == 0)
	b1 := admit_ok(t, root, spec("feedb", "scopeb", "k1", 2, 2), &c, true, CODE_NEW)
	testing.expect(t, b1.position == 1 && b1.receipt == 2)
	// A relay identity of source b never resolves under source a: source a is
	// still blocked, where resolving to b would answer with receipt 2.
	other := admit_ok(t, root, spec("feeda", "scopea", "k2", 2, 1), &c, false, CODE_BLOCKED)
	testing.expect_value(t, other.receipt, 0)
	settle(t, root, a1, 1)
	testing.expect_value(t, hscalar(root, "SELECT cursor FROM sources WHERE source='feeda'"), 1)
	testing.expect_value(t, hscalar(root, "SELECT cursor FROM sources WHERE source='feedb'"), 0)
	testing.expect_value(t, hscalar(root, "SELECT phase FROM events WHERE source='feedb'"), 0)
	// The blocked event is admitted after the ack, still at the next position.
	a2 := admit_ok(t, root, spec("feeda", "scopea", "k2", 2, 1), &c, true, CODE_NEW)
	testing.expect(t, a2.position == 2 && a2.receipt == 3)
	// The same content under a new key is an alias of the event of source a. It
	// commits one key and nothing else.
	before := tally(root, "feeda")
	alias := admit_ok(t, root, spec("feeda", "scopea", "k5", 2, 1), &c, true, CODE_DUP)
	testing.expect(t, alias.receipt == 3 && alias.position == 2 && !alias.dead)
	expected := before
	expected.keys += 1
	testing.expect_value(t, tally(root, "feeda"), expected)
	testing.expect(t, expected.intake == 3 && expected.keys == 4 && expected.checkpoint == 3 && expected.events == 3 && expected.cursor == 1)
	testing.expect_value(t, hscalar(root, "SELECT seq FROM hook_keys WHERE source='feeda' AND replay_key='k5'"), 3)
	// Both keys of the content now resolve and write nothing.
	for key in ([?]string{"k5", "k2"}) {
		again := admit_ok(t, root, spec("feeda", "scopea", key, 2, 1), &c, false, CODE_DUP)
		testing.expect(t, again.receipt == 3 && again.position == 2)
	}
	testing.expect_value(t, tally(root, "feeda"), expected)
}

@(test)
binding_conflicts_are_refused_without_writes_or_decisions :: proc(t: ^testing.T) {
	root := hook_fresh(t)
	c := Ctx{}
	admit_ok(t, root, spec("feeda", "scopea", "k1", 1, 1), &c, true, CODE_NEW)
	before := tally(root)
	calls := c.calls
	other_scope := spec("feeda", "scopeb", "k2", 2, 1)
	other_print := spec("feeda", "scopea", "k2", 2, 7)
	other_profile := spec("feeda", "scopea", "k2", 2, 1)
	other_profile.profile = 1
	same_scope := spec("feedb", "scopea", "k2", 2, 7)
	same_print := spec("feedb", "scopeb", "k2", 2, 1)
	for s in ([?]Spec{other_scope, other_print, other_profile, same_scope, same_print}) {
		_, err := admit(root, s, &c)
		testing.expect_value(t, err, Error.Conflict)
	}
	// A source that R5 already knows may not be taken over by a binding.
	raw(t, root, "INSERT INTO sources(source,cursor) VALUES('feedc',0)")
	_, taken := admit(root, spec("feedc", "scopec", "k1", 3, 3), &c)
	testing.expect_value(t, taken, Error.Conflict)
	testing.expect_value(t, c.calls, calls)
	after := tally(root)
	before.sources += 1
	testing.expect_value(t, after, before)
	// Another profile of a fresh scope slot is a different binding and is allowed.
	free := spec("feedd", "scopea", "k1", 4, 8)
	free.profile = 1
	admit_ok(t, root, free, &c, true, CODE_NEW)
	testing.expect_value(t, hscalar(root, "SELECT count(*) FROM hook_sources"), 2)
}

@(test)
dead_letters_are_terminal_keep_no_event_and_do_not_block :: proc(t: ^testing.T) {
	root := hook_fresh(t)
	c := Ctx{}
	d := dead_spec(spec("feeda", "scopea", "k1", 1, 1))
	r1 := admit_ok(t, root, d, &c, true, CODE_NEW)
	testing.expect(t, r1.dead && r1.receipt == 1 && r1.position == 0)
	testing.expect_value(t, hscalar(root, "SELECT count(*) FROM events"), 0)
	testing.expect_value(t, hscalar(root, "SELECT count(*) FROM sources"), 0)
	testing.expect_value(t, hscalar(root, "SELECT count(*) FROM hook_dead WHERE reason='unsupported_kind'"), 1)
	before := tally(root)
	again := admit_ok(t, root, d, &c, false, CODE_DUP)
	testing.expect(t, again.dead && again.receipt == 1 && again.position == 0)
	alias := d
	alias.key = "k2"
	r2 := admit_ok(t, root, alias, &c, true, CODE_DUP)
	testing.expect(t, r2.dead && r2.receipt == 1)
	after := tally(root)
	before.keys += 1
	testing.expect_value(t, after, before)
	// A dead letter never allocates a position and never blocks a supported event.
	ok := admit_ok(t, root, spec("feeda", "scopea", "k3", 2, 1), &c, true, CODE_NEW)
	testing.expect(t, !ok.dead && ok.position == 1 && ok.receipt == 2)
	// The same content as supported is a conflict, since the kind differs only when named.
	live := spec("feeda", "scopea", "k1", 1, 1)
	admit_ok(t, root, live, &c, false, CODE_CONFLICT)
	testing.expect_value(t, hscalar(root, "SELECT count(*) FROM hook_dead"), 1)
}

@(test)
repeated_rejection_leaves_cursors_binding_and_counts_unchanged :: proc(t: ^testing.T) {
	root := hook_fresh(t)
	c := Ctx{}
	base := spec("feeda", "scopea", "k1", 1, 1)
	base.kq, base.oq = 1, 1
	admit_ok(t, root, base, &c, true, CODE_NEW)
	settle(t, root, base, 1)
	before := tally(root)
	conflict := base
	conflict.seed = 5
	late := spec("feeda", "scopea", "k7", 6, 1)
	late.oq = 1
	late.kq = 1
	for _ in 0 ..< 5 {
		admit_ok(t, root, conflict, &c, false, CODE_CONFLICT)
		admit_ok(t, root, late, &c, false, CODE_PRESSURE)
		_, bound := admit(root, spec("feeda", "scopeq", "k8", 7, 1), &c)
		testing.expect_value(t, bound, Error.Conflict)
		_, bad := admit(root, Spec{}, &c)
		testing.expect_value(t, bad, Error.Invalid_Input)
	}
	testing.expect_value(t, tally(root), before)
	testing.expect_value(t, before.cursor, 1)
}

@(test)
hostile_mutations_are_rejected_and_roll_back :: proc(t: ^testing.T) {
	root := primed(t)
	fresh_req := spec("feeda", "scopea", "k1", 1, 1)
	before := tally(root, "feedz")
	hostile := [?]struct {
		mode: Dmode,
		spec: Spec,
	} {
		{.Skip_Seq, fresh_req},
		{.Skip_Position, fresh_req},
		{.Wrong_Bind, fresh_req},
		{.Dead_Position, dead_spec(fresh_req)},
		{.Refusal_Mutation, fresh_req},
		{.Resolve_Missing, fresh_req},
		{.Alias_Blind, fresh_req},
		{.Resolve_And_Apply, fresh_req},
	}
	for h in hostile {
		c := Ctx{mode = h.mode}
		_, err := admit(root, h.spec, &c)
		testing.expectf(t, err == .Bad_Mutation, "mode %v got %v", h.mode, err)
		testing.expectf(t, c.calls == 1, "mode %v called %d times", h.mode, c.calls)
		testing.expect_value(t, tally(root, "feedz"), before)
	}
	// Forced inserts against the unsettled row, a taken key and a taken relay ID.
	force := Ctx{mode = .Force}
	_, unsettled := admit(root, fresh_req, &force)
	testing.expect_value(t, unsettled, Error.None)
	honest_ctx := Ctx{}
	admit_ok(t, root, spec("feeda", "scopea", "k1", 1, 1), &honest_ctx, false, CODE_DUP)
	// The forced insert above was valid for a free source, so settle it and retry the abuse.
	settle(t, root, fresh_req, 1)
	mid := tally(root)
	_, taken := admit(root, spec("feeda", "scopea", "k1", 2, 1), &force)
	testing.expect_value(t, taken, Error.Bad_Mutation)
	_, relay := admit(root, spec("feeda", "scopea", "k2", 1, 1), &force)
	testing.expect_value(t, relay, Error.Bad_Mutation)
	testing.expect_value(t, tally(root), mid)
	// A forced insert next to an unsettled row of the same source.
	admit_ok(t, root, spec("feeda", "scopea", "k3", 3, 1), &honest_ctx, true, CODE_NEW)
	after_pending := tally(root)
	_, second := admit(root, spec("feeda", "scopea", "k4", 4, 1), &force)
	testing.expect_value(t, second, Error.Bad_Mutation)
	testing.expect_value(t, tally(root), after_pending)
	// A nil procedure is refused before any file is opened.
	_, nope := hook_admit(root, build(fresh_req), nil, nil)
	testing.expect_value(t, nope, Error.Invalid_Input)
}

@(test)
quotas_refuse_new_work_never_decrease_and_still_resolve_retries :: proc(t: ^testing.T) {
	root := hook_fresh(t)
	c := Ctx{}
	a := dead_spec(spec("feeda", "scopea", "k1", 1, 1))
	a.kq, a.oq = 2, 2
	b := dead_spec(spec("feeda", "scopea", "k2", 2, 1))
	b.kq, b.oq = 2, 2
	admit_ok(t, root, a, &c, true, CODE_NEW)
	admit_ok(t, root, b, &c, true, CODE_NEW)
	full := tally(root)
	testing.expect(t, full.keys == 2 && full.intake == 2 && full.key_quota == 2 && full.out_quota == 2)
	// New identities and aliases are refused at capacity. Nothing is evicted.
	over := dead_spec(spec("feeda", "scopea", "k3", 3, 1))
	over.kq, over.oq = 2, 2
	admit_ok(t, root, over, &c, false, CODE_PRESSURE)
	alias := a
	alias.key = "k4"
	admit_ok(t, root, alias, &c, false, CODE_PRESSURE)
	// Existing exact retries still resolve at capacity.
	admit_ok(t, root, a, &c, false, CODE_DUP)
	admit_ok(t, root, b, &c, false, CODE_DUP)
	testing.expect_value(t, tally(root), full)
	// A lower requested quota never lowers the stored one.
	low := a
	low.kq, low.oq = 1, 1
	admit_ok(t, root, low, &c, false, CODE_DUP)
	testing.expect_value(t, tally(root), full)
	// A higher request raises both limits with the write that uses them.
	over.kq, over.oq = 5, 4
	admit_ok(t, root, over, &c, true, CODE_NEW)
	grown := tally(root)
	testing.expect(t, grown.key_quota == 5 && grown.out_quota == 4 && grown.keys == 3 && grown.intake == 3)
	later := a
	later.kq, later.oq = 1, 1
	admit_ok(t, root, later, &c, false, CODE_DUP)
	alias.kq, alias.oq = 1, 1
	admit_ok(t, root, alias, &c, true, CODE_DUP)
	end := tally(root)
	testing.expect(t, end.key_quota == 5 && end.out_quota == 4 && end.keys == 4)
}

@(test)
invalid_requests_are_refused_before_any_file_opens :: proc(t: ^testing.T) {
	root := hook_fresh(t)
	c := Ctx{}
	good := build(spec("feeda", "scopea", "k1", 1, 1))
	bad: [12]Hook_Request
	for i in 0 ..< len(bad) {
		bad[i] = good
	}
	bad[0].relay_id = good.relay_id[1:]
	bad[1].digest[3] ~= 1
	bad[2].key_quota = 0
	bad[3].outcome_quota = HOOK_QUOTA_MAX + 1
	bad[4].profile = HOOK_PROFILE_MAX + 1
	bad[5].supported = false
	bad[6].payload = nil
	bad[7].replay_key = "bad key"
	bad[8].replay_key = ""
	bad[9].source = "bad source"
	bad[10].instance = ""
	bad[11].payload = make([]u8, PAYLOAD_MAX + 1, context.temp_allocator)
	for r, i in bad {
		_, err := hook_admit(root, r, decide, &c)
		testing.expectf(t, err == .Invalid_Input, "case %d got %v", i, err)
	}
	long_key := good
	long_key.replay_key = strings.repeat("k", HOOK_KEY_MAX + 1, context.temp_allocator)
	_, lerr := hook_admit(root, long_key, decide, &c)
	testing.expect_value(t, lerr, Error.Invalid_Input)
	wrong := good
	wrong.instance = "other"
	_, werr := hook_admit(root, wrong, decide, &c)
	testing.expect_value(t, werr, Error.Wrong_Instance)
	testing.expect_value(t, c.calls, 0)
	sum, err := hook_inspect(root, "local")
	testing.expect_value(t, err, Error.None)
	testing.expect(t, !sum.present)
	testing.expect_value(t, hscalar(root, "SELECT count(*) FROM sqlite_master WHERE name LIKE 'hook_%'"), 0)
	// Exact limits are accepted.
	edge := good
	edge.replay_key = strings.repeat("k", HOOK_KEY_MAX, context.temp_allocator)
	edge.key_quota, edge.outcome_quota = HOOK_QUOTA_MAX, HOOK_QUOTA_MAX
	edge.payload = make([]u8, PAYLOAD_MAX, context.temp_allocator)
	for i in 0 ..< len(edge.payload) {
		edge.payload[i] = 'x'
	}
	res, eerr := hook_admit(root, edge, decide, &c)
	testing.expect_value(t, eerr, Error.None)
	testing.expect(t, res.applied && res.receipt == 1)
	sum2, _ := hook_inspect(root, "local")
	testing.expect(t, sum2.key_quota == HOOK_QUOTA_MAX && sum2.outcome_quota == HOOK_QUOTA_MAX)
}

@(test)
read_only_inspection_never_writes_and_a_lagging_checkpoint_is_repaired_on_write :: proc(t: ^testing.T) {
	plain := hook_fresh(t)
	sum0, e0 := hook_inspect(plain, "local")
	testing.expect_value(t, e0, Error.None)
	testing.expect(t, !sum0.present)
	testing.expect_value(t, hscalar(plain, "SELECT count(*) FROM sqlite_master WHERE name LIKE 'hook_%'"), 0)

	root := hook_fresh(t)
	c := Ctx{}
	s := spec("feeda", "scopea", "k1", 1, 1)
	admit_ok(t, root, s, &c, true, CODE_NEW)
	admit_ok(t, root, spec("feedb", "scopeb", "k1", 2, 2), &c, true, CODE_NEW)
	raw(t, root, "UPDATE hook_state SET checkpoint=0")
	stale := tally(root)
	testing.expect(t, stale.err == .None && stale.checkpoint == 0 && stale.intake == 2)
	sum, _ := hook_inspect(root, "local")
	testing.expect(t, sum.stale)
	// Read operations accept the lag and leave it.
	snap, rerr := replay(root, Ident{instance = "local", source = "feeda", event = build(s).relay_id})
	snapshot_destroy(&snap)
	testing.expect_value(t, rerr, Error.None)
	testing.expect_value(t, tally(root), stale)
	// The next writable hook open reconstructs it from stored evidence only.
	res := admit_ok(t, root, s, &c, false, CODE_DUP)
	testing.expect(t, res.repaired && res.receipt == 1)
	fixed := tally(root)
	testing.expect(t, fixed.checkpoint == 2 && fixed.intake == 2 && fixed.keys == 2 && fixed.events == 2)
	again := admit_ok(t, root, s, &c, false, CODE_DUP)
	testing.expect(t, !again.repaired)
	// A checkpoint that is ahead is corruption and is never lowered.
	raw(t, root, "UPDATE hook_state SET checkpoint=9")
	_, ierr := hook_inspect(root, "local")
	testing.expect_value(t, ierr, Error.Corrupt)
	_, aerr := admit(root, s, &c)
	testing.expect_value(t, aerr, Error.Corrupt)
	rsnap, rerr2 := replay(root, Ident{instance = "local", source = "feeda", event = build(s).relay_id})
	snapshot_destroy(&rsnap)
	testing.expect_value(t, rerr2, Error.Corrupt)
}

@(private = "file")
with_alias :: proc(t: ^testing.T) -> (string, Spec) {
	root := hook_fresh(t)
	c := Ctx{}
	s := spec("feeda", "scopea", "k1", 1, 1)
	admit_ok(t, root, s, &c, true, CODE_NEW)
	alias := s
	alias.key = "k2"
	admit_ok(t, root, alias, &c, true, CODE_DUP)
	return root, s
}

@(test)
damaged_hook_state_is_refused_by_every_open :: proc(t: ^testing.T) {
	damage := [?]string {
		"DELETE FROM hook_keys",
		"DELETE FROM hook_keys WHERE role=0",
		"UPDATE hook_state SET checkpoint=9",
		"UPDATE hook_state SET key_quota=1",
		"DROP TABLE hook_dead",
		"UPDATE events SET event_id='zz'",
		"CREATE TABLE stray (a INTEGER)",
		"CREATE TRIGGER stray AFTER INSERT ON hook_keys BEGIN SELECT 1; END",
	}
	for sql, i in damage {
		root, s := with_alias(t)
		// Triggers hold semicolons, so run that one statement whole.
		if strings.has_prefix(sql, "CREATE TRIGGER") {
			h: Handle
			testing.expect_value(t, open_handle(&h, root, "local", .Write), Error.None)
			testing.expect_value(t, sql_execute(h.db, strings.clone_to_cstring(sql, context.temp_allocator)), Error.None)
			close_handle(&h)
		} else {
			raw(t, root, sql)
		}
		c := Ctx{}
		_, ierr := hook_inspect(root, "local")
		testing.expectf(t, ierr == .Corrupt, "inspect %d %s got %v", i, sql, ierr)
		_, aerr := admit(root, s, &c)
		testing.expectf(t, aerr == .Corrupt, "admit %d %s got %v", i, sql, aerr)
		testing.expect_value(t, c.calls, 0)
		snap, rerr := replay(root, Ident{instance = "local", source = "feeda", event = build(s).relay_id})
		snapshot_destroy(&snap)
		testing.expectf(t, rerr == .Corrupt, "replay %d %s got %v", i, sql, rerr)
	}
}

@(test)
a_missing_and_a_duplicate_original_key_are_refused_in_both_formats :: proc(t: ^testing.T) {
	for bound in ([]bool{false, true}) {
		root := hook_root(t)
		if bound {
			bindings := [2]Binding{{source = "feeda", sink = .Local_Sink_1, mode = .Skip}, {source = "feedb", sink = .Local_Sink_2, mode = .Skip}}
			testing.expect_value(t, store_init_bound(root, "local", bindings[:]), Error.None)
		} else {
			testing.expect_value(t, store_init(root, "local"), Error.None)
		}
		c := Ctx{}
		first := spec("feeda", "scopea", "k1", 1, 1)
		admit_ok(t, root, first, &c, true, CODE_NEW)
		alias := first
		alias.key = "k2"
		admit_ok(t, root, alias, &c, true, CODE_DUP)
		admit_ok(t, root, spec("feedb", "scopeb", "k1", 1, 2), &c, true, CODE_NEW)
		// A valid alias beside its original is accepted.
		_, valid := hook_inspect(root, "local")
		testing.expect_value(t, valid, Error.None)

		// One intake loses its original and another gains a second one, so the
		// number of originals still equals the number of intake rows.
		raw(t, root, "UPDATE hook_keys SET role=1 WHERE source='feedb';UPDATE hook_keys SET role=0 WHERE source='feeda' AND replay_key='k2'")
		_, ierr := hook_inspect(root, "local")
		testing.expectf(t, ierr == .Corrupt, "bound %v: inspect got %v", bound, ierr)
		_, aerr := admit(root, first, &c)
		testing.expectf(t, aerr == .Corrupt, "bound %v: admit got %v", bound, aerr)
	}
}

// What the probes below acquired, released and read from a statement.
@(private = "file")
Probe :: struct {
	prepared, finished, reads: int,
}

// The first row of a one-row query, read only when there is one. A failed
// prepare has nothing to finalize, and no column or counter is read after a
// failed step.
@(private = "file")
probe_row :: proc(db: rawptr, sql: cstring, probe: ^Probe) -> (value: i64, steps: i32, ok: bool) {
	stmt, err := sql_prepare(db, sql)
	if err != .None {return}
	probe.prepared += 1
	defer {
		_ = sql_finish(stmt)
		probe.finished += 1
	}
	if sqlite3_step(stmt) != SQLITE_ROW {return}
	probe.reads += 2
	// SQLITE_STMTSTATUS_VM_STEP
	return sqlite3_column_int64(stmt, 0), sqlite3_stmt_status(stmt, 4, 0), true
}

// One text column of every row, accepted only when the statement ends with DONE.
// The strings are in the temporary allocator.
@(private = "file")
probe_column :: proc(db: rawptr, sql: cstring, column: i32, probe: ^Probe) -> (lines: []string, ok: bool) {
	stmt, err := sql_prepare(db, sql)
	if err != .None {return}
	probe.prepared += 1
	defer {
		_ = sql_finish(stmt)
		probe.finished += 1
	}
	out := make([dynamic]string, context.temp_allocator)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE {return out[:], true}
		if rc != SQLITE_ROW {return nil, false}
		probe.reads += 1
		text, cerr := strings.clone(string(cstring(sqlite3_column_text(stmt, column))), context.temp_allocator)
		if cerr != nil {return nil, false}
		if _, aerr := append(&out, text); aerr != nil {return nil, false}
	}
}

// Virtual machine steps of the original key check over its current rows.
@(private = "file")
original_key_steps :: proc(t: ^testing.T, db: rawptr, want: i64) -> (steps: i32, ok: bool) {
	probe: Probe
	value, taken, read := probe_row(db, ORIGINAL_KEY_INVARIANT, &probe)
	testing.expect_value(t, probe.finished, probe.prepared)
	if !testing.expect(t, read, "the original key check did not return a row") {return}
	if !testing.expect_value(t, value, want) {return}
	return taken, true
}

// Adds the dead intake rows first..last of one source with one original each.
@(private = "file")
add_intakes :: proc(t: ^testing.T, db: rawptr, first, last: i64) -> bool {
	for sql in ([]cstring{
		"WITH RECURSIVE n(i) AS (SELECT ?1 UNION ALL SELECT i+1 FROM n WHERE i<?2) INSERT INTO hook_intake SELECT i,'s','push',1,zeroblob(32),0,printf('%064d',i),NULL FROM n",
		"WITH RECURSIVE n(i) AS (SELECT ?1 UNION ALL SELECT i+1 FROM n WHERE i<?2) INSERT INTO hook_keys SELECT 's',printf('k%d',i),0,i FROM n",
	}) {
		if !testing.expect_value(t, sql_write(db, sql, []Arg{first, last}, i32(last - first + 1)), Error.None) {return false}
	}
	return true
}

// A probe that cannot run reads nothing from a statement and accepts nothing,
// and every statement it did prepare is finalized.
@(private = "file")
probes_fail_closed :: proc(t: ^testing.T, db: rawptr) {
	probe: Probe
	_, _, invalid := probe_row(db, "SELEC 1", &probe)
	testing.expect(t, !invalid)
	_, _, empty := probe_row(db, "SELECT 1 WHERE 0", &probe)
	testing.expect(t, !empty)
	testing.expect_value(t, probe.prepared, 1)
	testing.expect_value(t, probe.finished, 1)
	testing.expect_value(t, probe.reads, 0)

	// One good row, then an overflow: the plan read so far is not returned.
	lines, complete := probe_column(db, "SELECT 'first' UNION ALL SELECT abs(-9223372036854775807 - 1)", 0, &probe)
	testing.expect(t, !complete)
	testing.expect_value(t, len(lines), 0)
	testing.expect_value(t, probe.reads, 1)
	testing.expect_value(t, probe.finished, probe.prepared)
}

@(test)
the_original_key_check_reads_each_table_once :: proc(t: ^testing.T) {
	db: rawptr
	opened := sqlite3_open_v2(":memory:", &db, SQLITE_OPEN_READWRITE | 0x4, nil)
	// A failed open may still give a handle, and closing nil is harmless.
	defer _ = sqlite3_close(db)
	if !testing.expect_value(t, opened, i32(SQLITE_OK)) {return}
	if !testing.expect_value(t, sql_execute(db, "PRAGMA automatic_index=OFF"), Error.None) {return}
	if !testing.expect_value(t, sql_execute(db, "PRAGMA foreign_keys=OFF"), Error.None) {return}
	for statement in HOOK_SCHEMA {
		if !testing.expect_value(t, sql_execute(db, statement), Error.None) {return}
	}
	probes_fail_closed(t, db)

	probe: Probe
	plan, complete := probe_column(db, "EXPLAIN QUERY PLAN " + ORIGINAL_KEY_INVARIANT, 3, &probe)
	testing.expect_value(t, probe.finished, probe.prepared)
	if !testing.expect(t, complete && len(plan) > 0, "the plan was not read to its end") {return}
	for detail in plan {
		testing.expectf(t, !strings.contains(detail, "CORRELATED"), "%s", detail)
	}

	if !add_intakes(t, db, 1, 1000) {return}
	small, small_ok := original_key_steps(t, db, 0)
	if !small_ok || !add_intakes(t, db, 1001, 2000) {return}
	large, large_ok := original_key_steps(t, db, 0)
	if !large_ok {return}
	// Twice the rows: about twice the work, where a scan per row takes four.
	testing.expectf(t, small > 0 && large < 3 * small, "%d rows took %d steps, twice that took %d", 1000, small, large)

	// One missing and one duplicate original leave the totals equal.
	if !testing.expect_value(t, sql_execute(db, "UPDATE hook_keys SET role=1 WHERE seq=7"), Error.None) {return}
	if !testing.expect_value(t, sql_execute(db, "INSERT INTO hook_keys VALUES('s','second',0,9)"), Error.None) {return}
	_, _ = original_key_steps(t, db, 2)
}

@(test)
tampered_stored_identity_conflicts_or_is_refused_and_writes_nothing :: proc(t: ^testing.T) {
	// Changed digest, time and kind rows are read back and compared, never trusted.
	for sql, i in ([?]string{"UPDATE hook_intake SET digest=zeroblob(32)", "UPDATE hook_intake SET recorded=999"}) {
		root, s := with_alias(t)
		raw(t, root, sql)
		c := Ctx{}
		before := tally(root)
		admit_ok(t, root, s, &c, false, CODE_CONFLICT)
		alias := s
		alias.key = "k9"
		admit_ok(t, root, alias, &c, false, CODE_CONFLICT)
		testing.expectf(t, tally(root) == before, "case %d changed the store", i)
	}
	// A stored kind outside the identifier grammar is corruption on readback.
	root, s := with_alias(t)
	raw(t, root, "UPDATE hook_intake SET kind='bad kind'")
	c := Ctx{}
	before := tally(root)
	_, err := admit(root, s, &c)
	testing.expect_value(t, err, Error.Corrupt)
	testing.expect_value(t, c.calls, 0)
	testing.expect_value(t, tally(root), before)
}

// Fault, cancel and process loss tests. They need the test-only fault build.
when EVENTSTORE_FAULTS {
	@(test)
	a_failed_write_at_every_hook_point_rolls_back_and_a_retry_succeeds :: proc(t: ^testing.T) {
		defer clear_fault()
		for point in ([?]string{"hook-migrate", "hook-before", "hook-write"}) {
			root := hook_fresh(t)
			c := Ctx{}
			s := spec("feeda", "scopea", "k1", 1, 1)
			base := tally(root)
			set_fault(fmt.tprintf("fail@%s", point))
			_, err := admit(root, s, &c)
			clear_fault()
			testing.expectf(t, err == .Full, "%s got %v", point, err)
			after := tally(root)
			testing.expectf(t, after.err == .None && after.intake == 0 && after.keys == 0 && after.events == 0 && after.checkpoint == 0 && after.bound == 0 && after.next_row == base.next_row, "%s left %v", point, after)
			testing.expect_value(t, after.present, point != "hook-migrate")
			testing.expect_value(t, after.sources, 0)
			// Rollback is complete, so the same request succeeds from the start.
			res := admit_ok(t, root, s, &c, true, CODE_NEW)
			testing.expect(t, res.receipt == 1 && res.position == 1)
			testing.expect_value(t, tally(root).intake, 1)
		}
		// A failure inside the repair leaves the lag in place.
		root, s := with_alias(t)
		raw(t, root, "UPDATE hook_state SET checkpoint=0")
		c := Ctx{}
		set_fault("fail@hook-repair")
		_, err := admit(root, s, &c)
		clear_fault()
		testing.expect_value(t, err, Error.Full)
		lag := tally(root)
		testing.expect(t, lag.err == .None && lag.checkpoint == 0 && lag.intake == 1)
		res := admit_ok(t, root, s, &c, false, CODE_DUP)
		testing.expect(t, res.repaired)
		testing.expect_value(t, tally(root).checkpoint, 1)
		// A failed alias leaves the key count alone.
		alias := s
		alias.key = "k5"
		set_fault("fail@hook-write")
		_, aerr := admit(root, alias, &c)
		clear_fault()
		testing.expect_value(t, aerr, Error.Full)
		testing.expect_value(t, tally(root).keys, 2)
		admit_ok(t, root, alias, &c, true, CODE_DUP)
		testing.expect_value(t, tally(root).keys, 3)
	}

	@(test)
	an_admit_past_its_budget_has_no_late_intake_and_retries_once :: proc(t: ^testing.T) {
		defer clear_fault()
		s := spec("feeda", "scopea", "k1", 1, 1)
		c := Ctx{}
		ample :: proc() -> Budget { return {start = time.tick_now(), limit_ns = i64(time.Hour)} }

		// Spent while another writer holds the store.
		root := hook_fresh(t)
		{
			other: Handle
			if !testing.expect_value(t, open_handle(&other, root, "local", .Write), Error.None) { return }
			defer close_handle(&other)
			short := Budget{start = time.tick_now(), limit_ns = i64(30 * time.Millisecond)}
			res, err := hook_admit(root, build(s), decide, &c, short)
			testing.expect_value(t, err, Error.Expired)
			testing.expect(t, !res.applied && c.calls == 0)
		}
		testing.expect_value(t, tally(root).intake, 0)
		retried, rerr := hook_admit(root, build(s), decide, &c, ample())
		testing.expect_value(t, rerr, Error.None)
		testing.expect(t, retried.applied)
		testing.expect_value(t, tally(root).intake, 1)

		for point in ([?]string{"hook-migrate", "hook-before", "hook-write"}) {
			fresh_root := hook_fresh(t)
			set_fault(fmt.tprintf("expire@%s", point))
			res, err := hook_admit(fresh_root, build(s), decide, &c, ample())
			clear_fault()
			testing.expectf(t, err == .Expired && !res.applied, "%s got %v", point, err)
			after := tally(fresh_root)
			testing.expectf(t, after.err == .None && after.intake == 0 && after.keys == 0 && after.events == 0, "%s left %v", point, after)
			again, aerr := hook_admit(fresh_root, build(s), decide, &c, ample())
			testing.expect_value(t, aerr, Error.None)
			testing.expect(t, again.applied)
			testing.expect_value(t, tally(fresh_root).intake, 1)
		}

		// Spent after the commit: the outcome is durable and stays recoverable.
		root = hook_fresh(t)
		set_fault("expire@hook-committed")
		first, ferr := hook_admit(root, build(s), decide, &c, ample())
		clear_fault()
		testing.expect_value(t, ferr, Error.None)
		testing.expect(t, first.applied && first.receipt == 1)
		second, serr := hook_admit(root, build(s), decide, &c, ample())
		testing.expect_value(t, serr, Error.None)
		testing.expect(t, !second.applied && second.receipt == 1)
		testing.expect_value(t, tally(root).intake, 1)
		testing.expect_value(t, tally(root).keys, 1)

		// Spent between two reads of one call: no later read starts.
		for scan in ([]Scan_Case {
			// Before the event history self-join, on the first open.
			{store = .Occurrence, during = BINDING_INVARIANTS[3]},
			// The same place while the migrated catalog is validated again.
			{store = .Occurrence, during = BINDING_INVARIANTS[3], skip = 1},
			{store = .Occurrence, during = BINDING_INVARIANTS[3], skip = 1, cancel = true},
			{store = .Bound, during = BOUND_INVARIANTS[0], skip = 1},
			// Admission counts, after the tables were created.
			{store = .Plain, during = "SELECT count(*) FROM hook_keys", migrated = true},
			// The counts of a checkpoint repair.
			{store = .Lagging, during = "SELECT checkpoint FROM hook_state WHERE singleton=1", migrated = true},
		}) {
			scan_case(t, s, scan)
		}

		// A stop that arrives while the lock is refused ends the wait at once,
		// although the budget is spent too.
		root = hook_fresh(t)
		c = Ctx{}
		{
			other: Handle
			if !testing.expect_value(t, open_handle(&other, root, "local", .Write), Error.None) { return }
			defer close_handle(&other)
			lock_refusals = 0
			test_lock_refused = proc() {
				lock_refusals += 1
				request_cancel()
				intrinsics.atomic_store(&expire_flag, 1)
			}
			defer test_lock_refused = nil
			res, err := hook_admit(root, build(s), decide, &c, ample())
			testing.expect_value(t, err, Error.Cancelled)
			testing.expect_value(t, lock_refusals, 1)
			testing.expect(t, !res.applied && c.calls == 0)
		}
		clear_cancel()
		testing.expect_value(t, tally(root).intake, 0)
		once, oerr := hook_admit(root, build(s), decide, &c, ample())
		testing.expect_value(t, oerr, Error.None)
		testing.expect(t, once.applied)
		testing.expect_value(t, tally(root).intake, 1)
	}

	@(private = "file")
	lock_refusals: int

	@(private = "file")
	Scan_Store :: enum u8 {
		Plain, // version 1 without hook tables
		Occurrence, // version 1 with occurrence bindings
		Bound, // version 2 with a mapping for the hook source
		Lagging, // hook tables with a checkpoint to repair
	}

	@(private = "file")
	Scan_Case :: struct {
		store:    Scan_Store,
		during:   cstring,
		skip:     int,
		cancel:   bool,
		migrated: bool, // the hook tables stay after the refusal
	}

	@(private = "file")
	scan_case :: proc(t: ^testing.T, s: Spec, scan: Scan_Case) {
		c := Ctx{}
		s := s
		root: string
		switch scan.store {
		case .Plain:
			root = hook_fresh(t)
		case .Occurrence:
			root = hook_fresh(t)
			made, merr := occurrence_run(root, Occurrence_Request{instance = "local", routine = "report",
				observed = "2024-02-29T12:00:01Z", zone = "UTC", every = "5m", position = 1, accept = true})
			defer occurrence_result_destroy(&made)
			testing.expect_value(t, merr, Error.None)
			testing.expect(t, made.accepted)
		case .Bound:
			root = hook_root(t)
			list := [1]Binding{{source = "feeda", sink = .Local_Sink_1, mode = .Skip}}
			testing.expect_value(t, store_init_bound(root, "local", list[:]), Error.None)
		case .Lagging:
			root = hook_fresh(t)
			admit_ok(t, root, s, &c, true, CODE_NEW)
			raw(t, root, "UPDATE hook_state SET checkpoint=0")
			s = spec("feedb", "scopeb", "k1", 2, 2)
			c = Ctx{}
		}
		before := tally(root)
		testing.expect_value(t, before.err, Error.None)
		held: i64 = 1 if scan.store == .Lagging else 0

		scan_probe = {during = scan.during, skip = scan.skip, cancel = scan.cancel}
		res, err := hook_admit(root, build(s), decide, &c, {start = time.tick_now(), limit_ns = i64(time.Hour)})
		seen := scan_probe
		scan_probe = {}
		clear_cancel()

		testing.expectf(t, err == (.Cancelled if scan.cancel else .Expired), "%v got %v", scan, err)
		testing.expectf(t, seen.tripped && seen.later == 0, "%v: tripped %v, then %d reads", scan, seen.tripped, seen.later)
		testing.expect(t, !res.applied && c.calls == 0)
		after := tally(root)
		if scan.migrated {
			testing.expectf(t, after.present && after.intake == held && after.events == held && after.checkpoint == before.checkpoint, "%v left %v", scan, after)
		} else {
			testing.expectf(t, after == before, "%v left %v, not %v", scan, after, before)
		}
		// The store reopens and the same request is admitted once.
		again, aerr := hook_admit(root, build(s), decide, &c, {start = time.tick_now(), limit_ns = i64(time.Hour)})
		testing.expectf(t, aerr == .None && again.applied, "%v retry got %v", scan, aerr)
		testing.expect_value(t, tally(root).intake, held + 1)
	}

	@(test)
	a_hook_commit_that_cannot_be_ended_is_never_reported_admitted :: proc(t: ^testing.T) {
		defer clear_fault()
		s := spec("feeda", "scopea", "k1", 1, 1)
		c := Ctx{}
		root := hook_fresh(t)
		set_fault("stuck@commit-hook")
		res, err := admit(root, s, &c)
		clear_fault()
		testing.expect_value(t, err, Error.Storage)
		testing.expect(t, !res.applied && res.receipt == 0)
		after := tally(root)
		testing.expectf(t, after.err == .None && after.intake == 0 && after.keys == 0 && after.events == 0, "left %v", after)
		admit_ok(t, root, s, &c, true, CODE_NEW)
		testing.expect_value(t, tally(root).intake, 1)

		// Durable but reported failed: the fresh read recovers it once.
		root = hook_fresh(t)
		set_fault("lost@commit-hook")
		first := admit_ok(t, root, s, &c, true, CODE_NEW)
		clear_fault()
		testing.expect(t, first.receipt == 1 && first.position == 1)
		admit_ok(t, root, s, &c, false, CODE_DUP)
		testing.expect_value(t, tally(root).intake, 1)
	}

	@(test)
	cancellation_at_every_hook_point_applies_all_or_nothing :: proc(t: ^testing.T) {
		defer clear_fault()
		for point in ([?]string{"hook-migrate", "hook-before", "hook-write"}) {
			root := hook_fresh(t)
			c := Ctx{}
			s := spec("feeda", "scopea", "k1", 1, 1)
			base := tally(root)
			set_fault(fmt.tprintf("cancel@%s", point))
			_, err := admit(root, s, &c)
			clear_fault()
			testing.expectf(t, err == .Cancelled, "%s got %v", point, err)
			after := tally(root)
			testing.expectf(t, after.err == .None && after.intake == 0 && after.keys == 0 && after.events == 0 && after.next_row == base.next_row, "%s left %v", point, after)
			admit_ok(t, root, s, &c, true, CODE_NEW)
		}
		// A request raised before the call is refused before any effect.
		root := hook_fresh(t)
		c := Ctx{}
		s := spec("feeda", "scopea", "k1", 1, 1)
		request_cancel()
		_, early := admit(root, s, &c)
		clear_cancel()
		testing.expect_value(t, early, Error.Cancelled)
		testing.expect_value(t, c.calls, 0)
		testing.expect_value(t, tally(root).present, false)
		// After the commit nothing is undone and the outcome is reported.
		set_fault("cancel@hook-committed")
		res, err := admit(root, s, &c)
		clear_fault()
		testing.expect_value(t, err, Error.None)
		testing.expect(t, res.applied && res.receipt == 1)
		committed := tally(root)
		testing.expect(t, committed.intake == 1 && committed.checkpoint == 1 && committed.events == 1 && committed.cursor == 0)
		admit_ok(t, root, s, &c, false, CODE_DUP)
		// A fail request after the commit changes nothing either.
		other := spec("feedb", "scopeb", "k1", 2, 2)
		set_fault("fail@hook-committed")
		res2, err2 := admit(root, other, &c)
		clear_fault()
		testing.expect(t, err2 == .None && res2.applied && res2.receipt == 2)
	}

	@(private = "file")
	Loss :: struct {
		point:   string,
		repair:  bool,
		alias:   bool,
		stored:  bool,
		intake:  i64,
		keys:    i64,
		events:  i64,
		present: bool,
	}

	// The child writes at the point and exits 86 with its transaction open or
	// just committed. The parent reopens and retries independently.
	@(private = "file")
	lose :: proc(t: ^testing.T, root: string, s: Spec, point: string) {
		pid := posix.fork()
		if pid == 0 {
			posix.setenv("NOKO_EVENTS_FAULT", strings.clone_to_cstring(fmt.tprintf("crash@%s", point), context.temp_allocator), true)
			c := Ctx{}
			_, _ = admit(root, s, &c)
			posix._exit(0)
		}
		testing.expect(t, pid > 0)
		status: i32
		waited := posix.waitpid(pid, &status, {})
		testing.expect_value(t, waited, pid)
		testing.expect(t, posix.WIFEXITED(status))
		testing.expectf(t, posix.WEXITSTATUS(status) == 86, "%s ended with %d", point, posix.WEXITSTATUS(status))
	}

	@(private = "file")
	journal_left :: proc(root: string) -> bool {
		s: posix.stat_t
		path := fmt.tprintf("%s/events.db-journal", root)
		return posix.stat(strings.clone_to_cstring(path, context.temp_allocator), &s) == .OK
	}

	// A cut inside an open transaction leaves a real rollback journal, which a
	// reader refuses. A production writer open then lets SQLite deal with it.
	// SQLite does not treat a never synced journal as hot and keeps it through
	// the open, so one change that is rolled back makes SQLite retire it. No
	// logical operation runs here and the test never touches the file.
	@(private = "file")
	recover :: proc(t: ^testing.T, root: string, point: string) {
		open_cut := point == "hook-migrate" || point == "hook-write" || point == "hook-repair"
		testing.expectf(t, journal_left(root) == open_cut, "%s journal presence", point)
		if open_cut {
			reader: Handle
			rerr := open_handle(&reader, root, "local", .Read)
			testing.expectf(t, rerr == .Unsafe_Store, "%s reader got %v", point, rerr)
			if rerr == .None {
				close_handle(&reader)
			}
			_, ierr := hook_inspect(root, "local")
			testing.expectf(t, ierr == .Unsafe_Store, "%s inspect got %v", point, ierr)
			testing.expectf(t, journal_left(root), "%s reader removed the journal", point)
		}
		h: Handle
		werr := open_handle(&h, root, "local", .Write)
		testing.expectf(t, werr == .None, "%s writer got %v", point, werr)
		if werr != .None {
			return
		}
		if journal_left(root) {
			testing.expect_value(t, sql_execute(h.db, "BEGIN IMMEDIATE"), Error.None)
			testing.expect_value(t, sql_execute(h.db, "UPDATE meta SET next_row=next_row+1 WHERE singleton=1"), Error.None)
			testing.expect_value(t, sql_execute(h.db, "ROLLBACK"), Error.None)
		}
		close_handle(&h)
		testing.expectf(t, !journal_left(root), "%s journal remains after writer recovery", point)
	}

	@(test)
	process_loss_leaves_all_or_nothing_and_a_fresh_retry_resolves :: proc(t: ^testing.T) {
		defer clear_fault()
		cases := [?]Loss {
			{point = "hook-migrate", intake = 0, keys = 0, events = 0, present = false},
			{point = "hook-before", intake = 0, keys = 0, events = 0, present = true},
			{point = "hook-write", intake = 0, keys = 0, events = 0, present = true},
			{point = "hook-committed", intake = 1, keys = 1, events = 1, present = true, stored = true},
		}
		for lc in cases {
			root := hook_fresh(t)
			s := spec("feeda", "scopea", "k1", 1, 1)
			lose(t, root, s, lc.point)
			recover(t, root, lc.point)
			after := tally(root)
			testing.expectf(t, after.err == .None && after.present == lc.present && after.intake == lc.intake && after.keys == lc.keys && after.events == lc.events, "%s left %v", lc.point, after)
			testing.expect_value(t, after.checkpoint, lc.intake)
			testing.expect_value(t, after.cursor if lc.stored else 0, i64(0))
			testing.expect_value(t, hscalar(root, "SELECT count(*) FROM events WHERE phase!=0 OR published!=0"), 0)
			c := Ctx{}
			res := admit_ok(t, root, s, &c, !lc.stored, CODE_DUP if lc.stored else CODE_NEW)
			testing.expect(t, res.receipt == 1 && res.position == 1)
			end := tally(root)
			testing.expect(t, end.intake == 1 && end.keys == 1 && end.events == 1 && end.checkpoint == 1 && end.cursor == 0)
		}
		// Loss while binding a second key keeps the key count.
		root, s := with_alias(t)
		alias := s
		alias.key = "k7"
		lose(t, root, alias, "hook-write")
		recover(t, root, "hook-write")
		testing.expect_value(t, tally(root).keys, 2)
		lose(t, root, alias, "hook-committed")
		recover(t, root, "hook-committed")
		testing.expect_value(t, tally(root).keys, 3)
		c := Ctx{}
		admit_ok(t, root, alias, &c, false, CODE_DUP)
		// Loss during checkpoint repair leaves the lag for the next open.
		raw(t, root, "UPDATE hook_state SET checkpoint=0")
		lose(t, root, s, "hook-repair")
		recover(t, root, "hook-repair")
		lag := tally(root)
		testing.expect(t, lag.err == .None && lag.checkpoint == 0 && lag.intake == 1)
		res := admit_ok(t, root, s, &c, false, CODE_DUP)
		testing.expect(t, res.repaired)
		testing.expect_value(t, tally(root).checkpoint, 1)
		// Loss while admitting a dead letter keeps all or none of its three rows.
		d := dead_spec(spec("feedd", "scoped", "k1", 9, 4))
		lose(t, root, d, "hook-write")
		recover(t, root, "hook-write")
		testing.expect_value(t, hscalar(root, "SELECT count(*) FROM hook_dead"), 0)
		lose(t, root, d, "hook-committed")
		recover(t, root, "hook-committed")
		testing.expect_value(t, hscalar(root, "SELECT count(*) FROM hook_dead"), 1)
		dres := admit_ok(t, root, d, &c, false, CODE_DUP)
		testing.expect(t, dres.dead && dres.receipt == 2)
	}
}
