// Replays Quint traces of odin/topics/model.qnt against real on-disk stores.
// Expected values come only from the trace; the implementation is driven with
// typed commands through the public store API and its results are read back from
// the committed files and through fresh public reads. Run with RAVEN_RUN_DIR
// naming the private scratch directory supplied by the Raven child runner.
package main

import "core:fmt"
import "core:mem"
import "base:runtime"
import "core:os"
import "core:sys/posix"
import q "../../../vendor/raven/quint-odin"
import wb "../../workboard"
import tp ".."
import store "../store"

UNIT :: 28800 // ticks per model time unit; the 86400 tick snooze cap is 3 units
BOTS := [3]tp.MainBot_ID{0, 42, 43}
IDS := [3]string{"", "topic:alpha", "topic:beta"}
TITLES := [4]string{"", "日本語", "Beta", "題名3"}
// Index reported for an id outside the two modelled topics.
UNKNOWN_INDEX :: u64(99)
KINDS := [11]string{"Created", "Renamed", "Reordered", "Pinned", "Unpinned", "Paused", "Resumed", "Snoozed", "Settled", "Archived", "Admitted"}

// One modelled topic. Flags are 0 or 1, deadline and last_tick are ticks and
// title is an index into TITLES.
Topic_Obs :: struct {
	present, life, pinned, revision, deadline, last_tick, timed, title: u64,
}

Obs :: struct {
	bot, ord: u64,
	order:    [dynamic]u64,
	topic:    [2]Topic_Obs,
	ev:       [2][dynamic]u64, // kind rev arg triples
	rc:       [dynamic]u64, // req topic rev triples
}

Action :: struct {
	op:                                                       string,
	bot, topic, ktopic, rev, ord, a, b, req, title, cut: u64,
}
Expected :: struct {
	cur, prev: Obs,
	status:    string,
}
Replay_State :: struct {
	dir:     i32,
	cur:     Obs,
	prev:    Obs,
	status:  string,
	started: bool,
}

runs, steps: int

// Harness-owned observation rows live for the whole process and are not part
// of the implementation under test, so they bypass the leak tracker; every
// allocation made by the store and the pure package stays tracked.
push :: proc(d: ^[dynamic]u64, v: ..u64) {
	if d.allocator.procedure == nil {d.allocator = runtime.heap_allocator()}
	append(d, ..v)
}

bad :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

num :: proc(r: q.Record, field: string) -> (u64, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), u64)
}

kind_index :: proc(name: string) -> (u64, bool) {
	for k, i in KINDS {
		if k == name {return u64(i), true}
	}
	return 0, false
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"cur", "prev", "inp", "status"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "bot", "topic", "ktopic", "rev", "ord", "a", "b", "req", "title", "cut"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.bot = num(r, "bot") or_return
	v.topic = num(r, "topic") or_return
	v.ktopic = num(r, "ktopic") or_return
	v.rev = num(r, "rev") or_return
	v.ord = num(r, "ord") or_return
	v.a = num(r, "a") or_return
	v.b = num(r, "b") or_return
	v.req = num(r, "req") or_return
	v.title = num(r, "title") or_return
	v.cut = num(r, "cut") or_return
	if v.bot < 1 || v.bot > 2 || v.topic < 1 || v.topic > 2 || v.ktopic > 3 || v.title > 3 || v.cut > 7 || v.a > 5 || v.b > 5 {
		return {}, bad("input outside model")
	}
	return v, nil
}

decode_obs :: proc(row: q.Record, name: string) -> (m: Obs, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, name)) or_return
	q.require_exact_fields(r, {"bot", "ord", "order", "t", "rc"}) or_return
	m.bot = num(r, "bot") or_return
	m.ord = num(r, "ord") or_return
	order := q.expect_list(q.field_value(r, "order")) or_return
	for x in order {push(&m.order,q.expect_int(x, u64) or_return)}
	ts := q.expect_list(q.field_value(r, "t")) or_return
	if len(ts) != 2 {return {}, bad("expected two topics")}
	for x, i in ts {
		tr := q.expect_record(x) or_return
		q.require_exact_fields(tr, {"present", "life", "pinned", "rev", "dl", "last", "timed", "title", "ev"}) or_return
		present := q.expect_bool(q.field_value(tr, "present")) or_return
		pinned := q.expect_bool(q.field_value(tr, "pinned")) or_return
		timed := q.expect_bool(q.field_value(tr, "timed")) or_return
		mt := &m.topic[i]
		mt.present = present ? 1 : 0
		mt.life = num(tr, "life") or_return
		mt.pinned = pinned ? 1 : 0
		mt.revision = num(tr, "rev") or_return
		mt.deadline = num(tr, "dl") or_return
		mt.last_tick = num(tr, "last") or_return
		mt.timed = timed ? 1 : 0
		mt.title = num(tr, "title") or_return
		evs := q.expect_list(q.field_value(tr, "ev")) or_return
		for e in evs {
			er := q.expect_record(e) or_return
			q.require_exact_fields(er, {"kind", "rev", "arg"}) or_return
			kind := q.expect_string(q.field_value(er, "kind")) or_return
			ki, kok := kind_index(kind)
			if !kok {return {}, bad("unknown event kind")}
			arg := num(er, "arg") or_return
			// Snooze deadline and resume clock are model units.
			if kind == "Snoozed" || kind == "Resumed" {arg *= UNIT}
			push(&m.ev[i], ki, num(er, "rev") or_return, arg)
		}
		mt.deadline *= UNIT
		mt.last_tick *= UNIT
	}
	rcs := q.expect_list(q.field_value(r, "rc")) or_return
	for x in rcs {
		rr := q.expect_record(x) or_return
		q.require_exact_fields(rr, {"req", "topic", "rev"}) or_return
		push(&m.rc, num(rr, "req") or_return, num(rr, "topic") or_return, num(rr, "rev") or_return)
	}
	return m, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	e.cur = decode_obs(row, "cur") or_return
	e.prev = decode_obs(row, "prev") or_return
	e.status = q.expect_string(q.field_value(row, "status")) or_return
	return e, nil
}

scratch_dir :: proc() -> (fd: i32, ok: bool) {
	base := replay_base()
	if base == nil || len(string(base)) == 0 {return -1, false}
	path := fmt.ctprintf("%s/tp-replay.%d.%d", base, posix.getpid(), runs)
	if posix.mkdir(path, transmute(posix.mode_t)u16(0o700)) != .OK {return -1, false}
	fd = i32(posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	return fd, fd >= 0
}

topic_of :: proc(index: u64) -> tp.Topic_ID {
	t, _ := wb.topic_make(IDS[index])
	return t
}

index_of :: proc(id: tp.Topic_ID) -> u64 {
	for i in 1 ..= 2 {
		if topic_of(u64(i)) == id {return u64(i)}
	}
	return UNKNOWN_INDEX
}

// Whole committed image bytes through the public decoder.
load_image :: proc(dir: i32) -> (st: ^tp.State, ok: bool) {
	fd := i32(posix.openat(posix.FD(dir), store.IMAGE_NAME, {.NOFOLLOW, .CLOEXEC}))
	if fd < 0 {
		s, sok := tp.state_new(context.allocator)
		return s, sok
	}
	defer posix.close(posix.FD(fd))
	buf: [dynamic]u8
	defer delete(buf)
	chunk: [4096]u8
	for {
		n := posix.read(posix.FD(fd), &chunk[0], len(chunk))
		if n < 0 {return nil, false}
		if n == 0 {break}
		append(&buf, ..chunk[:int(n)])
	}
	s, why := store.decode(buf[:], context.allocator)
	return s, why == .None
}

observe :: proc(s: ^Replay_State) -> bool {
	st, ok := load_image(s.dir)
	if !ok {return false}
	defer tp.state_free(st)
	m: Obs
	m.bot = UNKNOWN_INDEX
	for b in 0 ..= 2 {
		if st.bot == BOTS[b] {m.bot = u64(b)}
	}
	m.ord = u64(st.order)
	for i in 0 ..< int(st.n_topics) {
		t := &st.topics[i]
		idx := index_of(t.id)
		if idx == UNKNOWN_INDEX {return false}
		push(&m.order, idx)
		row := &m.topic[idx - 1]
		row.present = 1
		row.life = u64(t.life)
		row.pinned = t.pinned ? 1 : 0
		row.revision = u64(t.revision)
		row.deadline = u64(t.deadline)
		row.last_tick = u64(t.last_tick)
		row.timed = t.timed ? 1 : 0
		row.title = UNKNOWN_INDEX
		for k in 1 ..= 3 {
			if TITLES[k] == string(t.title[:t.title_n]) {row.title = u64(k)}
		}
		for k in 0 ..< int(t.n_events) {
			e := t.events[k]
			push(&m.ev[idx - 1], u64(e.kind), u64(e.revision), e.arg)
		}
	}
	for k in 0 ..< int(st.n_receipts) {
		push(&m.rc, u64(st.receipts[k].request), index_of(st.receipts[k].topic), u64(st.receipts[k].revision))
	}
	s.cur = m
	return true
}

apply_init :: proc(s: ^Replay_State, a: Action) -> bool {
	if a.op != "init" {return false}
	runs += 1
	if s.dir > 0 {posix.close(posix.FD(s.dir))}
	s^ = {}
	fd, ok := scratch_dir()
	if !ok {return false}
	s.dir = fd
	s.status = "Ok"
	s.started = true
	if !observe(s) {return false}
	s.prev = clone_obs(s.cur)
	return true
}

reason_name :: proc(r: tp.Reason) -> string {
	if r == .None {return "Ok"}
	return fmt.tprintf("%v", r)
}

apply_step :: proc(s: ^Replay_State, a: Action) -> bool {
	if !s.started {return false}
	s.prev = clone_obs(s.cur)
	steps += 1
	if a.op == "reopen" {
		s.status = "Ok"
		return observe(s)
	}
	bot := BOTS[a.bot]
	target := topic_of(a.topic)
	key_topic := target
	if a.ktopic != 0 && a.ktopic != a.topic {key_topic = topic_of(a.ktopic)}
	opts := store.Options{cut = int(a.cut)}
	key := tp.Key{bot, key_topic, tp.Revision(a.rev)}
	if a.op == "admit" {
		r := store.admit(s.dir, bot, target, key, tp.Request_ID(a.req), context.allocator, opts)
		s.status = reason_name(r.reason)
		return observe(s)
	}
	op: tp.Op
	switch a.op {
	case "create":
		key = tp.Key{bot, target, tp.Revision(a.rev)}
		op = tp.Create{title = TITLES[a.title]}
	case "rename": op = tp.Rename{TITLES[a.title]}
	case "reorder": op = tp.Reorder{u8(a.a)}
	case "pin": op = tp.Pin{}
	case "unpin": op = tp.Unpin{}
	case "pause": op = tp.Pause{}
	case "resume": op = tp.Resume{now = tp.Tick(a.a * UNIT)}
	case "snooze": op = tp.Snooze{now = tp.Tick(a.a * UNIT), until = tp.Tick(a.b * UNIT)}
	case "settle": op = tp.Settle{}
	case "archive": op = tp.Archive{}
	case: return false
	}
	r := store.apply(s.dir, tp.Command{bot = bot, target = target, key = key, order = tp.Order_Version(a.ord), op = op}, context.allocator, opts)
	s.status = reason_name(r.reason)
	return observe(s)
}

clone_obs :: proc(o: Obs) -> (c: Obs) {
	c = o
	c.order = nil;c.rc = nil;c.ev = {}
	push(&c.order, ..o.order[:])
	push(&c.rc, ..o.rc[:])
	for i in 0 ..< 2 {push(&c.ev[i], ..o.ev[i][:])}
	return
}

cmp_obs :: proc(diffs: ^[dynamic]q.Field_Diff, label: string, want, got: Obs) -> bool {
	ok := q.check_field(diffs, fmt.tprintf("%s.bot", label), want.bot, got.bot)
	ok = q.check_field(diffs, fmt.tprintf("%s.ord", label), want.ord, got.ord) && ok
	ok = q.check_list(diffs, fmt.tprintf("%s.order", label), want.order[:], got.order[:]) && ok
	for i in 0 ..< 2 {
		ok = q.check_field(diffs, fmt.tprintf("%s.topic%d", label, i + 1), want.topic[i], got.topic[i]) && ok
		ok = q.check_list(diffs, fmt.tprintf("%s.ev%d", label, i + 1), want.ev[i][:], got.ev[i][:]) && ok
	}
	ok = q.check_list(diffs, fmt.tprintf("%s.rc", label), want.rc[:], got.rc[:]) && ok
	return ok
}

// Independent public reads of the committed files: list order, lifecycle,
// cursor pages of every topic's history and the state of every receipt.
compare_reads :: proc(s: ^Replay_State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := true
	if e.cur.bot == 0 {return ok}
	bot := BOTS[e.cur.bot]
	out: [tp.MAX_TOPICS]tp.View
	n, why := store.list(s.dir, bot, &out)
	ok = q.check_field(diffs, "reads.list.reason", 0, int(why)) && ok
	got_order := make([dynamic]u64, context.temp_allocator)
	for i in 0 ..< n {append(&got_order, index_of(out[i].id))}
	ok = q.check_list(diffs, "reads.order", e.cur.order[:], got_order[:]) && ok
	for i in 0 ..< n {
		idx := index_of(out[i].id)
		ok = q.check_field(diffs, fmt.tprintf("reads.revision%d", idx), e.cur.topic[idx - 1].revision, u64(out[i].revision)) && ok
		ok = q.check_field(diffs, fmt.tprintf("reads.life%d", idx), e.cur.topic[idx - 1].life, u64(out[i].life)) && ok
	}
	for idx in 1 ..= 2 {
		if e.cur.topic[idx - 1].present == 0 {continue}
		id := topic_of(u64(idx))
		pages := make([dynamic]u64, context.temp_allocator)
		after := tp.Sequence(0)
		for _ in 0 ..< 40 {
			p := store.history(s.dir, id, tp.Cursor{bot, id, after}, 2)
			ok = q.check_field(diffs, fmt.tprintf("reads.history%d.reason", idx), 0, int(p.reason)) && ok
			if p.reason != .None || p.n == 0 {break}
			for k in 0 ..< int(p.n) {append(&pages, u64(p.events[k].kind), u64(p.events[k].revision), p.events[k].arg)}
			after = p.cursor
		}
		ok = q.check_list(diffs, fmt.tprintf("reads.ev%d", idx), e.cur.ev[idx - 1][:], pages[:]) && ok
	}
	for k := 0; k + 2 < len(e.cur.rc); k += 3 {
		req, top, rev := e.cur.rc[k], e.cur.rc[k + 1], e.cur.rc[k + 2]
		id := topic_of(top)
		rs, rwhy := store.receipt(s.dir, bot, id, tp.Key{bot, id, tp.Revision(rev)}, tp.Request_ID(req))
		want := tp.Receipt_State.Current if e.cur.topic[top - 1].revision == rev else tp.Receipt_State.Revoked
		ok = q.check_field(diffs, fmt.tprintf("reads.receipt%d", req), int(want), int(rs)) && ok
		ok = q.check_field(diffs, fmt.tprintf("reads.receipt%d.reason", req), 0, int(rwhy)) && ok
	}
	return ok
}

compare :: proc(s: ^Replay_State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "status", e.status, s.status)
	ok = cmp_obs(diffs, "cur", e.cur, s.cur) && ok
	ok = cmp_obs(diffs, "prev", e.prev, s.prev) && ok
	ok = compare_reads(s, e, diffs) && ok
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

cleanup :: proc(s: ^Replay_State) {
	if s.dir > 0 {posix.close(posix.FD(s.dir))}
	s^ = {}
}

main :: proc() {
	if code := run_replay(replay_main); code != 0 {os.exit(code)}
}

replay_main :: proc() -> int {
	driver := q.Driver(Replay_State, Expected, Action){
		name = "topics", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {return code}
	if runs == 0 || steps == 0 {return 1}
	return 0
}
