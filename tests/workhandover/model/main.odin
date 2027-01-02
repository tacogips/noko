// Replays Quint traces of odin/workboard/handover.qnt against the real public
// handover API on fresh private stores. Expected values come only from the
// trace. Every step builds a real request, signs it with an ephemeral key and
// submits it through the public store. The result is read back from the
// committed files through a fresh handle. Keys are synthetic and deterministic.
// Nothing here uses the network, a provider or user state. Run with
// RAVEN_RUN_DIR naming the private scratch directory of the Raven child runner.
package main

import libc "core:c"
import "core:crypto/ed25519"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:sys/posix"
import q "../../../vendor/raven/quint-odin"
import wb "../../../odin/workboard"
import store "../../../odin/workboard/store"

Mt :: struct {
	bound:                                                        bool,
	owner, worker, reviewer, gen, att, next_att, phase, log, head: u64,
	deliv, finding, acc, acc_by, acc_deliv:                       u64,
}
Model :: struct {
	ver, rev, edit, ext: u64,
	ts:                  string,
	m:                   Mt,
}
Action :: struct {
	op:                                                             string,
	actor, worker, reviewer:                                        u64,
	sver, ssig, sscope, sstore, srev, sgen, satt, shead, sref, sfind: u64,
	pay, fnd:                                                       bool,
}
Expected :: struct {
	cur, prev: Model,
	status:    string,
}
Actor :: struct {
	priv: ed25519.Private_Key,
	key:  wb.Key,
}
// Facts of a task in another topic and the board counters that a handover
// must never touch.
Unrelated :: struct {
	digest:                         wb.Digest,
	tasks, next_task, comments:     u64,
}
Replay_State :: struct {
	dir:            i32,
	handle:         ^store.Store,
	topic, other:   wb.Topic_ID,
	task, bystander: wb.Task_ID,
	actors:         [6]Actor,
	base_ver:       u64,
	base_rev:       u64,
	nonce:          [16]u8,
	seen_nonce:     [16]u8,
	untouched, now: Unrelated,
	changed:        bool,
	cur, prev:      Model,
	status:         string,
	started:        bool,
}

PAYLOAD := []u8{'r', 'e', 'p', 'o', 'r', 't', ' ', 'v', '1', 0, 255}
OTHER_NONCE :: [16]u8{16, 15, 14, 13, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1}

runs, steps: int

bad :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

num :: proc(r: q.Record, field: string) -> (u64, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), u64)
}

flag :: proc(r: q.Record, field: string, limit: u64) -> (v: u64, err: q.Decode_Error) {
	v = num(r, field) or_return
	if v > limit {return 0, bad("flag outside model")}
	return v, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"cur", "prev", "inp", "status"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "actor", "worker", "reviewer", "sver", "ssig", "sscope", "sstore", "srev", "sgen", "satt", "shead", "sref", "sfind", "pay", "fnd"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.actor = flag(r, "actor", 5) or_return
	v.worker = flag(r, "worker", 5) or_return
	v.reviewer = flag(r, "reviewer", 5) or_return
	v.sver = flag(r, "sver", 2) or_return
	v.ssig = flag(r, "ssig", 1) or_return
	v.sscope = flag(r, "sscope", 1) or_return
	v.sstore = flag(r, "sstore", 2) or_return
	v.srev = flag(r, "srev", 1) or_return
	v.sgen = flag(r, "sgen", 1) or_return
	v.satt = flag(r, "satt", 1) or_return
	v.shead = flag(r, "shead", 1) or_return
	v.sref = flag(r, "sref", 1) or_return
	v.sfind = flag(r, "sfind", 1) or_return
	v.pay = q.expect_bool(q.field_value(r, "pay")) or_return
	v.fnd = q.expect_bool(q.field_value(r, "fnd")) or_return
	return v, nil
}

decode_mt :: proc(r: q.Record) -> (m: Mt, err: q.Decode_Error) {
	q.require_exact_fields(r, {"bound", "owner", "worker", "reviewer", "gen", "att", "nextAtt", "phase", "log", "head", "deliv", "finding", "acc", "accBy", "accDeliv"}) or_return
	m.bound = q.expect_bool(q.field_value(r, "bound")) or_return
	m.owner = num(r, "owner") or_return
	m.worker = num(r, "worker") or_return
	m.reviewer = num(r, "reviewer") or_return
	m.gen = num(r, "gen") or_return
	m.att = num(r, "att") or_return
	m.next_att = num(r, "nextAtt") or_return
	m.phase = num(r, "phase") or_return
	m.log = num(r, "log") or_return
	m.head = num(r, "head") or_return
	m.deliv = num(r, "deliv") or_return
	m.finding = num(r, "finding") or_return
	m.acc = num(r, "acc") or_return
	m.acc_by = num(r, "accBy") or_return
	m.acc_deliv = num(r, "accDeliv") or_return
	return m, nil
}

decode_model :: proc(row: q.Record, name: string) -> (m: Model, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, name)) or_return
	q.require_exact_fields(r, {"ver", "rev", "edit", "ts", "ext", "m"}) or_return
	m.ver = num(r, "ver") or_return
	m.rev = num(r, "rev") or_return
	m.edit = num(r, "edit") or_return
	m.ext = num(r, "ext") or_return
	m.ts = q.expect_string(q.field_value(r, "ts")) or_return
	mr := q.expect_record(q.field_value(r, "m")) or_return
	m.m = decode_mt(mr) or_return
	return m, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	e.cur = decode_model(row, "cur") or_return
	e.prev = decode_model(row, "prev") or_return
	e.status = q.expect_string(q.field_value(row, "status")) or_return
	return e, nil
}

// ---- real private stores and ephemeral identities ---------------------------

scratch_dir :: proc() -> (fd: i32, ok: bool) {
	base := replay_base()
	if base == nil || len(string(base)) == 0 {return -1, false}
	path := fmt.ctprintf("%s/wh-replay.%d.%d", base, posix.getpid(), runs)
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

key_index :: proc(s: ^Replay_State, key: wb.Key) -> u64 {
	if key == (wb.Key{}) {return 0}
	for i in 1 ..= 5 {
		if s.actors[i].key == key {return u64(i)}
	}
	return 99
}

read_image :: proc(dir: i32) -> (data: []u8, ok: bool) {
	fd := i32(posix.openat(posix.FD(dir), "board.img", {.NOFOLLOW, .CLOEXEC}))
	if fd < 0 {return nil, true} // no image yet
	defer posix.close(posix.FD(fd))
	st: posix.stat_t
	if posix.fstat(posix.FD(fd), &st) != .OK {return nil, false}
	buf := make([]u8, int(st.st_size))
	n := posix.read(posix.FD(fd), raw_data(buf), libc.size_t(len(buf)))
	if int(n) != len(buf) {
		delete(buf)
		return nil, false
	}
	return buf, true
}

status_name :: proc(st: wb.Status) -> string {
	#partial switch st {
	case .Todo: return "Todo"
	case .In_Progress: return "In_Progress"
	case .Pending_Review: return "Pending_Review"
	case .Done: return "Done"
	}
	return "Other"
}

reason_name :: proc(r: wb.Reason) -> string {
	if r == .None {return "Ok"}
	return fmt.tprintf("%v", r)
}

// One-based position of an entry in the signed history, 99 when absent.
seq_of :: proc(h: ^wb.Handover, id: wb.Digest) -> u64 {
	if id == (wb.Digest{}) {return 0}
	for e, i in h.log {
		if e.id == id {return u64(i + 1)}
	}
	return 99
}

unrelated_facts :: proc(s: ^Replay_State, st: ^wb.State) -> (u: Unrelated, ok: bool) {
	i := wb.find_task(st, s.bystander)
	if i < 0 {return {}, false}
	return Unrelated{wb.task_content(&st.tasks[i]), u64(len(st.tasks)), u64(st.next_task), u64(len(st.comments))}, true
}

// Build the observed model from committed files through a fresh handle.
observe :: proc(s: ^Replay_State) -> bool {
	fresh, why := store.open(s.dir)
	if why != .None {return false}
	defer store.close(fresh)
	st, sw := store.snapshot(fresh)
	if sw != .None {return false}
	defer wb.state_release(&st)
	ti := wb.find_task(&st, s.task)
	if ti < 0 {return false}
	t := &st.tasks[ti]
	h := &st.handover
	m: Model
	m.ver = st.version - s.base_ver
	m.rev = t.revision - s.base_rev
	m.edit = t.edit_version - s.base_ver
	m.ts = status_name(t.status)
	m.m.bound = h.bound
	m.m.next_att = 1
	log := u64(len(h.log))
	m.ext = m.ver - log
	if mi := wb.managed_index(h, s.task); mi >= 0 {
		g := h.tasks[mi]
		x := &m.m
		x.owner, x.worker, x.reviewer = key_index(s, g.owner), key_index(s, g.worker), key_index(s, g.reviewer)
		x.gen, x.att, x.next_att, x.phase = g.generation, g.attempt, h.next_attempt, u64(g.phase) + 1
		x.log, x.head, x.deliv, x.finding = log, seq_of(h, g.head), seq_of(h, g.delivery), g.finding
		for e in h.log {
			r := e.req
			if r.action == .Accept && r.task == s.task && r.generation == g.generation && r.attempt == g.attempt {
				x.acc += 1
				x.acc_by = key_index(s, r.actor)
				x.acc_deliv = seq_of(h, r.ref)
			}
		}
	}
	u, uok := unrelated_facts(s, &st)
	if !uok {return false}
	s.now = u
	s.seen_nonce = h.nonce
	s.cur = m
	return true
}

apply_init :: proc(s: ^Replay_State, a: Action) -> bool {
	if a.op != "init" {return false}
	runs += 1
	if s.handle != nil {store.close(s.handle)}
	if s.dir > 0 {posix.close(posix.FD(s.dir))}
	s^ = {}
	fd, ok := scratch_dir()
	if !ok {return false}
	s.dir = fd
	h, why := store.open(fd)
	if why != .None {return false}
	s.handle = h
	tok, ook: bool
	s.topic, tok = wb.topic_make("topic:handover")
	s.other, ook = wb.topic_make("topic:unrelated")
	if !tok || !ook {return false}
	for i in 1 ..= 5 {
		if !actor_make(&s.actors[i], u8(10 + 40 * (i - 1))) {return false}
	}
	s.nonce = {u8(runs), 0xA5, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16}
	// The bystander task and its comment come first so the handover task is the
	// last edit: its per-task edit version then equals the board base version.
	b := store.apply(h, 0, wb.Create{s.other, .Task, "keep me", 0})
	if b.reason != .None {
		fmt.eprintfln("init: bystander create rejected: %v", b.reason)
		return false
	}
	s.bystander = b.task
	c := store.apply(h, b.version, wb.Add_Comment{s.bystander, "a remark", 0})
	if c.reason != .None {
		fmt.eprintfln("init: bystander comment rejected: %v", c.reason)
		return false
	}
	r := store.apply(h, c.version, wb.Create{s.topic, .Task, "deliver the report", 0})
	if r.reason != .None {
		fmt.eprintfln("init: task create rejected: %v", r.reason)
		return false
	}
	s.task = r.task
	r = store.apply(h, r.version, wb.Set_Status{s.task, .Todo, r.revision})
	if r.reason != .None {
		fmt.eprintfln("init: set todo rejected: %v", r.reason)
		return false
	}
	snap, sw := store.snapshot(h)
	if sw != .None {
		fmt.eprintfln("init: snapshot failed: %v", sw)
		return false
	}
	ti := wb.find_task(&snap, s.task)
	if ti < 0 {
		wb.state_release(&snap)
		fmt.eprintln("init: task missing from snapshot")
		return false
	}
	s.base_ver, s.base_rev = snap.version, snap.tasks[ti].revision
	edit_ok := snap.tasks[ti].edit_version == snap.version
	if !edit_ok {
		fmt.eprintfln("init: edit_version %v != board version %v", snap.tasks[ti].edit_version, snap.version)
	}
	u, ufound := unrelated_facts(s, &snap)
	wb.state_release(&snap)
	if !ufound {fmt.eprintln("init: bystander facts missing")}
	if !edit_ok || !ufound {return false}
	s.untouched = u
	s.status = "Ok"
	s.started = true
	if !observe(s) {
		fmt.eprintln("init: initial observation failed")
		return false
	}
	s.prev = s.cur
	return true
}

action_of :: proc(op: string) -> (wb.Action, bool) {
	switch op {
	case "assign": return .Assign, true
	case "deliver": return .Deliver, true
	case "reject": return .Reject, true
	case "retry": return .Retry, true
	case "supersede": return .Supersede, true
	case "accept": return .Accept, true
	case "reopen": return .Reopen, true
	}
	return .None, false
}

sign :: proc(who: ^Actor, req: ^wb.Request) -> wb.Signature {
	canon := wb.request_canonical(req)
	defer delete(canon)
	sig: wb.Signature
	ed25519.sign(&who.priv, canon, sig[:])
	return sig
}

older :: proc(v: u64) -> u64 {
	return 1 if v == 0 else v - 1
}

// Build the request from freshly committed fences, break the fence the input
// names, sign and submit it through the public store.
submit :: proc(s: ^Replay_State, a: Action, act: wb.Action) -> bool {
	st, why := store.snapshot(s.handle)
	if why != .None {return false}
	defer wb.state_release(&st)
	ti := wb.find_task(&st, s.task)
	if ti < 0 || st.version < 2 {return false}
	dev, ino := store.identity(s.handle)
	req: wb.Request
	req.action, req.topic, req.task, req.actor = act, s.topic, s.task, s.actors[a.actor].key
	req.nonce = s.nonce
	req.device, req.inode, req.version = dev, ino, st.version
	req.revision = st.tasks[ti].revision
	req.content = wb.task_content(&st.tasks[ti])
	if mi := wb.managed_index(&st.handover, s.task); mi >= 0 {
		g := st.handover.tasks[mi]
		req.generation, req.attempt, req.prev = g.generation, g.attempt, g.head
		if act == .Reject || act == .Accept {req.ref = g.delivery}
		if act == .Retry {req.ref_seq = g.finding}
	}
	if act == .Assign || act == .Supersede || act == .Reopen {
		req.worker, req.reviewer = s.actors[a.worker].key, s.actors[a.reviewer].key
	}
	if act == .Deliver && a.pay {req.payload = PAYLOAD}
	if act == .Reject {req.finding = "needs the second table" if a.fnd else "   "}
	outer := st.version
	if a.sver == 1 {
		outer -= 1
		req.version = outer
	}
	if a.sver == 2 {req.version -= 1}
	if a.sscope == 1 {req.topic = s.other}
	if a.sstore == 1 {req.inode += 1}
	if a.sstore == 2 {req.nonce = OTHER_NONCE if st.handover.bound else [16]u8{}}
	if a.srev == 1 {req.revision -= 1}
	if a.sgen == 1 {req.generation = older(req.generation)}
	if a.satt == 1 {req.attempt = older(req.attempt)}
	if a.shead == 1 {req.prev[0] ~= 1}
	if a.sref == 1 {req.ref[0] ~= 1}
	if a.sfind == 1 {req.ref_seq += 1}
	signer := &s.actors[a.actor]
	if a.ssig == 1 {signer = &s.actors[5 if a.actor != 5 else 1]}
	r := store.handover_apply(s.handle, outer, req, sign(signer, &req))
	s.status = reason_name(r.reason)
	// A commit that skips a version is reported through the status field so the
	// divergence names the reason the model expected.
	if r.reason == .None && r.version != st.version + 1 {s.status = "Version_Skew"}
	return true
}

apply_step :: proc(s: ^Replay_State, a: Action) -> bool {
	if !s.started {return false}
	s.prev = s.cur
	before, bok := read_image(s.dir)
	if !bok {return false}
	defer delete(before)
	switch a.op {
	case "restart":
		store.close(s.handle)
		h, why := store.open(s.dir)
		if why != .None {return false}
		s.handle = h
		s.status = "Ok"
	case "retitle":
		st, why := store.snapshot(s.handle)
		if why != .None {return false}
		version := st.version
		wb.state_release(&st)
		r := store.apply(s.handle, version, wb.Retitle{s.task, fmt.tprintf("retitled at %d", version)})
		s.status = reason_name(r.reason)
	case:
		act, known := action_of(a.op)
		if !known || a.actor < 1 {return false}
		if !submit(s, a, act) {return false}
	}
	after, aok := read_image(s.dir)
	if !aok {return false}
	defer delete(after)
	s.changed = string(before) != string(after)
	steps += 1
	if !observe(s) {
		// A committed state that cannot be read back never matches a modeled
		// status; report it through the status field with the cause.
		fmt.eprintfln("step %v: committed state could not be observed after status %v", a.op, s.status)
		s.status = "Unobservable"
	}
	return true
}

// ---- comparison ------------------------------------------------------------

cmp_mt :: proc(diffs: ^[dynamic]q.Field_Diff, label: string, want, got: Mt) -> bool {
	ok := q.check_field(diffs, fmt.tprintf("%s.bound", label), want.bound, got.bound)
	ok = q.check_field(diffs, fmt.tprintf("%s.owner", label), want.owner, got.owner) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.worker", label), want.worker, got.worker) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.reviewer", label), want.reviewer, got.reviewer) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.gen", label), want.gen, got.gen) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.att", label), want.att, got.att) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.nextAtt", label), want.next_att, got.next_att) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.phase", label), want.phase, got.phase) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.log", label), want.log, got.log) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.head", label), want.head, got.head) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.deliv", label), want.deliv, got.deliv) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.finding", label), want.finding, got.finding) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.acc", label), want.acc, got.acc) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.accBy", label), want.acc_by, got.acc_by) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.accDeliv", label), want.acc_deliv, got.acc_deliv) && ok
	return ok
}

cmp_model :: proc(diffs: ^[dynamic]q.Field_Diff, label: string, want, got: Model) -> bool {
	ok := q.check_field(diffs, fmt.tprintf("%s.ver", label), want.ver, got.ver)
	ok = q.check_field(diffs, fmt.tprintf("%s.rev", label), want.rev, got.rev) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.edit", label), want.edit, got.edit) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.ext", label), want.ext, got.ext) && ok
	ok = q.check_field(diffs, fmt.tprintf("%s.ts", label), want.ts, got.ts) && ok
	ok = cmp_mt(diffs, label, want.m, got.m) && ok
	return ok
}

compare :: proc(s: ^Replay_State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "status", e.status, s.status)
	ok = cmp_model(diffs, "cur", e.cur, s.cur) && ok
	ok = cmp_model(diffs, "prev", e.prev, s.prev) && ok
	// The image bytes change exactly when the model says something committed.
	moved := e.status == "Ok" && e.cur != e.prev
	ok = q.check_field(diffs, "image.changed", moved, s.changed) && ok
	// The bound nonce is the one the first assignment signed.
	want_nonce := s.nonce if e.cur.m.bound else [16]u8{}
	ok = q.check_field(diffs, "store.nonce", want_nonce, s.seen_nonce) && ok
	// Rows and counters outside the handover never move.
	ok = q.check_field(diffs, "unrelated.digest", s.untouched.digest, s.now.digest) && ok
	ok = q.check_field(diffs, "unrelated.tasks", s.untouched.tasks, s.now.tasks) && ok
	ok = q.check_field(diffs, "unrelated.next_task", s.untouched.next_task, s.now.next_task) && ok
	ok = q.check_field(diffs, "unrelated.comments", s.untouched.comments, s.now.comments) && ok
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

cleanup :: proc(s: ^Replay_State) {
	if s.handle != nil {store.close(s.handle)}
	if s.dir > 0 {posix.close(posix.FD(s.dir))}
	s^ = {}
}

main :: proc() {
	if code := run_replay(replay_main); code != 0 {os.exit(code)}
}

replay_main :: proc() -> int {
	driver := q.Driver(Replay_State, Expected, Action){
		name = "work-handover", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {return code}
	if runs == 0 || steps == 0 {return 1}
	return 0
}
