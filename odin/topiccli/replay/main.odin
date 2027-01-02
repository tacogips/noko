// Replays Quint traces of odin/topiccli/model.qnt against real private stores.
// Each recorded input becomes real argv for the production parser and the
// production dispatcher. Expected values come only from the trace and never
// reach a decision. Admission is a separate typed consumer of the real store.
// Run with RAVEN_RUN_DIR naming the private scratch directory supplied by the
// Raven child runner.
package main

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:sys/posix"
import q "../../../vendor/raven/quint-odin"
import tc ".."
import tp "../../topics"
import store "../../topics/store"
import wb "../../workboard"

UNIT :: 28800 // ticks per model time unit; the 86400 tick snooze cap is 3 units
BOTS := [3]tp.MainBot_ID{0, 42, 43}
BOT_TEXT := [3]string{"0", "42", "43"}
IDS := [3]string{"", "topic:alpha", "topic:beta"}
TITLES := [4]string{"", "日本語", "Beta", "題名3"}
// Index reported for an id outside the two modelled topics.
UNKNOWN_INDEX :: u64(99)
KINDS := [12]string{"Created", "Renamed", "Reordered", "Pinned", "Unpinned", "Paused", "Resumed", "Snoozed", "Settled", "Archived", "Admitted", "Policy_Set"}
// Modelled settings: defaults, local only and one named tag, node and workflow.
SETTINGS :: 3

append_settings :: proc(args: ^[dynamic]string, index: u64) {
	switch index {
	case 1: append(args, "--local-only")
	case 2: append(args, "--allow-delegate-tag", "rust", "--allow-node", "node-a", "--preferred-workflow", "wf")
	}
}

// Placement of a remote candidate named node-a under each modelled setting,
// stated independently of the domain. Local work is eligible under all three.
@(rodata)
REMOTE_PLACEMENT := [SETTINGS]tp.Placement{.Unsupported_Remote, .Node_Excluded, .Unsupported_Remote}

Topic_Obs :: struct {
	present, life, pinned, revision, deadline, last_tick, timed, title, pol: u64,
}

// The same three settings built independently of the parser under test.
setting_value :: proc(index: int) -> (p: tp.Policy) {
	if index == 0 {return}
	p.restrict_nodes = true
	if index == 2 {
		tp.list_add(&p.tags, "rust")
		tp.list_add(&p.nodes, "node-a")
		tp.list_add(&p.workflows, "wf")
	}
	return
}

setting_index :: proc(p: tp.Policy) -> u64 {
	for i in 0 ..< SETTINGS {
		if p == setting_value(i) {return u64(i)}
	}
	return UNKNOWN_INDEX
}

Obs :: struct {
	bot, ord:      u64,
	calls, pgn, pgc: u64,
	order:         [dynamic]u64,
	topic:         [2]Topic_Obs,
	ev:            [2][dynamic]u64, // kind rev arg triples
	rc:            [dynamic]u64, // req topic rev triples
}

Action :: struct {
	op:                                                                  string,
	bot, topic, ktopic, rev, ord, a, b, req, title, consent, cbot, after, limit: u64,
}
Expected :: struct {
	cur, prev: Obs,
	status:    string,
}
Replay_State :: struct {
	dir:     i32,
	path:    string,
	cur:     Obs,
	prev:    Obs,
	status:  string,
	calls:   u64,
	pgn:     u64,
	pgc:     u64,
	started: bool,
}

runs, steps: int

// Harness-owned observation rows live for the whole process and are not part
// of the implementation under test, so they bypass the leak tracker; every
// allocation made by the store, the dispatcher and the pure package stays tracked.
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
	q.require_exact_fields(r, {"op", "bot", "topic", "ktopic", "rev", "ord", "a", "b", "req", "title", "consent", "cbot", "after", "limit"}) or_return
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
	v.consent = num(r, "consent") or_return
	v.cbot = num(r, "cbot") or_return
	v.after = num(r, "after") or_return
	v.limit = num(r, "limit") or_return
	if v.bot < 1 || v.bot > 2 || v.topic < 1 || v.topic > 2 || v.ktopic > 3 || v.title > 3 || v.consent > 5 || v.cbot < 1 || v.cbot > 2 || v.a > 5 || v.b > 5 || v.limit < 1 || v.limit > 3 {
		return {}, bad("input outside model")
	}
	return v, nil
}

decode_obs :: proc(row: q.Record, name: string) -> (m: Obs, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, name)) or_return
	q.require_exact_fields(r, {"bot", "ord", "order", "t", "rc", "calls", "pgn", "pgc"}) or_return
	m.bot = num(r, "bot") or_return
	m.ord = num(r, "ord") or_return
	m.calls = num(r, "calls") or_return
	m.pgn = num(r, "pgn") or_return
	m.pgc = num(r, "pgc") or_return
	order := q.expect_list(q.field_value(r, "order")) or_return
	for x in order {push(&m.order, q.expect_int(x, u64) or_return)}
	ts := q.expect_list(q.field_value(r, "t")) or_return
	if len(ts) != 2 {return {}, bad("expected two topics")}
	for x, i in ts {
		tr := q.expect_record(x) or_return
		q.require_exact_fields(tr, {"present", "life", "pinned", "rev", "dl", "last", "timed", "title", "pol", "ev"}) or_return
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
		mt.pol = num(tr, "pol") or_return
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

scratch_dir :: proc() -> (fd: i32, path: string, ok: bool) {
	base := replay_base()
	if base == nil || len(string(base)) == 0 {return -1, "", false}
	text := fmt.aprintf("%s/tc-replay.%d.%d", base, posix.getpid(), runs, allocator = runtime.heap_allocator())
	cpath := fmt.ctprintf("%s", text)
	if posix.mkdir(cpath, transmute(posix.mode_t)u16(0o700)) != .OK {return -1, "", false}
	fd = i32(posix.open(cpath, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	return fd, text, fd >= 0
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
	m.calls, m.pgn, m.pgc = s.calls, s.pgn, s.pgc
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
		row.pol = setting_index(t.policy)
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
	fd, path, ok := scratch_dir()
	if !ok {return false}
	s.dir, s.path = fd, path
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

// Real argv for one modelled write, with the consent variant of the input.
write_args :: proc(s: ^Replay_State, a: Action, action: string) -> [dynamic]string {
	args := make([dynamic]string, context.temp_allocator)
	append(&args, action, "--store", s.path, "--bot", BOT_TEXT[a.bot], "--topic", IDS[a.topic])
	switch action {
	case "create": append(&args, "--title", TITLES[a.title], "--order", fmt.tprintf("%d", a.ord))
	case "rename": append(&args, "--title", TITLES[a.title])
	case "reorder": append(&args, "--order", fmt.tprintf("%d", a.ord), "--index", fmt.tprintf("%d", a.a))
	case "pin", "unpin": append(&args, "--order", fmt.tprintf("%d", a.ord))
	case "snooze": append(&args, "--until", fmt.tprintf("%d", a.b * UNIT))
	}
	if action == "create" || action == "set-policy" {append_settings(&args, a.a % SETTINGS)}
	profile, target := "local", "local"
	operation := fmt.tprintf("noko.topic.%s", action)
	switch a.consent {
	case 1: profile = "remote"
	case 2: target = "remote"
	case 3: operation = "noko.topic.list"
	}
	append(&args, "--profile", profile, "--target", target, "--operation", operation)
	if a.consent != 4 {append(&args, "--write")}
	if a.consent != 5 {append(&args, "--expected", fmt.tprintf("%d", a.rev))}
	return args
}

// Synthetic ticks reach the typed decision path only here, never through argv.
// Run argv through the production parser and dispatcher. Usage refusals never
// reach the store; every other outcome is one store call.
dispatch :: proc(s: ^Replay_State, args: []string, clock_secs: u64) -> (status: string, o: tc.Outcome) {
	req, usage := tc.parse(args)
	if usage != .None {return "Usage", {}}
	now := tp.Tick(clock_secs)
	buf := make([]u8, tc.OUT_CAP, context.allocator)
	defer delete(buf)
	out := tc.Out{data = buf}
	o = tc.execute(&req, s.dir, now, &out, context.allocator)
	return reason_name(o.reason), o
}

apply_step :: proc(s: ^Replay_State, a: Action) -> bool {
	if !s.started {return false}
	s.prev = clone_obs(s.cur)
	steps += 1
	s.pgn, s.pgc = 0, 0
	if a.op == "reopen" {
		s.status = "Ok"
		return observe(s)
	}
	if a.op == "admit" {
		bot := BOTS[a.bot]
		target := topic_of(a.topic)
		key_topic := target
		if a.ktopic != 0 && a.ktopic != a.topic {key_topic = topic_of(a.ktopic)}
		r := store.admit(s.dir, bot, target, tp.Key{bot, key_topic, tp.Revision(a.rev)}, tp.Request_ID(a.req))
		s.status = reason_name(r.reason)
		return observe(s)
	}
	if a.op == "activity" {
		kt := a.ktopic != 0 ? a.ktopic : a.topic
		cursor := fmt.tprintf("%s/%s/%d", BOT_TEXT[a.cbot], IDS[kt], a.after)
		args := []string{"activity", "--store", s.path, "--bot", BOT_TEXT[a.bot], "--topic", IDS[a.topic], "--cursor", cursor, "--limit", fmt.tprintf("%d", a.limit)}
		status, o := dispatch(s, args, 0)
		s.status = status
		s.calls += u64(o.calls)
		if o.reason == .None && status == "Ok" {
			s.pgn, s.pgc = u64(o.page.n), u64(o.page.cursor)
		}
		return observe(s)
	}
	clock := a.a * UNIT
	args := write_args(s, a, a.op)
	status, o := dispatch(s, args[:], clock)
	s.status = status
	s.calls += u64(o.calls)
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
	ok = q.check_field(diffs, fmt.tprintf("%s.calls", label), want.calls, got.calls) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.pgn", label), want.pgn, got.pgn) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.pgc", label), want.pgc, got.pgc) && ok
	ok = q.check_list(diffs, fmt.tprintf("%s.order", label), want.order[:], got.order[:]) && ok
	for i in 0 ..< 2 {
		ok = q.check_field(diffs, fmt.tprintf("%s.pol%d", label, i + 1), want.topic[i].pol, got.topic[i].pol) && ok
		ok = q.check_field(diffs, fmt.tprintf("%s.topic%d", label, i + 1), want.topic[i], got.topic[i]) && ok
		ok = q.check_list(diffs, fmt.tprintf("%s.ev%d", label, i + 1), want.ev[i][:], got.ev[i][:]) && ok
	}
	ok = q.check_list(diffs, fmt.tprintf("%s.rc", label), want.rc[:], got.rc[:]) && ok
	return ok
}

// Independent public reads of the committed files through the real CLI: list
// order and views, every topic's pages through activity, and receipt state
// through the typed store consumer.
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
		ok = q.check_field(diffs, fmt.tprintf("reads.settings%d", idx), e.cur.topic[idx - 1].pol, setting_index(out[i].policy)) && ok
		if want := e.cur.topic[idx - 1].pol; want < SETTINGS {
			settings := out[i].policy
			local := tp.placement(&settings, tp.Candidate{local = true})
			remote := tp.placement(&settings, tp.Candidate{node = "node-a"})
			ok = q.check_field(diffs, fmt.tprintf("reads.local%d", idx), int(tp.Placement.Eligible), int(local)) && ok
			ok = q.check_field(diffs, fmt.tprintf("reads.remote%d", idx), int(REMOTE_PLACEMENT[want]), int(remote)) && ok
		}
	}
	// The list and show commands render the same views the store returned.
	list_args := []string{"list", "--store", s.path, "--bot", BOT_TEXT[e.cur.bot], "--output", "json"}
	list_req, list_usage := tc.parse(list_args)
	ok = q.check_field(diffs, "reads.cli.list.usage", 0, int(list_usage)) && ok
	if list_usage == .None {
		buf := make([]u8, tc.OUT_CAP, context.allocator)
		defer delete(buf)
		o := tc.Out{data = buf}
		r := tc.execute(&list_req, s.dir, 0, &o, context.allocator)
		ok = q.check_field(diffs, "reads.cli.list.reason", 0, int(r.reason)) && ok
	}
	for idx in 1 ..= 2 {
		if e.cur.topic[idx - 1].present == 0 {continue}
		pages := make([dynamic]u64, context.temp_allocator)
		after := u64(0)
		for _ in 0 ..< 40 {
			cursor := fmt.tprintf("%s/%s/%d", BOT_TEXT[e.cur.bot], IDS[idx], after)
			args := []string{"activity", "--store", s.path, "--bot", BOT_TEXT[e.cur.bot], "--topic", IDS[idx], "--cursor", cursor, "--limit", "2"}
			req, usage := tc.parse(args)
			ok = q.check_field(diffs, fmt.tprintf("reads.activity%d.usage", idx), 0, int(usage)) && ok
			if usage != .None {break}
			buf := make([]u8, tc.OUT_CAP, context.allocator)
			defer delete(buf)
			o := tc.Out{data = buf}
			r := tc.execute(&req, s.dir, 0, &o, context.allocator)
			ok = q.check_field(diffs, fmt.tprintf("reads.history%d.reason", idx), 0, int(r.reason)) && ok
			if r.reason != .None || r.page.n == 0 {break}
			for k in 0 ..< int(r.page.n) {
				ev := r.page.events[k]
				append(&pages, u64(ev.kind), u64(ev.revision), ev.arg)
			}
			after = u64(r.page.cursor)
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
		name = "topiccli", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {return code}
	if runs == 0 || steps == 0 {return 1}
	return 0
}
