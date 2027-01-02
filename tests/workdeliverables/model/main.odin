// Replays Quint traces of odin/workdeliverables/deliverables.qnt against the
// real public deliverable store on fresh private boards. Expected values come
// only from the trace. Board moves are real signed handover edits made with
// ephemeral synthetic keys. After every step including init the replay reads
// the board phase and attempt, and under an accepted parent the ordered visible
// rows and the highest committed sequence through a public list call. Nothing
// here uses the network, a provider or user state. Run with RAVEN_RUN_DIR
// naming the private scratch directory of the Raven child runner.
package main

import "core:crypto/ed25519"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import q"../../../vendor/raven/quint-odin"
import wb "../../../odin/workboard"
import wbs "../../../odin/workboard/store"
import wd "../../../odin/workdeliverables"
import wds "../../../odin/workdeliverables/store"

Action :: struct {
	op:                                  string,
	meta, sstale, spay, sver, which, cut: u64,
}

Expected :: struct {
	status:        string,
	phase, att:    u64,
	seq:           u64,
	vis:           string,
}

Actor :: struct {
	priv: ed25519.Private_Key,
	key:  wb.Key,
}

MAX_SEQ :: 64

Replay_State :: struct {
	dir:        i32,
	board:      ^wbs.Store,
	store:      ^wds.Handle,
	topic:      wb.Topic_ID,
	task:       wb.Task_ID,
	actors:     [6]Actor,
	reopened:   int,
	known:      [MAX_SEQ + 1]wd.Digest,
	has:        [MAX_SEQ + 1]bool,
	status:     string,
	// Observation
	phase, att: u64,
	high:       u64,
	vis:        string,
	consistent: bool,
	list_error: wd.Reason,
	bad_sequence: bool,
	started:    bool,
}

PAYLOAD := []u8{'r', 'e', 'p', 'o', 'r', 't', ' ', 'v', '1', 0, 255}
SAME_SIZE := []u8{'r', 'e', 'p', 'o', 'r', 't', ' ', 'v', '2', 0, 255}
NONCE :: [16]u8{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16}

runs, steps: int

bad :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

num :: proc(r: q.Record, field: string) -> (u64, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), u64)
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"cur", "prev", "inp", "status"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "meta", "sstale", "spay", "sver", "which", "cut"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.meta = num(r, "meta") or_return
	v.sstale = num(r, "sstale") or_return
	v.spay = num(r, "spay") or_return
	v.sver = num(r, "sver") or_return
	v.which = num(r, "which") or_return
	v.cut = num(r, "cut") or_return
	if v.meta > 3 || v.sstale > 2 || v.spay > 1 || v.sver > 1 || v.which > 9 || v.cut > 4 {return {}, bad("input outside the model")}
	return v, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	e.status = q.expect_string(q.field_value(row, "status")) or_return
	cur := q.expect_record(q.field_value(row, "cur")) or_return
	q.require_exact_fields(cur, {"b", "rows", "seq"}) or_return
	b := q.expect_record(q.field_value(cur, "b")) or_return
	q.require_exact_fields(b, {"phase", "att", "head"}) or_return
	e.phase = num(b, "phase") or_return
	e.att = num(b, "att") or_return
	head := num(b, "head") or_return
	e.seq = num(cur, "seq") or_return
	rows := q.expect_list(q.field_value(cur, "rows")) or_return
	// The visible rows are those of the current parent, in commit order.
	text := strings.builder_make(a)
	for item in rows {
		r := q.expect_record(item) or_return
		q.require_exact_fields(r, {"seq", "att", "head", "meta"}) or_return
		rs := num(r, "seq") or_return
		ra := num(r, "att") or_return
		rh := num(r, "head") or_return
		if e.phase == 3 && ra == e.att && rh == head {
			fmt.sbprintf(&text, "%d,", rs)
		}
	}
	e.vis = strings.to_string(text)
	return e, nil
}

// ---- real private boards and ephemeral identities -----------------------------

scratch_dir :: proc() -> (fd: i32, ok: bool) {
	base := replay_base()
	if base == nil || len(string(base)) == 0 {return -1, false}
	path := fmt.ctprintf("%s/wd-replay.%d.%d", base, posix.getpid(), runs)
	if posix.mkdir(path, transmute(posix.mode_t)u16(0o700)) != .OK {return -1, false}
	fd = i32(posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	return fd, fd >= 0
}

actor_make :: proc(a: ^Actor, seed: u8) -> bool {
	raw: [32]u8
	for i in 0 ..< 32 {raw[i] = seed + u8(i)}
	if !ed25519.private_key_set_bytes(&a.priv, raw[:]) {return false}
	pub: ed25519.Public_Key
	ed25519.public_key_set_priv(&pub, &a.priv)
	ed25519.public_key_bytes(&pub, a.key[:])
	return true
}

signed_step :: proc(s: ^Replay_State, who: int, action: wb.Action, worker, reviewer: int, payload: []u8) -> bool {
	st, why := wbs.snapshot(s.board)
	if why != .None {return false}
	defer wb.state_release(&st)
	ti := wb.find_task(&st, s.task)
	if ti < 0 {return false}
	dev, ino := wbs.identity(s.board)
	req: wb.Request
	req.action, req.topic, req.task, req.actor = action, s.topic, s.task, s.actors[who].key
	req.nonce = NONCE
	req.device, req.inode, req.version = dev, ino, st.version
	req.revision = st.tasks[ti].revision
	req.content = wb.task_content(&st.tasks[ti])
	if mi := wb.managed_index(&st.handover, s.task); mi >= 0 {
		m := st.handover.tasks[mi]
		req.generation, req.attempt, req.prev = m.generation, m.attempt, m.head
		if action == .Accept {req.ref = m.delivery}
	}
	if worker > 0 {req.worker = s.actors[worker].key}
	if reviewer > 0 {req.reviewer = s.actors[reviewer].key}
	req.payload = payload
	canon := wb.request_canonical(&req)
	defer delete(canon)
	sig: wb.Signature
	ed25519.sign(&s.actors[who].priv, canon, sig[:])
	return wbs.handover_apply(s.board, st.version, req, sig).reason == .None
}

board_version :: proc(s: ^Replay_State) -> u64 {
	st, why := wbs.snapshot(s.board)
	if why != .None {return 0}
	defer wb.state_release(&st)
	return st.version
}

// The fence a signer would read from handover inspection. An unmanaged or
// undelivered task gets fixed nonzero placeholders.
current_fence :: proc(s: ^Replay_State) -> wd.Fence {
	f := wd.Fence{topic = s.topic, task = s.task, generation = 1, attempt = 1, delivery = wd.Digest{0 = 7}, accept = wd.Digest{0 = 8}}
	st, why := wbs.snapshot(s.board)
	if why != .None {return f}
	defer wb.state_release(&st)
	ti := wb.find_task(&st, s.task)
	if ti >= 0 {f.revision = st.tasks[ti].revision}
	if mi := wb.managed_index(&st.handover, s.task); mi >= 0 {
		m := st.handover.tasks[mi]
		f.generation, f.attempt, f.accept = m.generation, m.attempt, m.head
		if m.delivery != (wb.Digest{}) {f.delivery = m.delivery}
	}
	return f
}

meta_for :: proc(m: u64) -> []u8 {
	if m == 0 {return transmute([]u8)string(`{"kind":"localOnly"}`)}
	text := fmt.aprintf("%s%d%s", `{"kind":"localOnly","localOnly":{"kind":"scratch","path":"/p`, m, `"}}`)
	return transmute([]u8)text
}

// Observe the board and, under an accepted parent, the public list.
observe :: proc(s: ^Replay_State) -> bool {
	st, why := wbs.snapshot(s.board)
	if why != .None {return false}
	s.phase, s.att, s.high, s.vis, s.consistent, s.list_error = 0, 0, 0, "", true, .None
	if mi := wb.managed_index(&st.handover, s.task); mi >= 0 {
		m := st.handover.tasks[mi]
		s.att = m.attempt
		s.phase = phase_code(m.phase)
	}
	wb.state_release(&st)
	if s.phase != 3 {return true}
	r := wds.list(s.store, wds.List_Request{fence = current_fence(s), limit = wd.MAX_PAGE})
	defer wds.list_release(&r, context.allocator)
	s.list_error = r.reason
	if s.list_error != .None {return true}
	s.high = r.high
	// The driver compares this observation before resetting its step scratch.
	text, alloc_err := strings.builder_make(context.temp_allocator)
	if alloc_err != nil {return false}
	for it in r.items {
		if _, err := strings.write_u64(&text, it.seq); err != nil {return false}
		if _, err := strings.write_byte(&text, ','); err != nil {return false}
		if it.seq == 0 || it.seq > MAX_SEQ {
			s.consistent = false
			continue
		}
		if s.has[it.seq] && s.known[it.seq] != it.id {s.consistent = false}
		s.has[it.seq], s.known[it.seq] = true, it.id
	}
	s.vis = strings.to_string(text)
	return true
}

apply_init :: proc(s: ^Replay_State, a: Action) -> bool {
	runs += 1
	fd, ok := scratch_dir()
	if !ok {return false}
	s.dir = fd
	b, why := wbs.open(fd)
	if why != .None {return false}
	s.board = b
	topic, tok := wb.topic_make("topic:replay")
	if !tok {return false}
	s.topic = topic
	r := wbs.apply(b, 0, wb.Create{topic, .Task, "ship the report", 0})
	if r.reason != .None {return false}
	s.task = r.task
	r = wbs.apply(b, r.version, wb.Set_Status{s.task, .Todo, r.revision})
	if r.reason != .None {return false}
	for i in 1 ..= 5 {
		if !actor_make(&s.actors[i], u8(10 + 40 * i)) {return false}
	}
	h, dwhy := wds.open(fd)
	if dwhy != .None {return false}
	s.store = h
	s.status, s.started = "Ok", true
	return observe(s)
}

status_of :: proc(r: wd.Reason) -> string {
	if r == .None {return "Ok"}
	return fmt.tprintf("%v", r)
}

apply_step :: proc(s: ^Replay_State, a: Action) -> bool {
	if !s.started {return false}
	steps += 1
	s.bad_sequence = false
	switch a.op {
	case "assign":
		s.status = "Ok" if signed_step(s, 1, .Assign, 2, 3, nil) else "Illegal"
	case "deliver":
		s.status = "Ok" if signed_step(s, 2 if s.reopened % 2 == 0 else 4, .Deliver, 0, 0, PAYLOAD) else "Illegal"
	case "accept":
		s.status = "Ok" if signed_step(s, 3 if s.reopened % 2 == 0 else 5, .Accept, 0, 0, nil) else "Illegal"
	case "reopen":
		next := s.reopened + 1
		w, rv := 4, 5
		if next % 2 == 0 {w, rv = 2, 3}
		if signed_step(s, 1, .Reopen, w, rv, nil) {
			s.reopened = next
			s.status = "Ok"
		} else {
			s.status = "Illegal"
		}
	case "restart":
		wds.close(s.store)
		wbs.close(s.board)
		b, bwhy := wbs.open(s.dir)
		if bwhy != .None {return false}
		s.board = b
		h, why := wds.open(s.dir)
		if why != .None {return false}
		s.store = h
		s.status = "Ok"
	case "record":
		meta := meta_for(a.meta)
		defer if a.meta != 0 {delete(meta)}
		f := current_fence(s)
		if a.sstale == 1 {f.attempt += 1}
		if a.sstale == 2 {f.accept[0] ~= 1}
		exp := board_version(s)
		if a.sver == 1 {exp -= 1}
		s.store.cut = int(a.cut)
		r := wds.record(s.store, wds.Record_Request{fence = f, expected_version = exp, meta = meta, payload = SAME_SIZE if a.spay == 1 else PAYLOAD})
		s.store.cut = 0
		s.status = status_of(r.reason)
		s.bad_sequence = r.reason == .None && (r.seq == 0 || r.seq > MAX_SEQ)
	case "list":
		f := current_fence(s)
		if a.sstale == 1 {f.attempt += 1}
		if a.sstale == 2 {f.accept[0] ~= 1}
		r := wds.list(s.store, wds.List_Request{fence = f, limit = wd.MAX_PAGE})
		s.status = status_of(r.reason)
		wds.list_release(&r, context.allocator)
	case "verify":
		f := current_fence(s)
		if a.sstale == 1 {f.attempt += 1}
		if a.sstale == 2 {f.accept[0] ~= 1}
		id := wd.Digest{0 = 0xde, 1 = 0xad}
		if a.which >= 1 && a.which <= MAX_SEQ && s.has[a.which] {id = s.known[a.which]}
		r := wds.verify(s.store, wds.Verify_Request{fence = f, id = id})
		s.status = status_of(r.reason)
		wds.verify_release(&r, context.allocator)
	case: return false
	}
	return observe(s)
}

compare :: proc(s: ^Replay_State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	// A returned phase never occurs in the model.
	ok := q.check_field(diffs, "status", e.status, s.status)
	ok = q.check_field(diffs, "phase", e.phase, s.phase) && ok
	ok = q.check_field(diffs, "att", e.att, s.att) && ok
	want_seq := e.seq if e.phase == 3 else 0
	ok = q.check_field(diffs, "seq", want_seq, s.high) && ok
	ok = q.check_field(diffs, "invalid record sequence", false, s.bad_sequence) && ok
	ok = q.check_field(diffs, "list observation", "Ok", status_of(s.list_error)) && ok
	ok = q.check_field(diffs, "visible", e.vis, s.vis) && ok
	ok = q.check_field(diffs, "ids", true, s.consistent) && ok
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

cleanup :: proc(s: ^Replay_State) {
	if s.store != nil {wds.close(s.store)}
	if s.board != nil {wbs.close(s.board)}
	if s.dir > 0 {posix.close(posix.FD(s.dir))}
	s^ = {}
}

phase_code :: proc(phase: wb.Phase) -> u64 {
	switch phase {
	case .Active: return 1
	case .Pending: return 2
	case .Accepted: return 3
	case .Returned: return 4
	case .Suspended: return 5
	case .Interrupted: return 6
	case .Cancelled: return 7
	}
	unreachable()
}

main :: proc() {
	if code := run_replay(replay_main); code != 0 {os.exit(code)}
}

replay_main :: proc() -> int {
	phases := [?]wb.Phase{.Active, .Pending, .Accepted, .Returned, .Suspended, .Interrupted, .Cancelled}
	for phase, i in phases {
		if phase_code(phase) != u64(i + 1) {return 1}
	}
	driver := q.Driver(Replay_State, Expected, Action){
		name = "work-deliverables", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {return code}
	if runs == 0 {return 1}
	if steps == 0 {
		prefix := os.get_env("NOKO_TEST_REPLAY_PREFIX", context.temp_allocator) == "1"
		if !prefix || len(os.args) != 2 || runs != 1 {return 1}
	}
	return 0
}
