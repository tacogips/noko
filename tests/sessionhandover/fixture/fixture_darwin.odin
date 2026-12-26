#+build darwin
// Synthetic offline fixtures shared by the consumer and the model replay. Real
// private directories, real signed assignments and real committed runs. Keys are
// deterministic test seeds. Nothing here is linked into the product.
package fixture

import "core:crypto/ed25519"
import "core:fmt"
import "core:strings"
import "core:sys/posix"
import fr "../../../odin/flowrun"
import runstore "../../../odin/runstore"
import rs "../../../odin/runstate"
import sh "../../../odin/sessionhandover"
import wb "../../../odin/workboard"
import store "../../../odin/workboard/store"
import wp "../../../odin/workplan"

RUN_A :: u64(7)
RUN_B :: u64(9)
NONCE :: [16]u8{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16}

PLAN_SOURCE :: `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`

Actor :: struct {
	priv: ed25519.Private_Key,
	key:  wb.Key,
}

actor :: proc(seed: u8) -> Actor {
	a: Actor
	raw: [32]u8
	for i in 0 ..< 32 {raw[i] = seed + u8(i)}
	_ = ed25519.private_key_set_bytes(&a.priv, raw[:])
	pub: ed25519.Public_Key
	ed25519.public_key_set_priv(&pub, &a.priv)
	ed25519.public_key_bytes(&pub, a.key[:])
	return a
}

// Paths are allocated from the context allocator. Release with env_release.
Env :: struct {
	board, runs:                    string,
	topic:                          wb.Topic_ID,
	task_a, task_b:                 wb.Task_ID,
	owner, worker, reviewer, other: Actor,
}

// Name an existing environment below base without changing it.
env_at :: proc(base: string) -> Env {
	e: Env
	e.board = strings.concatenate({base, "/board"})
	e.runs = strings.concatenate({base, "/runs"})
	e.topic, _ = wb.topic_make("topic:session")
	// Task 1 is the topic anchor.
	e.task_a, e.task_b = 2, 3
	e.owner, e.worker, e.reviewer, e.other = actor(10), actor(50), actor(90), actor(130)
	return e
}

env_release :: proc(e: ^Env) {
	delete(e.board)
	delete(e.runs)
	e^ = {}
}

paths :: proc(e: ^Env) -> sh.Paths {
	return sh.Paths{store = e.board, run_store = e.runs, topic = e.topic}
}

private_dir :: proc(path: string) -> bool {
	name := strings.clone_to_cstring(path, context.temp_allocator)
	mode := transmute(posix.mode_t)u16(0o700)
	return posix.mkdir(name, mode) == .OK && posix.chmod(name, mode) == .OK
}

open_directory :: proc(path: string) -> i32 {
	name := strings.clone_to_cstring(path, context.temp_allocator)
	return i32(posix.open(name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
}

open_board :: proc(path: string) -> (^store.Store, bool) {
	fd := open_directory(path)
	if fd < 0 {return nil, false}
	defer posix.close(posix.FD(fd))
	handle, why := store.open(fd)
	return handle, why == .None
}

identity :: proc "contextless" (run_id: u64) -> sh.Run_Identity {
	out := sh.Run_Identity{run_id = run_id}
	out.definition[0] = u8(run_id)
	out.policy[0] = u8(run_id) + 1
	return out
}

@(private)
header_of :: proc "contextless" (run_id: u64) -> rs.Header {
	id := identity(run_id)
	return rs.Header{identity = {run_id = run_id, definition = id.definition, policy = id.policy}, limit = 1, deadline_ms = 10}
}

// Create one running session and leave its run unlocked.
make_run :: proc(runs: string, run_id: u64) -> bool {
	fd := open_directory(runs)
	if fd < 0 {return false}
	defer posix.close(posix.FD(fd))
	info: posix.stat_t
	if posix.fstat(posix.FD(fd), &info) != .OK {return false}
	plan, err := fr.plan_compile(transmute([]u8)string(PLAN_SOURCE), context.allocator)
	if err != .None || plan == nil {return false}
	defer fr.plan_release(&plan)
	header := header_of(run_id)
	work := new(rs.Workspace)
	defer free(work)
	owner: runstore.Owner
	token, status := runstore.acquire(&owner, fd, u64(u32(info.st_dev)), u64(info.st_ino))
	if status.reason != .None {return false}
	defer runstore.close(&owner, token)
	result, _ := runstore.create(&owner, token, header, runstore.Binding{plan = plan, identity = header.identity}, work)
	return result.status.reason == .None
}

// Append one real journal record. With cancel the run becomes terminal.
advance_run :: proc(runs: string, run_id: u64, cancel: bool) -> bool {
	// The terminal case first leaves a durable reservation behind. Its next
	// owner has to commit recovery before it can publish the cancellation.
	if cancel && !append_fixture_step(runs, run_id, false) {return false}
	return append_fixture_step(runs, run_id, cancel)
}

@(private)
append_fixture_step :: proc(runs: string, run_id: u64, cancel: bool) -> bool {
	fd := open_directory(runs)
	if fd < 0 {return false}
	defer posix.close(posix.FD(fd))
	info: posix.stat_t
	if posix.fstat(posix.FD(fd), &info) != .OK {return false}
	plan, err := fr.plan_compile(transmute([]u8)string(PLAN_SOURCE), context.allocator)
	if err != .None || plan == nil {return false}
	defer fr.plan_release(&plan)
	header := header_of(run_id)
	binding := runstore.Binding{plan = plan, identity = header.identity}
	a, b := new(rs.Workspace), new(rs.Workspace)
	defer free(a)
	defer free(b)
	owner: runstore.Owner
	token, status := runstore.acquire(&owner, fd, u64(u32(info.st_dev)), u64(info.st_ino))
	if status.reason != .None {return false}
	defer runstore.close(&owner, token)
	head, stamp, opened := runstore.rebuild(&owner, token, header, binding, 0, {}, nil, nil, a, b)
	if opened.reason != .None || head == nil {return false}
	scratch := b if head == a else a
	sample := rs.Sample{now_ms = 1, cancel = cancel}
	command := rs.Command{event = {op = .Reserve}}
	fenced := rs.prepare(head, plan, header.identity, stamp.revision, sample, command, scratch)
	if fenced.status != .Prepared {return false}
	refused, _ := runstore.append(&owner, token, stamp, head, binding, sample, command, fenced.record, nil, nil, scratch)
	if refused.status.reason != .Invalid {return false}
	// A new owner of a live run may append only after recovery lifts its fence.
	recovered, current := runstore.recover(&owner, token, stamp, head, binding, rs.Sample{now_ms = 1}, scratch)
	if recovered.status.reason != .None {return false}
	if cancel {
		if recovered.outcome != .Committed || current.revision != stamp.revision + 1 {return false}
		head, scratch = scratch, head
	} else if recovered.outcome != .Idle || current != stamp {
		return false
	}
	stamp = current
	decision := rs.prepare(head, plan, header.identity, stamp.revision, sample, command, scratch)
	if decision.status != .Prepared {return false}
	saved, _ := runstore.append(&owner, token, stamp, head, binding, sample, command, decision.record, nil, nil, scratch)
	return saved.status.reason == .None
}

// The monotonic cancel request a busy host leaves beside a run.
mark_cancel :: proc(runs: string, run_id: u64) -> bool {
	dir := fmt.tprintf("%s/h-%016x", runs, run_id)
	if !private_dir(dir) {return false}
	name := fmt.ctprintf("%s/cancel", dir)
	fd := i32(posix.open(name, {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600)))
	if fd < 0 {return false}
	posix.close(posix.FD(fd))
	return true
}

sign_work :: proc(who: ^Actor, req: ^wb.Request) -> wb.Signature {
	canon := wb.request_canonical(req)
	defer delete(canon)
	sig: wb.Signature
	ed25519.sign(&who.priv, canon, sig[:])
	return sig
}

sign :: proc(who: ^Actor, intent: ^wb.Session_Intent) -> wb.Signature {
	canon := wb.session_canonical(intent)
	defer delete(canon)
	sig: wb.Signature
	ed25519.sign(&who.priv, canon, sig[:])
	return sig
}

signed :: proc(who: ^Actor, intent: wb.Session_Intent) -> wp.Session_Req {
	copy_ := intent
	return wp.Session_Req{signed = intent, sig = sign(who, &copy_), expected = intent.version}
}

// One signed handover edit from the current fences.
handover :: proc(e: ^Env, who: ^Actor, action: wb.Action, task: wb.Task_ID) -> bool {
	handle, ok := open_board(e.board)
	if !ok {return false}
	defer store.close(handle)
	state, why := store.snapshot(handle)
	if why != .None {return false}
	defer wb.state_release(&state)
	ti := wb.find_task(&state, task)
	if ti < 0 {return false}
	req := wb.Request{action = action, topic = e.topic, task = task, actor = who.key, nonce = NONCE}
	req.device, req.inode = store.identity(handle)
	req.version = state.version
	req.revision = state.tasks[ti].revision
	req.content = wb.task_content(&state.tasks[ti])
	if mi := wb.managed_index(&state.handover, task); mi >= 0 {
		m := state.handover.tasks[mi]
		req.generation, req.attempt, req.prev = m.generation, m.attempt, m.head
	}
	if action == .Assign || action == .Supersede {req.worker, req.reviewer = e.worker.key, e.reviewer.key}
	payload := [3]u8{'o', 'u', 't'}
	if action == .Deliver {req.payload = payload[:]}
	return store.handover_apply(handle, state.version, req, sign_work(who, &req)).reason == .None
}

// Two assigned tasks of one topic and two running sessions.
make_env :: proc(base: string, bind_sessions: bool) -> (e: Env, ok: bool) {
	e = env_at(base)
	if !private_dir(base) || !private_dir(e.board) || !private_dir(e.runs) {return e, false}
	handle, opened := open_board(e.board)
	if !opened {return e, false}
	version: u64
	titles := [2]string{"first report", "second report"}
	expected := [2]wb.Task_ID{e.task_a, e.task_b}
	for title, i in titles {
		created := store.apply(handle, version, wb.Create{e.topic, .Task, title, 0})
		if created.reason != .None || created.task != expected[i] {store.close(handle);return e, false}
		todo := store.apply(handle, created.version, wb.Set_Status{created.task, .Todo, created.revision})
		if todo.reason != .None {store.close(handle);return e, false}
		version = todo.version
	}
	store.close(handle)
	if !handover(&e, &e.owner, .Assign, e.task_a) || !handover(&e, &e.owner, .Assign, e.task_b) {return e, false}
	if !make_run(e.runs, RUN_A) || !make_run(e.runs, RUN_B) {return e, false}
	if bind_sessions {
		if !sh.succeeded(bind(&e, e.task_a, RUN_A)) || !sh.succeeded(bind(&e, e.task_b, RUN_B)) {return e, false}
	}
	return e, true
}

bind :: proc(e: ^Env, task: wb.Task_ID, run_id: u64) -> sh.Outcome {
	intent, o := sh.bind_inputs(paths(e), task, identity(run_id), e.owner.key)
	if !sh.succeeded(o) {return o}
	reply, out := sh.bind(paths(e), signed(&e.owner, intent))
	sh.reply_release(&reply)
	return out
}
