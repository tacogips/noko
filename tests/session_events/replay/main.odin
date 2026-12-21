package main

// External consumer and ITF replay runner for odin/runhost/session_events.qnt.
//
// The package imports runhost as an outside caller would. Every step drives
// the production page decisions (acc_init, acc_observe and acc_finish) from
// the decoded inputs alone. Expected observables are decoded once per state
// and are never copied into the actual state. The init state and every step
// compare the same observables, including a probe of the production finish
// decision on a copy of the accumulator, so early publication, an ignored
// latch or an ignored confirmation shows at the step where it happens.
//
// Trace text is untrusted. Every name maps to an enum, every integer is range
// checked and no trace string reaches production or a diagnostic.
//
// Before the replay the runner also exercises the real public operation with
// a tracking allocator. Failures there exit 4. The replay exits 1 on a
// divergence and 3 on a leak or bad free.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:sys/posix"
import q "../../../vendor/raven/quint-odin"
import runhost "../../../odin/runhost"
import rs "../../../odin/runstate"

HEAD :: 5
ID :: 7
MODEL_LIMIT :: 3
MAX_ROWS_IN :: 8
MAX_SERIAL_IN :: 9

STATE_VARS := [?]string{"inp", "started", "failed", "published", "ready", "last", "count", "after", "limit", "nextAfter", "hasMore", "rows"}
INP_FIELDS := [?]string{"op", "after", "limit"}
ROW_FIELDS := [?]string{"rev", "serial", "attempt"}

Op :: enum u8 {
	Init,
	Begin,
	Observe,
	Invalidate,
	Glitch,
	Finish,
}

OP_NAMES := [Op]string {
	.Init       = "init",
	.Begin      = "begin",
	.Observe    = "observe",
	.Invalidate = "invalidate",
	.Glitch     = "glitch",
	.Finish     = "finish",
}

Action :: struct {
	op:           Op,
	after, limit: u64,
}

Row_Obs :: struct {
	rev, serial, attempt: i64,
}

Expected :: struct {
	started, failed, published, ready, has_more:      bool,
	last, count, after, limit, next_after:            i64,
	rows:                                             [MAX_ROWS_IN]Row_Obs,
	n_rows:                                           int,
}

State :: struct {
	acc:       runhost.Page_Acc,
	confirmed: bool,
	page:      runhost.Event_Page,
	published: bool,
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

// The journal alphabet of the model. Revisions 3 and 4 reuse ticket serial 7
// with attempts 1 and 2. Every record carries an event key.
serial_of :: proc(rev: u64) -> u32 {
	return 7 if rev == 3 || rev == 4 else u32(rev)
}

attempt_of :: proc(rev: u64) -> u64 {
	return 2 if rev == 4 else 1
}

record_for :: proc(rev: u64) -> rs.Record {
	ops := [3]rs.Operation{.Dispatch, .Progress, .Complete}
	r := rs.Record {
		revision = rev,
		expected = rev - 1,
	}
	r.event.op = ops[rev % 3]
	r.event.key.ticket.serial = serial_of(rev)
	r.event.key.attempt = attempt_of(rev)
	return r
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (Action, q.Decode_Error) {
	if e := q.require_exact_fields(row, STATE_VARS[:]); e != nil {
		return {}, e
	}
	inp, e_inp := q.expect_record(q.field_value(row, "inp"))
	if e_inp != nil {
		return {}, q.in_field(e_inp, "inp")
	}
	if e := q.require_exact_fields(inp, INP_FIELDS[:]); e != nil {
		return {}, q.in_field(e, "inp")
	}
	name, e_name := q.expect_string(q.field_value(inp, "op"))
	if e_name != nil {
		return {}, q.in_field(e_name, "op")
	}
	after, e_after := ranged(q.field_value(inp, "after"), 0, HEAD, "after outside the model alphabet")
	if e_after != nil {
		return {}, q.in_field(e_after, "after")
	}
	limit, e_limit := ranged(q.field_value(inp, "limit"), 0, MODEL_LIMIT, "limit outside the model alphabet")
	if e_limit != nil {
		return {}, q.in_field(e_limit, "limit")
	}
	op: Op
	found := false
	for text, o in OP_NAMES {
		if text == name {
			op = o
			found = true
		}
	}
	if !found {
		return {}, fault("unknown op")
	}
	if op == .Begin && limit < 1 {
		return {}, fault("begin needs a limit")
	}
	if op != .Begin && (after != 0 || limit != 0) {
		return {}, fault("only begin carries inputs")
	}
	return Action{op, u64(after), u64(limit)}, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	e.started = q.expect_bool(q.field_value(row, "started")) or_return
	e.failed = q.expect_bool(q.field_value(row, "failed")) or_return
	e.published = q.expect_bool(q.field_value(row, "published")) or_return
	e.ready = q.expect_bool(q.field_value(row, "ready")) or_return
	e.has_more = q.expect_bool(q.field_value(row, "hasMore")) or_return
	e.last = ranged(q.field_value(row, "last"), 0, HEAD, "last outside the model alphabet") or_return
	e.count = ranged(q.field_value(row, "count"), 0, MODEL_LIMIT, "count outside the model alphabet") or_return
	e.after = ranged(q.field_value(row, "after"), 0, HEAD, "after outside the model alphabet") or_return
	e.limit = ranged(q.field_value(row, "limit"), 0, MODEL_LIMIT, "limit outside the model alphabet") or_return
	e.next_after = ranged(q.field_value(row, "nextAfter"), 0, HEAD, "nextAfter outside the model alphabet") or_return
	list := q.expect_list(q.field_value(row, "rows")) or_return
	if len(list) > MAX_ROWS_IN {
		return e, fault("too many rows")
	}
	for item, i in list {
		r := q.expect_record(item) or_return
		q.require_exact_fields(r, ROW_FIELDS[:]) or_return
		e.rows[i].rev = ranged(q.field_value(r, "rev"), 2, HEAD, "rev outside the model alphabet") or_return
		e.rows[i].serial = ranged(q.field_value(r, "serial"), 1, MAX_SERIAL_IN, "serial outside the model alphabet") or_return
		e.rows[i].attempt = ranged(q.field_value(r, "attempt"), 1, 2, "attempt outside the model alphabet") or_return
	}
	e.n_rows = len(list)
	return
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != .Init {
		return false
	}
	s^ = State{confirmed = true}
	return true
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	switch a.op {
	case .Init:
		return false
	case .Begin:
		if !runhost.events_args_ok(ID, a.after, a.limit) {
			return false
		}
		s^ = State{confirmed = true}
		runhost.acc_init(&s.acc, a.after, a.limit)
		runhost.acc_observe(&s.acc, 1, nil)
	case .Observe:
		rev := s.acc.last + 1
		rec := record_for(rev)
		runhost.acc_observe(&s.acc, rev, &rec)
	case .Invalidate:
		// A failed final confirmation, a stale receipt or a rebind.
		s.confirmed = false
	case .Glitch:
		// An odd head skips a revision, an even head repeats the last one.
		rev := s.acc.last + 2 if s.acc.last % 2 == 1 else s.acc.last
		rec := record_for(rev)
		runhost.acc_observe(&s.acc, rev, &rec)
	case .Finish:
		page, reason := runhost.acc_finish(&s.acc, ID, HEAD, s.confirmed)
		if reason != .None {
			return false
		}
		s.page = page
		s.published = true
	}
	return true
}

// The rows a caller can see. A published page shows its own rows, otherwise
// the rows accumulated so far.
rows_seen :: proc(s: ^State) -> (rows: []runhost.Event_Row) {
	if s.published {
		return s.page.rows[:s.page.count]
	}
	return s.acc.rows[:s.acc.count]
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	probe := s.acc
	_, reason := runhost.acc_finish(&probe, ID, HEAD, s.confirmed)
	ready := reason == .None && !s.published
	failed := s.acc.failed || !s.confirmed
	ok := q.check_field(diffs, "started", e.started, s.acc.started)
	ok = q.check_field(diffs, "failed", e.failed, failed) && ok
	ok = q.check_field(diffs, "published", e.published, s.published) && ok
	ok = q.check_field(diffs, "ready", e.ready, ready) && ok
	ok = q.check_field(diffs, "last", e.last, i64(s.acc.last)) && ok
	ok = q.check_field(diffs, "count", e.count, i64(s.acc.count)) && ok
	ok = q.check_field(diffs, "after", e.after, i64(s.acc.after)) && ok
	ok = q.check_field(diffs, "limit", e.limit, i64(s.acc.limit)) && ok
	ok = q.check_field(diffs, "nextAfter", e.next_after, i64(s.page.next_after)) && ok
	ok = q.check_field(diffs, "hasMore", e.has_more, s.page.has_more) && ok
	want_id := u64(ID) if s.published else 0
	want_head := u64(HEAD) if s.published else 0
	ok = q.check_field(diffs, "sessionId", i64(want_id), i64(s.page.session_id)) && ok
	ok = q.check_field(diffs, "headRevision", i64(want_head), i64(s.page.head_revision)) && ok
	if s.published {
		ok = q.check_field(diffs, "pageCount", i64(s.acc.count), i64(s.page.count)) && ok
	}
	rows := rows_seen(s)
	ok = q.check_field(diffs, "rowCount", i64(e.n_rows), i64(len(rows))) && ok
	if e.n_rows == len(rows) {
		for k in 0 ..< e.n_rows {
			ok = q.check_field(diffs, "rowRev", e.rows[k].rev, i64(rows[k].revision)) && ok
			ok = q.check_field(diffs, "rowKeyed", true, rows[k].has_key) && ok
			ok = q.check_field(diffs, "rowSerial", e.rows[k].serial, i64(rows[k].serial)) && ok
			ok = q.check_field(diffs, "rowAttempt", e.rows[k].attempt, i64(rows[k].attempt)) && ok
		}
	}
	return ok
}

action_name :: proc(a: Action) -> string {
	return OP_NAMES[a.op]
}

// --- the real public operation -------------------------------------------------

api_fail :: proc(ok: ^bool, what: string) {
	fmt.eprintfln("api check failed: %s", what)
	ok^ = false
}

feed_all :: proc(acc: ^runhost.Page_Acc, head: u64) {
	runhost.acc_observe(acc, 1, nil)
	for rev in u64(2) ..= head {
		rec := record_for(rev)
		runhost.acc_observe(acc, rev, &rec)
	}
}

page_at :: proc(head, after, limit: u64) -> (runhost.Event_Page, bool) {
	acc: runhost.Page_Acc
	runhost.acc_init(&acc, after, limit)
	feed_all(&acc, head)
	page, reason := runhost.acc_finish(&acc, ID, head, true)
	return page, reason == .None
}

// Argument errors and an absent root return a zero page without leaks. The
// durable fixtures are covered by the process checks over real stores.
api_checks :: proc() -> bool {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	context.allocator = mem.tracking_allocator(&track)
	ok := true

	absent := "noko-session-events-absent-root"
	bad := [?]struct {
		id, after, limit: u64,
	}{
		{0, 0, 1},
		{1, rs.MAX_REVISION + 1, 1},
		{1, max(u64), 1},
		{1, 0, 0},
		{1, 0, runhost.SESSION_EVENTS_MAX_LIMIT + 1},
		{1, 0, max(u64)},
	}
	for c in bad {
		page, reason := runhost.session_events(absent, c.id, c.after, c.limit)
		if reason != .Invalid || page != (runhost.Event_Page{}) {
			api_fail(&ok, "an invalid argument must return Invalid and a zero page")
		}
	}
	valid := [?]struct {
		id, after, limit: u64,
	}{
		{1, 0, 1},
		{max(u64), 0, 32},
		{max(u64), rs.MAX_REVISION, runhost.SESSION_EVENTS_MAX_LIMIT},
	}
	for c in valid {
		page, reason := runhost.session_events(absent, c.id, c.after, c.limit)
		if reason == .None || page != (runhost.Event_Page{}) {
			api_fail(&ok, "an absent root must fail with a zero page")
		}
	}
	zero: runhost.Event_Page
	if len(zero.rows) != runhost.SESSION_EVENTS_MAX_LIMIT {
		api_fail(&ok, "the page holds exactly the maximum rows inline")
	}
	if !runhost.events_args_ok(max(u64), rs.MAX_REVISION, runhost.SESSION_EVENTS_MAX_LIMIT) {
		api_fail(&ok, "maximum accepted arguments")
	}

	// Counter extremes through the real decisions.
	p, good := page_at(rs.MAX_REVISION, rs.MAX_REVISION - 1, 64)
	if !good || p.count != 1 || p.rows[0].revision != rs.MAX_REVISION || p.next_after != rs.MAX_REVISION || p.has_more {
		api_fail(&ok, "last page at the maximum head")
	}
	p, good = page_at(rs.MAX_REVISION, rs.MAX_REVISION, 64)
	if !good || p.count != 0 || p.next_after != rs.MAX_REVISION || p.has_more {
		api_fail(&ok, "empty page at the maximum head")
	}
	p, good = page_at(rs.MAX_REVISION, 0, 64)
	if !good || p.count != 64 || p.rows[0].revision != 2 || p.rows[63].revision != 65 || p.next_after != 65 || !p.has_more {
		api_fail(&ok, "first full page")
	}
	p, good = page_at(65, 0, 64)
	if !good || p.count != 64 || p.next_after != 65 || p.has_more {
		api_fail(&ok, "exact full final page has no continuation")
	}
	_, good = page_at(HEAD, HEAD + 1, 2)
	if good {
		api_fail(&ok, "after beyond the head must fail")
	}
	// Contiguous pagination at a fixed head.
	cursor: u64
	want_rev := u64(2)
	for _ in 0 ..< 8 {
		page, fine := page_at(HEAD, cursor, 2)
		if !fine {
			api_fail(&ok, "page in the sequence")
			break
		}
		for i in 0 ..< int(page.count) {
			if page.rows[i].revision != want_rev {
				api_fail(&ok, "pages must be contiguous")
			}
			want_rev += 1
		}
		cursor = page.next_after
		if !page.has_more {
			break
		}
	}
	if want_rev != HEAD + 1 || cursor != HEAD {
		api_fail(&ok, "the sequence must end at the head")
	}

	if len(track.allocation_map) != 0 || len(track.bad_free_array) != 0 {
		fmt.eprintfln("api check memory error: %d leaked allocations, %d bad frees", len(track.allocation_map), len(track.bad_free_array))
		return false
	}
	return ok
}

open_fds :: proc() -> int {
	n := 0
	for fd in 0 ..< 256 {
		if posix.fcntl(posix.FD(fd), .GETFD) != -1 {n += 1}
	}
	return n
}

// Real committed store checks for an outside caller. Mode "ok" prints one
// compact page per request for the black box to compare with its own decode.
// Mode "bad" expects every request to fail with a zero page. Values must stay
// intact after the caller overwrites the root buffer and after repeat reads.
real_store_checks :: proc(root: string, id, head: u64, want_ok: bool) -> bool {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	context.allocator = mem.tracking_allocator(&track)
	ok := true
	fds_before := open_fds()
	buf := make([]u8, len(root))
	copy(buf, root)
	reqs := [?][2]u64{{0, 32}, {0, 1}, {1, 1}, {2, 2}, {head - 1, 1}, {head, 1}, {head, 64}, {0, 64}, {3, 5}}
	pages: [len(reqs)]runhost.Event_Page
	for r, i in reqs {
		page, reason := runhost.session_events(string(buf), id, r[0], r[1])
		if want_ok {
			if reason != .None {api_fail(&ok, "a committed store must read"); continue}
			for k in int(page.count) ..< len(page.rows) {
				if page.rows[k] != (runhost.Event_Row{}) {api_fail(&ok, "unused slots must be zero")}
			}
			if page.session_id != id || page.head_revision != head {api_fail(&ok, "page identity")}
		} else if reason == .None || page != (runhost.Event_Page{}) {
			api_fail(&ok, "a corrupt store must return a zero page")
		}
		pages[i] = page
	}
	for i in 0 ..< len(buf) {buf[i] = 'x'}
	for r, i in reqs {
		again, reason := runhost.session_events(root, id, r[0], r[1])
		if (reason == .None) != want_ok || again != pages[i] {
			api_fail(&ok, "a repeat read must equal the first page and survive buffer overwrite")
		}
		if want_ok {
			storage: [1 << 14]u8
			n, fine := runhost.render_event_page(&pages[i], storage[:])
			if !fine {api_fail(&ok, "format")} else {fmt.print(string(storage[:n]))}
		}
	}
	delete(buf)
	if open_fds() != fds_before {api_fail(&ok, "file descriptors must not leak")}
	if len(track.allocation_map) != 0 || len(track.bad_free_array) != 0 {
		fmt.eprintfln("real store memory error: %d leaked allocations, %d bad frees", len(track.allocation_map), len(track.bad_free_array))
		return false
	}
	return ok
}

main :: proc() {
	if len(os.args) == 6 && os.args[1] == "--real-store" {
		id, a := runhost.canonical_u64(os.args[3])
		head, b := runhost.canonical_u64(os.args[4])
		if !a || !b || head < 2 || (os.args[5] != "ok" && os.args[5] != "bad") {os.exit(2)}
		os.exit(0 if real_store_checks(os.args[2], id, head, os.args[5] == "ok") else 4)
	}
	driver := q.Driver(State, Expected, Action) {
		name            = "sessionevents",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	// Replay first so a mutated decision diverges at the trace. The typed
	// public checks run only after a clean replay.
	code := q.run_cli(driver)
	if code == 0 && !api_checks() {
		code = 4
	}
	os.exit(code)
}
