#+build darwin
#+test
package store

// The joint board image: every schema, with and without external links, through
// the real codec and the real store. Expected bytes come from the small writer
// below. Keys, identities and directories are synthetic and offline.

import wb ".."
import ta "../../taskattempt"
import "core:crypto/ed25519"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
Part :: enum {Managed, Delegated, Session, Attempt, Links}
@(private = "file")
Parts :: bit_set[Part]
@(private = "file")
EVERYTHING :: Parts{.Managed, .Delegated, .Session, .Attempt, .Links}

@(private = "file")
Signer :: struct {
	key: ed25519.Private_Key,
	pub: wb.Key,
}

@(private = "file")
signer :: proc(seed: u8) -> (a: Signer) {
	raw: [32]u8
	raw[0] = seed
	if !ed25519.private_key_set_bytes(&a.key, raw[:]) {panic("synthetic private key rejected")}
	pub: ed25519.Public_Key
	ed25519.public_key_set_priv(&pub, &a.key)
	ed25519.public_key_bytes(&pub, a.pub[:])
	return
}

@(private = "file")
Board :: struct {
	s:                                    wb.State,
	managed, delegated, claimed, other:   wb.Task_ID,
	owner, worker, reviewer:              Signer,
	take:                                 wb.Attempt_Command,
}

@(private = "file")
alpha :: proc() -> wb.Topic_ID {
	t, _ := wb.topic_make("topic:alpha")
	return t
}

@(private = "file")
txt :: proc(s: string) -> ta.Text {
	t, _ := ta.text_make(s)
	return t
}

@(private = "file")
edit :: proc(t: ^testing.T, s: ^wb.State, cmd: wb.Command, loc := #caller_location) -> wb.Result {
	r := wb.apply(s, s.version, cmd)
	testing.expect_value(t, r.reason, wb.Reason.None, loc = loc)
	return r
}

@(private = "file")
request :: proc(b: ^Board, task: wb.Task_ID, action: wb.Action, actor: wb.Key) -> (req: wb.Request) {
	row := &b.s.tasks[wb.find_task(&b.s, task)]
	req.action, req.topic, req.task, req.actor = action, row.topic, task, actor
	req.device, req.inode = b.s.handover.device, b.s.handover.inode
	req.version, req.revision, req.content = b.s.version, row.revision, wb.task_content(row)
	req.nonce[0] = 7
	if i := wb.managed_index(&b.s.handover, task); i >= 0 {
		m := b.s.handover.tasks[i]
		req.generation, req.attempt, req.prev = m.generation, m.attempt, m.head
	}
	return
}

@(private = "file")
sign_request :: proc(who: ^Signer, req: ^wb.Request) -> (sig: wb.Signature) {
	canon := wb.request_canonical(req)
	defer delete(canon)
	ed25519.sign(&who.key, canon, sig[:])
	return
}

@(private = "file")
run_facts :: proc() -> wb.Run_Facts {
	run := wb.Run_Facts{device = 31, inode = 32, run_id = 5, revision = 1}
	run.definition[0], run.policy[0], run.digest[0] = 1, 2, 3
	return run
}

@(private = "file")
intent :: proc(b: ^Board, action: wb.Session_Action) -> (in_: wb.Session_Intent) {
	row := &b.s.tasks[wb.find_task(&b.s, b.managed)]
	m := b.s.handover.tasks[wb.managed_index(&b.s.handover, b.managed)]
	run := run_facts()
	in_.action, in_.topic, in_.task, in_.actor = action, row.topic, b.managed, b.owner.pub
	in_.nonce, in_.device, in_.inode = b.s.handover.nonce, b.s.handover.device, b.s.handover.inode
	in_.run_device, in_.run_inode, in_.run_id = run.device, run.inode, run.run_id
	in_.definition, in_.policy = run.definition, run.policy
	in_.run_revision, in_.run_digest = run.revision, run.digest
	in_.version, in_.revision, in_.edit_version = b.s.version, row.revision, row.edit_version
	in_.content, in_.head = wb.task_content(row), m.head
	in_.generation, in_.attempt = m.generation, m.attempt
	if action == .Request {in_.reason, in_.sinks = "later", {.File}}
	return
}

@(private = "file")
sign_intent :: proc(who: ^Signer, in_: ^wb.Session_Intent) -> (sig: wb.Signature) {
	canon := wb.session_canonical(in_)
	defer delete(canon)
	ed25519.sign(&who.key, canon, sig[:])
	return
}

@(private = "file")
delegate :: proc(t: ^testing.T, b: ^Board) {
	policy := wb.Policy_Facts{device = 21, inode = 22, bot = 42, revision = 1, active = true}
	req := request(b, b.delegated, .Assign, b.owner.pub)
	req.worker, req.reviewer = b.worker.pub, b.reviewer.pub
	d := &req.delegation
	d.present, d.route = true, .Delegate
	d.id[0] = 1
	d.bot, d.topic_device, d.topic_inode, d.policy = 42, 21, 22, 1
	d.edit_version = b.s.tasks[wb.find_task(&b.s, b.delegated)].edit_version
	d.owner = b.owner.pub
	d.name, _ = wb.name_make("helper")
	d.deadline = 160
	req.payload = transmute([]u8)string("ready")
	pre, _ := wb.predecessors(&b.s, b.delegated)
	d.snapshot = wb.snapshot_digest(req.payload, pre)
	r := wb.delegation_apply(&b.s, b.s.version, req, sign_request(&b.owner, &req), 100, policy)
	testing.expect_value(t, r.reason, wb.Reason.None)
}

@(private = "file")
claim :: proc(t: ^testing.T, b: ^Board) {
	row := &b.s.tasks[wb.find_task(&b.s, b.claimed)]
	h := &b.s.handover
	src := ta.Source{
		topic = txt("topic:alpha"), task = u64(b.claimed), revision = row.revision, edit_version = row.edit_version,
		content = ta.Digest(wb.task_content(row)), device = h.device, inode = h.inode, handover = txt("h1"),
		source_attempt = txt("old-attempt"), source_session = txt("old-session"), generation = 1, fence = 4,
		superseded = 4, workflow = txt("flow"), resume_step = txt("implement"), outcome = txt("reconciled"),
	}
	src.required.n, src.required.at[0] = 1, txt("implement")
	src.deliverables.n, src.deliverables.at[0] = 1, txt("report")
	src.digest = ta.source_digest(src)
	b.take = wb.Attempt_Command{
		op = .Take, expected_version = b.s.version, revision = row.revision, topic = alpha(), task = b.claimed,
		device = h.device, inode = h.inode, now_ms = 1000, source = src, decision = txt("decision"),
		credential = ta.sha256(transmute([]u8)string("lease")),
		binding = ta.Binding{actor = txt("alice"), host = txt("host-1"), attempt = txt("attempt"), session = txt("session")},
	}
	cmd := b.take
	testing.expect_value(t, wb.attempt_apply(&b.s, &cmd).reason, ta.Reason.None)
}

@(private = "file")
build :: proc(t: ^testing.T, parts: Parts, device: u64 = 11, inode: u64 = 12) -> (b: Board) {
	b.s = wb.state_init()
	b.s.handover.device, b.s.handover.inode = device, inode
	b.owner, b.worker, b.reviewer = signer(1), signer(2), signer(3)
	for id in ([]^wb.Task_ID{&b.managed, &b.delegated, &b.claimed, &b.other}) {
		id^ = edit(t, &b.s, wb.Create{alpha(), .Task, "item", 0}).task
	}
	edit(t, &b.s, wb.Set_Status{b.managed, .Todo, 0})
	edit(t, &b.s, wb.Set_Status{b.delegated, .Todo, 0})
	edit(t, &b.s, wb.Set_Status{b.claimed, .In_Progress, 0})
	edit(t, &b.s, wb.Set_Status{b.claimed, .Waiting_User, 1})
	edit(t, &b.s, wb.Add_Comment{b.other, "note", 0})
	edit(t, &b.s, wb.Add_Link{alpha(), b.claimed, b.other})
	if .Managed in parts {
		req := request(&b, b.managed, .Assign, b.owner.pub)
		req.worker, req.reviewer = b.worker.pub, b.reviewer.pub
		testing.expect_value(t, wb.handover_apply(&b.s, b.s.version, req, sign_request(&b.owner, &req)).reason, wb.Reason.None)
	}
	if .Delegated in parts {delegate(t, &b)}
	if .Session in parts {
		for action in ([]wb.Session_Action{.Bind, .Request}) {
			in_ := intent(&b, action)
			r := wb.session_apply(&b.s, b.s.version, in_, sign_intent(&b.owner, &in_), run_facts(), 50)
			testing.expect_value(t, r.reason, wb.Session_Reason.None)
		}
	}
	if .Attempt in parts {claim(t, &b)}
	if .Links in parts {
		edit(t, &b.s, wb.Add_External{alpha(), b.managed, .Note, "evidence"})
		edit(t, &b.s, wb.Add_External{alpha(), b.claimed, .Drone, "drone-7"})
	}
	return
}

// ---- independent expected bytes -------------------------------------------

@(private = "file")
le :: proc(out: ^[dynamic]u8, v: u64, width: int) {
	for i in 0 ..< width {append(out, u8(v >> (8 * u64(i))))}
}

@(private = "file")
blob :: proc(out: ^[dynamic]u8, data: []u8) {
	le(out, u64(len(data)), 4)
	append(out, ..data)
}

@(private = "file")
name :: proc(out: ^[dynamic]u8, topic: wb.Topic_ID) {
	local := topic
	append(out, local.n)
	append(out, wb.topic_string(&local))
}

@(private = "file")
body :: proc(out: ^[dynamic]u8, s: ^wb.State) {
	for v in ([]u64{s.version, s.next_task, s.next_comment, s.next_link}) {le(out, v, 8)}
	for n in ([]int{len(s.topics), len(s.tasks), len(s.comments), len(s.links)}) {le(out, u64(n), 4)}
	for topic in s.topics {name(out, topic)}
	for &t in s.tasks {
		le(out, u64(t.id), 8)
		name(out, t.topic)
		append(out, u8(t.kind), u8(t.status))
		le(out, t.revision, 8)
		le(out, t.edit_version, 8)
		blob(out, transmute([]u8)t.title)
		append(out, t.count)
		for i in 0 ..< int(t.count) {
			le(out, u64(t.locations[i].parent), 8)
			le(out, t.locations[i].position, 8)
			append(out, u8(1 if t.locations[i].primary else 0))
		}
	}
	for c in s.comments {
		for v in ([]u64{u64(c.id), u64(c.task), u64(c.reply), u64(c.promoted)}) {le(out, v, 8)}
		blob(out, transmute([]u8)c.body)
	}
	for l in s.links {
		for v in ([]u64{u64(l.id), u64(l.from), u64(l.to)}) {le(out, v, 8)}
	}
}

@(private = "file")
sections :: proc(out: ^[dynamic]u8, s: ^wb.State) {
	h := &s.handover
	if h.bound {
		append(out, ..h.nonce[:])
		le(out, h.device, 8)
		le(out, h.inode, 8)
		le(out, u64(len(h.log)), 4)
		for &e in h.log {
			canon := wb.request_canonical(&e.req)
			blob(out, canon)
			delete(canon)
			append(out, ..e.sig[:])
			if e.req.delegation.present {le(out, e.at, 8)}
		}
	}
	if len(h.sessions) > 0 {
		le(out, u64(len(h.sessions)), 4)
		for &e in h.sessions {
			canon := wb.session_canonical(&e.intent)
			blob(out, canon)
			delete(canon)
			append(out, ..e.sig[:])
			le(out, e.at, 8)
			append(out, ..e.id[:])
		}
	}
	if len(s.attempts) > 0 {
		le(out, u64(len(s.attempts)), 4)
		for rec in s.attempts {
			local := rec
			w := ta.Wire{writing = true}
			ta.wire_record(&w, &local)
			append(out, ..w.out[:])
			delete(w.out)
		}
	}
}

@(private = "file")
wrap :: proc(magic: string, tag: u8, inner: []u8, rows: []wb.External) -> [dynamic]u8 {
	out: [dynamic]u8
	append(&out, magic)
	append(&out, tag)
	blob(&out, inner)
	le(&out, u64(len(rows)), 4)
	for e in rows {
		le(&out, u64(e.task), 8)
		append(&out, u8(e.kind))
		blob(&out, transmute([]u8)e.target)
	}
	return out
}

@(private = "file")
Schema :: struct {
	magic:     string,
	tag, kind: u8,
}

@(private = "file")
schema :: proc(parts: Parts) -> Schema {
	delegated := .Delegated in parts
	kind: u8
	if .Managed in parts || delegated {
		kind = .Session in parts ? (delegated ? 4 : 3) : (delegated ? 2 : 1)
	}
	switch {
	case .Attempt in parts: return {"NKWB0006", 6, kind}
	case .Session in parts: return {"NKWB0005", 5, kind}
	case delegated: return {"NKWB0003", 3, kind}
	case .Managed in parts: return {"NKWB0002", 2, kind}
	}
	return {"NKWB0001", 1, kind}
}

// The caller releases the result. It performs no validation.
@(private = "file")
expected :: proc(s: ^wb.State, sc: Schema) -> [dynamic]u8 {
	out: [dynamic]u8
	append(&out, sc.magic)
	body(&out, s)
	if sc.tag == 6 {append(&out, sc.kind)}
	sections(&out, s)
	if len(s.externals) == 0 {return out}
	defer delete(out)
	return wrap(sc.tag <= 3 ? "NKWB0004" : "NKWB0007", sc.tag, out[:], s.externals[:])
}

@(private = "file")
refused :: proc(t: ^testing.T, data: []u8, loc := #caller_location) {
	s, why := decode_image(data, context.allocator, true)
	testing.expect(t, why != .None, loc = loc)
	if why == .None {wb.state_release(&s)}
}

// ---- private directories ---------------------------------------------------

@(private = "file")
make_root :: proc(t: ^testing.T) -> cstring {
	base := posix.getenv("TMPDIR")
	testing.expect(t, base != nil)
	buf: [512]u8
	n := copy(buf[:len(buf) - 1], fmt.tprintf("%s/joint-board.XXXXXX", string(base)))
	if base == nil || posix.mkdtemp(raw_data(buf[:])) == nil {testing.fail_now(t, "cannot create the private board directory")}
	return strings.clone_to_cstring(string(buf[:n]), context.temp_allocator)
}

@(private = "file")
drop_root :: proc(root: cstring) {
	posix.unlink(fmt.ctprintf("%s/%s", root, IMAGE_NAME))
	posix.rmdir(root)
}

@(private = "file")
open_root :: proc(t: ^testing.T, root: cstring) -> ^Store {
	fd := i32(posix.open(root, {.DIRECTORY, .CLOEXEC}))
	defer posix_close(fd)
	st, why := open(fd)
	if why != .None {testing.fail_now(t, "cannot open the private board")}
	return st
}

// The committed bytes. The caller releases them.
@(private = "file")
committed :: proc(t: ^testing.T, st: ^Store) -> []u8 {
	fd := i32(posix_open_image(st.dir))
	defer posix_close(fd)
	m, ok := fd_meta(fd)
	testing.expect(t, ok)
	buf := make([]u8, int(m.size))
	testing.expect(t, read_all(fd, buf))
	return buf
}

// ---- round trips ------------------------------------------------------------

@(private = "file")
round_trip :: proc(t: ^testing.T, parts: Parts) {
	b := build(t, parts)
	sc := schema(parts)
	want := expected(&b.s, sc)
	defer delete(want)
	image, why := encode_image(&b.s, context.allocator)
	testing.expectf(t, why == .None, "%v encode %v", parts, why)
	defer delete(image)
	testing.expectf(t, string(image) == string(want[:]), "%v bytes differ", parts)

	// Public privileges: only unbound boards without attempts.
	private := parts - {.Links} != {}
	public, pwhy := encode(&b.s)
	testing.expect_value(t, pwhy, private ? wb.Reason.Unsupported : wb.Reason.None)
	if pwhy == .None {
		testing.expect_value(t, string(public), string(image))
		delete(public)
	}
	seen, dwhy := decode(image)
	testing.expect_value(t, dwhy, private ? wb.Reason.Corrupt : wb.Reason.None)
	if dwhy == .None {wb.state_release(&seen)}

	digest := wb.state_digest(&b.s)
	clone, ok := wb.state_clone(&b.s)
	testing.expect(t, ok)
	wb.state_release(&b.s)
	defer wb.state_release(&clone)
	testing.expect_value(t, wb.state_digest(&clone), digest)

	back, bwhy := decode_image(image, context.allocator, true)
	testing.expectf(t, bwhy == .None, "%v decode %v", parts, bwhy)
	if bwhy != .None {return}
	defer wb.state_release(&back)
	testing.expect_value(t, wb.state_digest(&back), digest)
	for s in ([]^wb.State{&clone, &back}) {
		again, awhy := encode_image(s, context.allocator)
		testing.expect_value(t, awhy, wb.Reason.None)
		testing.expect_value(t, string(again), string(image))
		delete(again)
	}

	// The digest sees each optional table.
	if .Links in parts {
		back.externals[0].kind = .Drone
		testing.expect(t, wb.state_digest(&back) != digest)
		back.externals[0].kind = .Note
	}
	if .Session in parts {
		back.handover.sessions[0].at += 1
		testing.expect(t, wb.state_digest(&back) != digest)
		back.handover.sessions[0].at -= 1
	}
	if .Attempt in parts {
		back.attempts[0].expiry_ms += 1
		testing.expect(t, wb.state_digest(&back) != digest)
	}
}

// Every writer of the store on one mixed board, across a reopen.
@(private = "file")
writers :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	st := open_root(t, root)
	device, inode := identity(st)
	b := build(t, EVERYTHING, device, inode)
	defer wb.state_release(&b.s)
	first, why := encode_image(&b.s, context.allocator)
	testing.expect_value(t, why, wb.Reason.None)
	defer delete(first)
	testing.expect_value(t, publish(st, first, b.s.version), wb.Reason.None)
	close(st)
	st = open_root(t, root)
	defer close(st)

	linked := apply(st, b.s.version, wb.Add_External{alpha(), b.other, .Note, "later"})
	testing.expect_value(t, linked.reason, wb.Reason.None)

	// reload keeps the in-memory board at the committed image for signing.
	reload :: proc(t: ^testing.T, st: ^Store, b: ^Board) {
		next, why := snapshot(st)
		testing.expect_value(t, why, wb.Reason.None)
		wb.state_release(&b.s)
		b.s = next
	}
	reload(t, st, &b)
	beat := b.take
	beat.op, beat.now_ms, beat.expected_version = .Beat, 2000, b.s.version
	beat.revision = b.s.tasks[wb.find_task(&b.s, b.claimed)].revision
	beat.binding.generation, beat.binding.fence = 2, 5
	testing.expect_value(t, attempt_apply(st, &beat).reason, ta.Reason.None)

	reload(t, st, &b)
	withdraw := intent(&b, .Withdraw)
	pending := &b.s.handover.sessions[1]
	withdraw.target = wb.session_request_id(&pending.intent, pending.sig)
	reply := session_apply(st, b.s.version, withdraw, sign_intent(&b.owner, &withdraw), run_facts(), b.s.handover.sessions[0].id, 60)
	testing.expect_value(t, reply.reason, wb.Session_Reason.None)
	testing.expect_value(t, reply.store, wb.Reason.None)
	session_reply_release(&reply)

	reload(t, st, &b)
	deliver := request(&b, b.managed, .Deliver, b.worker.pub)
	deliver.payload = transmute([]u8)string("report")
	testing.expect_value(t, handover_apply(st, b.s.version, deliver, sign_request(&b.worker, &deliver)).reason, wb.Reason.None)

	reload(t, st, &b)
	finish := beat
	finish.op, finish.now_ms, finish.expected_version = .Finish, 3000, b.s.version
	finish.payload = ta.sha256(transmute([]u8)string("payload"))
	e := ta.Evidence{
		session = finish.binding.session, workflow = txt("flow"), completed = true,
		started_ms = 1000, ended_ms = 2000, step_count = 1, snapshot_ok = true,
	}
	e.steps[0] = ta.Step{id = txt("implement"), execution = txt("e1"), completed = true, verified = true}
	e.observed.n = 1
	e.observed.at[0] = ta.Item{id = txt("report"), length = 4, digest = ta.sha256(transmute([]u8)string("done"))}
	e.granted = e.observed
	finish.evidence = e
	done := attempt_apply(st, &finish)
	testing.expect_value(t, done.reason, ta.Reason.None)
	testing.expect(t, done.changed)

	reload(t, st, &b)
	testing.expect_value(t, apply(st, b.s.version, wb.Retitle{b.claimed, "renamed"}).reason, wb.Reason.None)
	reload(t, st, &b)
	before := committed(t, st)
	defer delete(before)
	retried := attempt_apply(st, &finish)
	testing.expect_value(t, retried.board, wb.Reason.None)
	testing.expect_value(t, retried.reason, ta.Reason.None)
	testing.expect(t, !retried.changed)
	// Refusals through the store: a changed retry, a stale edit and an edit
	// that would invalidate the settled receipt. None publishes.
	altered := finish
	altered.payload = ta.sha256(transmute([]u8)string("changed"))
	testing.expect_value(t, attempt_apply(st, &altered).reason, ta.Reason.Bad_Receipt)
	testing.expect_value(t, apply(st, b.s.version - 1, wb.Add_Comment{b.other, "stale", 0}).reason, wb.Reason.Stale_Version)
	row := b.s.tasks[wb.find_task(&b.s, b.claimed)]
	reopened := apply(st, b.s.version, wb.Set_Status{b.claimed, .Todo, row.revision})
	testing.expect(t, reopened.reason != .None)
	testing.expect(t, !reopened.changed)
	after := committed(t, st)
	defer delete(after)
	testing.expect_value(t, string(after), string(before))

	reload(t, st, &b)
	testing.expect_value(t, len(b.s.externals), 3)
	testing.expect_value(t, len(b.s.handover.sessions), 3)
	testing.expect_value(t, len(b.s.handover.log), 3)
	testing.expect_value(t, len(b.s.attempts), 1)
	testing.expect_value(t, b.s.attempts[0].phase, ta.Phase.Settled)
}

@(test)
joint_board_image_roundtrip :: proc(t: ^testing.T) {
	for bits in 0 ..< 32 {
		parts: Parts
		for p in Part {
			if bits & (1 << uint(p)) != 0 {parts += {p}}
		}
		// A session needs a managed assignment.
		if .Session in parts && .Managed not_in parts {continue}
		round_trip(t, parts)
	}
	writers(t)
}

// ---- refusals ----------------------------------------------------------------

@(private = "file")
damaged_bytes :: proc(t: ^testing.T, parts: Parts) {
	b := build(t, parts)
	defer wb.state_release(&b.s)
	sc := schema(parts)
	good := expected(&b.s, sc)
	defer delete(good)
	for n in 0 ..< len(good) {refused(t, good[:n])}
	append(&good, 0)
	refused(t, good[:])
	pop(&good)

	patch :: proc(t: ^testing.T, good: []u8, at: int, value: []u8, loc := #caller_location) {
		bad := make([]u8, len(good))
		defer delete(bad)
		copy(bad, good)
		copy(bad[at:], value)
		if string(bad) != string(good) {refused(t, bad, loc)}
	}
	// Every other magic, including the retired drafts' NKWB0004.
	for digit in u8('0') ..= u8('8') {patch(t, good[:], 7, {digit})}
	// Row counts past the table bound and past the remaining bytes.
	start := .Links in parts ? 13 : 0
	for row in 0 ..< 4 {
		patch(t, good[:], start + 40 + 4 * row, {1, 16, 0, 0})
		patch(t, good[:], start + 40 + 4 * row, {255, 255, 255, 255})
	}
	if sc.tag == 6 {
		rows: [dynamic]u8
		defer delete(rows)
		body(&rows, &b.s)
		at := start + 8 + len(rows)
		for kind in u8(0) ..= u8(5) {patch(t, good[:], at, {kind})}
	}
	if .Links not_in parts {return}
	for tag in u8(0) ..= u8(8) {patch(t, good[:], 8, {tag})}
	for length in ([]u64{0, 55, u64(len(good) - 16), 0xffff_ffff}) {
		raw: [dynamic]u8
		le(&raw, length, 4)
		patch(t, good[:], 9, raw[:])
		delete(raw)
	}
}

@(private = "file")
damaged_links :: proc(t: ^testing.T) {
	b := build(t, {})
	defer wb.state_release(&b.s)
	inner := expected(&b.s, schema({}))
	defer delete(inner)
	row := wb.External{b.managed, .Drone, "a"}
	later := wb.External{b.claimed, .Drone, "a"}
	cases := [][]wb.External{
		{},
		{row, row},
		{later, row},
		{{999, .Drone, "a"}},
		{{b.managed, wb.Target_Kind(3), "a"}},
		{{b.managed, .Note, " "}},
	}
	for rows in cases {
		bad := wrap("NKWB0004", 1, inner[:], rows)
		refused(t, bad[:])
		delete(bad)
	}
	once := wrap("NKWB0004", 1, inner[:], {row})
	defer delete(once)
	for magic in ([]string{"NKWB0004", "NKWB0007"}) {
		for tag in u8(1) ..= u8(6) {
			nested := wrap(magic, tag, once[:], {row})
			refused(t, nested[:])
			delete(nested)
		}
	}
}

// Each defect is written by the unchecked test writer and refused on load.
@(private = "file")
damaged_records :: proc(t: ^testing.T) {
	b := build(t, EVERYTHING)
	defer wb.state_release(&b.s)
	for defect in 0 ..< 10 {
		s, ok := wb.state_clone(&b.s)
		testing.expect(t, ok)
		defer wb.state_release(&s)
		rec := &s.attempts[0]
		switch defect {
		case 0: s.handover.log[0].sig[0] ~= 1
		case 1: s.handover.sessions[0].sig[0] ~= 1
		case 2: s.handover.sessions[0].id[0] ~= 1
		case 3: s.handover.sessions[0].at = 0
		case 4: rec.fence += 1
		case 5: rec.phase = .Settled
		case 6: rec.source.digest[0] ~= 1
		case 7: rec.receipt.successor = 9
		case 8:
			// Copy first: the append may move the table.
			twin := s.attempts[0]
			append(&s.attempts, twin)
		case 9:
			rec.source.task = u64(b.managed)
			rec.source.digest = ta.source_digest(rec.source)
			_, why := encode_image(&s, context.allocator)
			testing.expect_value(t, why, wb.Reason.Managed_Task)
		}
		bad := expected(&s, schema(EVERYTHING))
		refused(t, bad[:])
		delete(bad)
	}
	// An unbound board never carries a signed history.
	s, ok := wb.state_clone(&b.s)
	testing.expect(t, ok)
	defer wb.state_release(&s)
	s.handover.bound = false
	_, why := encode_image(&s, context.allocator)
	testing.expect_value(t, why, wb.Reason.Corrupt)
}

// Two records on distinct tasks never share a consumed source identity. The
// untouched pair loads, so only the shared identity causes each refusal.
@(private = "file")
consumed_sources :: proc(t: ^testing.T) {
	b := build(t, {.Attempt})
	defer wb.state_release(&b.s)
	second := edit(t, &b.s, wb.Create{alpha(), .Task, "second", 0}).task
	edit(t, &b.s, wb.Set_Status{second, .In_Progress, 0})
	edit(t, &b.s, wb.Set_Status{second, .Waiting_User, 1})
	row := &b.s.tasks[wb.find_task(&b.s, second)]
	cmd := b.take
	cmd.task, cmd.revision, cmd.expected_version = second, row.revision, b.s.version
	src := &cmd.source
	src.task, src.revision, src.edit_version = u64(second), row.revision, row.edit_version
	src.content = ta.Digest(wb.task_content(row))
	src.handover, src.source_attempt, src.source_session = txt("h2"), txt("old-attempt-2"), txt("old-session-2")
	src.digest = ta.source_digest(src^)
	cmd.decision = txt("decision-2")
	cmd.binding.attempt, cmd.binding.session = txt("attempt-2"), txt("session-2")
	testing.expect_value(t, wb.attempt_apply(&b.s, &cmd).reason, ta.Reason.None)
	if len(b.s.attempts) != 2 {testing.fail_now(t, "the second claim was not admitted")}

	good := expected(&b.s, schema({.Attempt}))
	defer delete(good)
	loaded, why := decode_image(good[:], context.allocator, true)
	testing.expect_value(t, why, wb.Reason.None)
	if why == .None {wb.state_release(&loaded)}

	for shared in 0 ..< 2 {
		s, ok := wb.state_clone(&b.s)
		testing.expect(t, ok)
		defer wb.state_release(&s)
		first, other := &s.attempts[0].source, &s.attempts[1].source
		if shared == 0 {
			other.source_attempt = first.source_attempt
		} else {
			other.source_session = first.source_session
		}
		other.digest = ta.source_digest(other^)
		bad := expected(&s, schema({.Attempt}))
		refused(t, bad[:])
		delete(bad)
	}
}

// A copied image never loads under another directory identity.
@(private = "file")
foreign_copy :: proc(t: ^testing.T) {
	for parts in ([]Parts{{.Managed}, {.Attempt}}) {
		root := make_root(t)
		defer drop_root(root)
		st := open_root(t, root)
		defer close(st)
		b := build(t, parts)
		defer wb.state_release(&b.s)
		image, why := encode_image(&b.s, context.allocator)
		testing.expect_value(t, why, wb.Reason.None)
		defer delete(image)
		testing.expect_value(t, publish(st, image, b.s.version), wb.Reason.None)
		s, lwhy := snapshot(st)
		testing.expect_value(t, lwhy, wb.Reason.Foreign_Store)
		if lwhy == .None {wb.state_release(&s)}
	}
}

@(private = "file")
refused_edits :: proc(t: ^testing.T) {
	b := build(t, EVERYTHING)
	defer wb.state_release(&b.s)
	digest := wb.state_digest(&b.s)
	stale := wb.apply(&b.s, b.s.version - 1, wb.Add_Comment{b.other, "stale", 0})
	testing.expect_value(t, stale.reason, wb.Reason.Stale_Version)
	for cmd in ([]wb.Command{wb.Retitle{b.claimed, "bypass"}, wb.Retitle{b.managed, "bypass"}}) {
		testing.expect_value(t, wb.apply(&b.s, b.s.version, cmd).reason, wb.Reason.Managed_Task)
	}
	retry := b.take
	retry.op, retry.payload = .Receipt, ta.sha256(transmute([]u8)string("changed"))
	testing.expect(t, wb.attempt_apply(&b.s, &retry).reason != .None)
	testing.expect_value(t, wb.state_digest(&b.s), digest)
}

// Fails every allocation after the first `left` ones.
@(private = "file")
Budget :: struct {
	left:    int,
	backing: mem.Allocator,
}

@(private = "file")
budget_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	b := (^Budget)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if b.left == 0 {return nil, .Out_Of_Memory}
		b.left -= 1
	}
	return b.backing.procedure(b.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// The test runner tracks memory, so each partial result must be released.
@(private = "file")
allocation_failures :: proc(t: ^testing.T) {
	b := build(t, EVERYTHING)
	defer wb.state_release(&b.s)
	digest := wb.state_digest(&b.s)
	good, why := encode_image(&b.s, context.allocator)
	testing.expect_value(t, why, wb.Reason.None)
	defer delete(good)
	LIMIT :: 1000
	budget := Budget{backing = context.allocator}
	failing := mem.Allocator{budget_proc, &budget}

	// An input past the image bound is refused before anything is allocated:
	// with no budget left a later refusal would report Out_Of_Memory.
	oversized := make([]u8, wb.MAX_IMAGE + 1)
	defer delete(oversized)
	copy(oversized, good)
	_, big := decode_image(oversized, failing, true)
	testing.expect_value(t, big, wb.Reason.Corrupt)

	for n in 0 ..< LIMIT {
		budget.left = n
		clone, ok := wb.state_clone(&b.s, failing)
		if !ok {continue}
		testing.expect(t, n > 0)
		testing.expect_value(t, wb.state_digest(&clone), digest)
		wb.state_release(&clone)
		break
	}
	for n in 0 ..< LIMIT {
		budget.left = n
		s, dwhy := decode_image(good, failing, true)
		if dwhy != .None {continue}
		testing.expect(t, n > 0)
		testing.expect_value(t, wb.state_digest(&s), digest)
		wb.state_release(&s)
		break
	}
	for n in 0 ..< LIMIT {
		budget.left = n
		image, ewhy := encode_image(&b.s, failing)
		if ewhy != .None {
			testing.expect_value(t, ewhy, wb.Reason.Out_Of_Memory)
			continue
		}
		testing.expect(t, n > 0)
		testing.expect_value(t, string(image), string(good))
		delete(image, failing)
		break
	}
	testing.expect_value(t, wb.state_digest(&b.s), digest)
}

@(test)
joint_board_image_reject :: proc(t: ^testing.T) {
	for parts in ([]Parts{{}, {.Delegated}, {.Managed, .Session}, {.Attempt}, EVERYTHING - {.Links}, EVERYTHING}) {
		damaged_bytes(t, parts)
	}
	damaged_links(t)
	damaged_records(t)
	consumed_sources(t)
	foreign_copy(t)
	refused_edits(t)
	allocation_failures(t)
}
