// Public-API consumer of the R5 task handover in a separate package. Every case
// uses real private directories under the scratch root given as the first
// argument and fresh store handles after each step. Keys are synthetic and
// deterministic. Nothing here uses the network, a provider or user state.
package main

import libc "core:c"
import "core:crypto/ed25519"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:sys/posix"
import wb "../../../odin/workboard"
import store "../../../odin/workboard/store"

root: string
cases: int
passes: int

check :: proc(ok: bool, name: string, loc := #caller_location) {
	passes += 1
	if !ok {
		fmt.eprintln("workhandover consumer failed:", name, "line", loc.line)
		os.exit(1)
	}
}

expect :: proc(r: wb.Result, want: wb.Reason, name: string, loc := #caller_location) {
	passes += 1
	if r.reason != want {
		fmt.eprintln("workhandover consumer failed:", name, "got", r.reason, "want", want, "line", loc.line)
		os.exit(1)
	}
}

Actor :: struct {
	priv: ed25519.Private_Key,
	key:  wb.Key,
}

actor_make :: proc(seed: u8) -> Actor {
	a: Actor
	raw: [32]u8
	for i in 0 ..< 32 {raw[i] = seed + u8(i)}
	check(ed25519.private_key_set_bytes(&a.priv, raw[:]), "private key")
	pub: ed25519.Public_Key
	ed25519.public_key_set_priv(&pub, &a.priv)
	ed25519.public_key_bytes(&pub, a.key[:])
	return a
}

NONCE :: [16]u8{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16}

fresh_dir :: proc(name: string) -> i32 {
	cases += 1
	path := fmt.ctprintf("%s/%s", root, name)
	check(posix.mkdir(path, transmute(posix.mode_t)u16(0o700)) == .OK, "mkdir")
	fd := i32(posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	check(fd >= 0, "open dir")
	return fd
}

write_file :: proc(dir: i32, name: cstring, data: []u8) {
	fd := i32(posix.openat(posix.FD(dir), name, {.CREAT, .TRUNC, .WRONLY, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600)))
	check(fd >= 0, "write open")
	n := posix.write(posix.FD(fd), raw_data(data), libc.size_t(len(data)))
	check(int(n) == len(data), "write")
	check(posix.fchmod(posix.FD(fd), transmute(posix.mode_t)u16(0o600)) == .OK, "chmod")
	posix.close(posix.FD(fd))
}

read_image :: proc(dir: i32) -> []u8 {
	fd := i32(posix.openat(posix.FD(dir), "board.img", {.NOFOLLOW, .CLOEXEC}))
	check(fd >= 0, "read open")
	defer posix.close(posix.FD(fd))
	st: posix.stat_t
	check(posix.fstat(posix.FD(fd), &st) == .OK, "fstat")
	buf := make([]u8, int(st.st_size))
	n := posix.read(posix.FD(fd), raw_data(buf), libc.size_t(len(buf)))
	check(int(n) == len(buf), "read")
	return buf
}

Env :: struct {
	dir:    i32,
	h:      ^store.Store,
	topic:  wb.Topic_ID,
	task:   wb.Task_ID,
	owner:  Actor,
	worker: Actor,
	review: Actor,
	other:  Actor,
	spare:  Actor,
}

// A fresh store, one Todo task and four distinct synthetic identities.
setup :: proc(name: string) -> Env {
	e: Env
	e.dir = fresh_dir(name)
	h, why := store.open(e.dir)
	check(why == .None, "open")
	e.h = h
	topic, tok := wb.topic_make("topic:handover")
	check(tok, "topic")
	e.topic = topic
	r := store.apply(e.h, 0, wb.Create{topic, .Task, "deliver the report", 0})
	expect(r, .None, "create")
	e.task = r.task
	r = store.apply(e.h, r.version, wb.Set_Status{e.task, .Todo, r.revision})
	expect(r, .None, "todo")
	e.owner, e.worker, e.review, e.other, e.spare = actor_make(10), actor_make(50), actor_make(90), actor_make(130), actor_make(170)
	return e
}

restart :: proc(e: ^Env) {
	store.close(e.h)
	h, why := store.open(e.dir)
	check(why == .None, "reopen")
	e.h = h
}

finish :: proc(e: ^Env) {
	store.close(e.h)
	posix.close(posix.FD(e.dir))
}

// Build a request from the freshly committed fences, as a signer would read
// them from `handover-show`.
prepare :: proc(e: ^Env, who: ^Actor, action: wb.Action) -> wb.Request {
	st, why := store.snapshot(e.h)
	check(why == .None, "snapshot")
	defer wb.state_release(&st)
	dev, ino := store.identity(e.h)
	req: wb.Request
	req.action, req.topic, req.task, req.actor = action, e.topic, e.task, who.key
	req.nonce = NONCE
	req.device, req.inode, req.version = dev, ino, st.version
	ti := wb.find_task(&st, e.task)
	check(ti >= 0, "task")
	req.revision = st.tasks[ti].revision
	req.content = wb.task_content(&st.tasks[ti])
	mi := wb.managed_index(&st.handover, e.task)
	if mi >= 0 {
		m := st.handover.tasks[mi]
		req.generation, req.attempt, req.prev = m.generation, m.attempt, m.head
		if action == .Reject || action == .Accept {req.ref = m.delivery}
		if action == .Retry {req.ref_seq = m.finding}
	}
	return req
}

sign :: proc(who: ^Actor, req: ^wb.Request) -> wb.Signature {
	canon := wb.request_canonical(req)
	defer delete(canon)
	sig: wb.Signature
	ed25519.sign(&who.priv, canon, sig[:])
	return sig
}

submit :: proc(e: ^Env, who: ^Actor, req: wb.Request) -> wb.Result {
	r := req
	return store.handover_apply(e.h, r.version, r, sign(who, &r))
}

step :: proc(e: ^Env, who: ^Actor, action: wb.Action, worker, reviewer: ^Actor, payload: []u8 = nil, finding: string = "") -> wb.Result {
	req := prepare(e, who, action)
	if worker != nil {req.worker = worker.key}
	if reviewer != nil {req.reviewer = reviewer.key}
	req.payload, req.finding = payload, finding
	return submit(e, who, req)
}

state_of :: proc(e: ^Env) -> (st: wb.State, m: wb.Managed, status: wb.Status) {
	var_st, why := store.snapshot(e.h)
	check(why == .None, "state snapshot")
	ti := wb.find_task(&var_st, e.task)
	status = var_st.tasks[ti].status
	if mi := wb.managed_index(&var_st.handover, e.task); mi >= 0 {m = var_st.handover.tasks[mi]}
	return var_st, m, status
}

want_state :: proc(e: ^Env, phase: wb.Phase, status: wb.Status, generation, attempt: u64, name: string, loc := #caller_location) {
	st, m, got := state_of(e)
	defer wb.state_release(&st)
	check(m.phase == phase && got == status && m.generation == generation && m.attempt == attempt, name, loc)
}

PAYLOAD := []u8{'r', 'e', 'p', 'o', 'r', 't', ' ', 'v', '1', 0, 255}

case_full_flow :: proc() {
	e := setup("full")
	defer finish(&e)
	expect(step(&e, &e.owner, .Assign, &e.worker, &e.review), .None, "assign")
	want_state(&e, .Active, .In_Progress, 1, 1, "assigned")
	restart(&e)
	// Generic edits cannot bypass the table on a managed task.
	st, _, _ := state_of(&e)
	rev := st.tasks[wb.find_task(&st, e.task)].revision
	ver := st.version
	wb.state_release(&st)
	expect(wb.Result{reason = store.apply(e.h, ver, wb.Set_Status{e.task, .Done, rev}).reason}, .Managed_Task, "generic status")
	expect(wb.Result{reason = store.apply(e.h, ver, wb.Retitle{e.task, "other"}).reason}, .Managed_Task, "generic retitle")
	// A bound store refuses a correctly signed request carrying another nonce.
	nreq := prepare(&e, &e.worker, .Deliver)
	nreq.payload = PAYLOAD
	nreq.nonce = {16, 15, 14, 13, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1}
	expect(submit(&e, &e.worker, nreq), .Foreign_Store, "bound store other nonce")
	// Only the worker delivers, only the reviewer decides.
	expect(step(&e, &e.review, .Deliver, nil, nil, PAYLOAD), .Not_Authorized, "reviewer delivers")
	expect(step(&e, &e.owner, .Deliver, nil, nil, PAYLOAD), .Not_Authorized, "owner delivers")
	expect(step(&e, &e.worker, .Deliver, nil, nil, nil), .Bad_Evidence, "empty evidence")
	expect(step(&e, &e.worker, .Deliver, nil, nil, PAYLOAD), .None, "deliver")
	want_state(&e, .Pending, .Pending_Review, 1, 1, "delivered")
	expect(step(&e, &e.worker, .Accept, nil, nil), .Not_Authorized, "worker accepts own work")
	expect(step(&e, &e.owner, .Accept, nil, nil), .Not_Authorized, "owner accepts for reviewer")
	expect(step(&e, &e.owner, .Reject, nil, nil, nil, "no"), .Not_Authorized, "owner rejects for reviewer")
	expect(step(&e, &e.review, .Reject, nil, nil, nil, "   "), .Invalid_Text, "blank finding")
	restart(&e)
	// A duplicate verdict signed against the same fences loses after the first.
	first := prepare(&e, &e.review, .Reject)
	first.finding = "needs the second table"
	dup := first
	expect(submit(&e, &e.review, first), .None, "reject")
	want_state(&e, .Returned, .Todo, 1, 1, "returned to todo")
	r := submit(&e, &e.review, dup)
	check(r.reason == .Stale_Version, "duplicate verdict is stale")
	expect(step(&e, &e.review, .Accept, nil, nil), .Illegal_Transition, "accept after reject")
	expect(step(&e, &e.other, .Retry, nil, nil), .Not_Authorized, "stranger retries")
	restart(&e)
	expect(step(&e, &e.worker, .Retry, nil, nil), .None, "retry")
	want_state(&e, .Active, .In_Progress, 2, 2, "retried")
	expect(step(&e, &e.worker, .Deliver, nil, nil, PAYLOAD), .None, "deliver again")
	restart(&e)
	expect(step(&e, &e.review, .Accept, nil, nil), .None, "accept")
	want_state(&e, .Accepted, .Done, 2, 2, "done")
	expect(step(&e, &e.review, .Accept, nil, nil), .Illegal_Transition, "second accept")
	expect(step(&e, &e.worker, .Reopen, &e.worker, &e.review), .Not_Authorized, "worker reopens")
	expect(step(&e, &e.owner, .Reopen, &e.owner, &e.review), .Not_Authorized, "owner as worker")
	restart(&e)
	expect(step(&e, &e.owner, .Reopen, &e.other, &e.spare), .None, "reopen")
	want_state(&e, .Active, .In_Progress, 3, 3, "reopened")
	// History is retained: assign, deliver, reject, retry, deliver, accept, reopen.
	st2, _, _ := state_of(&e)
	check(len(st2.handover.log) == 7, "history kept")
	wb.state_release(&st2)
}

case_supersede :: proc() {
	e := setup("supersede")
	defer finish(&e)
	expect(step(&e, &e.owner, .Assign, &e.worker, &e.review), .None, "assign")
	expect(step(&e, &e.worker, .Deliver, nil, nil, PAYLOAD), .None, "deliver")
	// Requests signed against the first generation before it is replaced.
	old_accept := prepare(&e, &e.review, .Accept)
	old_reject := prepare(&e, &e.review, .Reject)
	old_reject.finding = "late"
	expect(step(&e, &e.worker, .Supersede, &e.other, &e.spare), .Not_Authorized, "worker supersedes")
	expect(step(&e, &e.owner, .Supersede, &e.owner, &e.spare), .Not_Authorized, "owner as worker")
	expect(step(&e, &e.owner, .Supersede, &e.other, &e.spare), .None, "supersede")
	want_state(&e, .Active, .In_Progress, 2, 2, "superseded")
	restart(&e)
	// Fresh outer versions do not revive the old delivery or review.
	old_accept.version, old_reject.version = 0, 0
	st, _, _ := state_of(&e)
	fresh := st.version
	wb.state_release(&st)
	old_accept.version, old_reject.version = fresh, fresh
	r1 := submit(&e, &e.review, old_accept)
	r2 := submit(&e, &e.review, old_reject)
	check(r1.reason != .None && r2.reason != .None, "old review denied")
	check(r1.reason == .Stale_Revision || r1.reason == .Stale_Generation, "old accept reason")
	// The retired worker cannot deliver and the old reviewer cannot accept.
	expect(step(&e, &e.worker, .Deliver, nil, nil, PAYLOAD), .Not_Authorized, "retired worker")
	expect(step(&e, &e.other, .Deliver, nil, nil, PAYLOAD), .None, "new worker delivers")
	expect(step(&e, &e.review, .Accept, nil, nil), .Not_Authorized, "retired reviewer")
	expect(step(&e, &e.spare, .Accept, nil, nil), .None, "new reviewer accepts")
	want_state(&e, .Accepted, .Done, 2, 2, "done after supersede")
}

case_signatures :: proc() {
	e := setup("signatures")
	defer finish(&e)
	// Same worker and reviewer, or a reused owner key, are refused.
	expect(step(&e, &e.owner, .Assign, &e.worker, &e.worker), .Not_Authorized, "self review")
	expect(step(&e, &e.owner, .Assign, &e.owner, &e.review), .Not_Authorized, "owner worker")
	// A forged signer: the actor claims the owner but another key signed.
	req := prepare(&e, &e.owner, .Assign)
	req.worker, req.reviewer = e.worker.key, e.review.key
	rcopy := req
	r := store.handover_apply(e.h, req.version, rcopy, sign(&e.other, &rcopy))
	expect(r, .Bad_Signature, "forged signer")
	// A signature over different arguments is not accepted.
	req2 := prepare(&e, &e.owner, .Assign)
	req2.worker, req2.reviewer = e.worker.key, e.review.key
	sig := sign(&e.owner, &req2)
	req2.reviewer = e.other.key
	expect(store.handover_apply(e.h, req2.version, req2, sig), .Bad_Signature, "argument swap")
	// Another store identity or nonce, correctly signed, is refused.
	req3 := prepare(&e, &e.owner, .Assign)
	req3.worker, req3.reviewer = e.worker.key, e.review.key
	req3.inode += 1
	expect(submit(&e, &e.owner, req3), .Foreign_Store, "foreign directory identity")
	req4 := prepare(&e, &e.owner, .Assign)
	req4.worker, req4.reviewer = e.worker.key, e.review.key
	req4.nonce = {}
	expect(submit(&e, &e.owner, req4), .Foreign_Store, "zero nonce")
	// A wrong topic or task is refused.
	req5 := prepare(&e, &e.owner, .Assign)
	req5.worker, req5.reviewer = e.worker.key, e.review.key
	req5.task = 999
	expect(submit(&e, &e.owner, req5), .Missing_Task, "missing task")
	// A correctly signed request whose signed version is not the current outer
	// version is stale, even when the caller passes the current outer version.
	req6 := prepare(&e, &e.owner, .Assign)
	req6.worker, req6.reviewer = e.worker.key, e.review.key
	cur := req6.version
	req6.version = cur + 1
	expect(store.handover_apply(e.h, cur, req6, sign(&e.owner, &req6)), .Stale_Version, "signed version differs from outer version")
	// Nothing was committed by any refusal.
	st, _, _ := state_of(&e)
	check(!st.handover.bound && len(st.handover.log) == 0, "refusals leave no history")
	wb.state_release(&st)
	// Two competing owners with the same outer version: one winner.
	a := prepare(&e, &e.owner, .Assign)
	a.worker, a.reviewer = e.worker.key, e.review.key
	b := prepare(&e, &e.other, .Assign)
	b.worker, b.reviewer = e.worker.key, e.review.key
	expect(submit(&e, &e.owner, a), .None, "first owner")
	expect(submit(&e, &e.other, b), .Stale_Version, "second owner loses")
	// The loser cannot take over by refreshing the version.
	b2 := prepare(&e, &e.other, .Assign)
	b2.worker, b2.reviewer = e.worker.key, e.review.key
	expect(submit(&e, &e.other, b2), .Illegal_Transition, "refreshed takeover is refused")
	// A stale task revision is refused even with the current outer version.
	d := prepare(&e, &e.worker, .Deliver)
	d.payload = PAYLOAD
	d.revision -= 1
	expect(submit(&e, &e.worker, d), .Stale_Revision, "stale task revision")
	d2 := prepare(&e, &e.worker, .Deliver)
	d2.payload = PAYLOAD
	d2.attempt += 1
	expect(submit(&e, &e.worker, d2), .Stale_Attempt, "wrong attempt")
	d3 := prepare(&e, &e.worker, .Deliver)
	d3.payload = PAYLOAD
	d3.generation += 1
	expect(submit(&e, &e.worker, d3), .Stale_Generation, "wrong generation")
	d4 := prepare(&e, &e.worker, .Deliver)
	d4.payload = PAYLOAD
	d4.prev[0] ~= 1
	expect(submit(&e, &e.worker, d4), .Stale_History, "wrong history head")
}

case_tamper_and_copy :: proc() {
	e := setup("tamper")
	defer finish(&e)
	expect(step(&e, &e.owner, .Assign, &e.worker, &e.review), .None, "assign")
	expect(step(&e, &e.worker, .Deliver, nil, nil, PAYLOAD), .None, "deliver")
	image := read_image(e.dir)
	defer delete(image)
	// The public unmanaged decoder refuses a managed image.
	_, dwhy := store.decode(image)
	check(dwhy == .Corrupt, "public decode refuses managed")
	// The public encoder never emits it.
	st, _, _ := state_of(&e)
	_, ewhy := store.encode(&st)
	check(ewhy == .Unsupported, "public encode refuses managed")
	wb.state_release(&st)
	// A copy in another directory is a foreign store.
	other := fresh_dir("tamper-copy")
	write_file(other, "board.img", image)
	h2, w2 := store.open(other)
	check(w2 == .None, "open copy")
	snap, sw := store.snapshot(h2)
	check(sw == .Foreign_Store, "copied image refused")
	_ = snap
	store.close(h2)
	posix.close(posix.FD(other))
	// Flip one byte of the signature, the payload, a signed fence and the magic.
	for at in ([]int{len(image) - 1, len(image) - 69, len(image) - 100, 0}) {
		damaged := make([]u8, len(image))
		copy(damaged, image)
		damaged[at] ~= 0x01
		write_file(e.dir, "board.img", damaged)
		delete(damaged)
		h3, w3 := store.open(e.dir)
		check(w3 == .None, "open damaged")
		s3, sw3 := store.snapshot(h3)
		check(sw3 != .None, "damaged image refused")
		if sw3 == .None {wb.state_release(&s3)}
		r := store.handover_apply(h3, 0, {}, {})
		check(r.reason != .None, "damaged image takes no edit")
		store.close(h3)
	}
	// Truncation and trailing bytes.
	write_file(e.dir, "board.img", image[:len(image) - 1])
	h4, _ := store.open(e.dir)
	_, sw4 := store.snapshot(h4)
	check(sw4 == .Corrupt, "truncated image refused")
	store.close(h4)
	trailing := make([]u8, len(image) + 1)
	copy(trailing, image)
	write_file(e.dir, "board.img", trailing)
	delete(trailing)
	h5, _ := store.open(e.dir)
	_, sw5 := store.snapshot(h5)
	check(sw5 == .Corrupt, "trailing byte refused")
	store.close(h5)
	// Restoring the original bytes restores the store.
	write_file(e.dir, "board.img", image)
	restart(&e)
	want_state(&e, .Pending, .Pending_Review, 1, 1, "restored")
}

case_unrelated_data :: proc() {
	e := setup("unrelated")
	defer finish(&e)
	other_topic, _ := wb.topic_make("topic:unrelated")
	c := store.apply(e.h, 2, wb.Create{other_topic, .Task, "keep me", 0})
	expect(c, .None, "unrelated create")
	cm := store.apply(e.h, c.version, wb.Add_Comment{c.task, "a remark", 0})
	expect(cm, .None, "comment")
	before, _, _ := state_of(&e)
	count_before := len(before.tasks)
	comments_before := len(before.comments)
	wb.state_release(&before)
	expect(step(&e, &e.owner, .Assign, &e.worker, &e.review), .None, "assign")
	// Old unmanaged commands keep working and keep the extension.
	r := store.apply(e.h, 5, wb.Add_Comment{c.task, "after upgrade", 0})
	expect(r, .None, "legacy write after upgrade")
	restart(&e)
	after, _, _ := state_of(&e)
	defer wb.state_release(&after)
	check(len(after.tasks) == count_before && len(after.comments) == comments_before + 1, "unrelated rows kept")
	check(after.handover.bound && len(after.handover.log) == 1, "extension kept")
	other_idx := wb.find_task(&after, c.task)
	check(after.tasks[other_idx].status == .Backlog && after.tasks[other_idx].title == "keep me", "unrelated task untouched")
	// The unrelated task stays outside the handover table.
	check(!wb.is_managed(&after, c.task), "unrelated task unmanaged")
}

main :: proc() {
	if len(os.args) < 2 {
		fmt.eprintln("usage: consumer <private scratch directory>")
		os.exit(2)
	}
	root = os.args[1]
	tracking: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracking, context.allocator)
	context.allocator = mem.tracking_allocator(&tracking)

	case_full_flow()
	case_supersede()
	case_signatures()
	case_tamper_and_copy()
	case_unrelated_data()

	leaks, bad := len(tracking.allocation_map), len(tracking.bad_free_array)
	for _, leak in tracking.allocation_map {
		fmt.eprintln("leak", leak.size, "bytes at", leak.location)
	}
	check(leaks == 0 && bad == 0, "leaks or bad frees")
	fmt.println("workhandover consumer ok cases", cases, "checks", passes)
}
