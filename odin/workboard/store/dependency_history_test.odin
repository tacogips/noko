#+test
#+build darwin
package store

// Prerequisite pairs joined with every earlier board schema, the signed
// histories, external links and a live then settled attempt. Expected bytes are
// the dependency-free image plus pairs written here. Keys, identities and
// directories are synthetic and offline.

import wb ".."
import ta "../../taskattempt"
import "core:crypto/ed25519"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
Dh_Part :: enum {Managed, Delegated, Session, Attempt, Links}
@(private = "file")
Dh_Parts :: bit_set[Dh_Part]
@(private = "file")
DH_ALL :: Dh_Parts{.Managed, .Delegated, .Session, .Attempt, .Links}

@(private = "file")
Dh_Signer :: struct {
	key: ed25519.Private_Key,
	pub: wb.Key,
}

@(private = "file")
Dh_Board :: struct {
	s:                                  wb.State,
	managed, delegated, claimed, other: wb.Task_ID,
	owner, worker, reviewer:            Dh_Signer,
	take:                               wb.Attempt_Command,
}

@(private = "file")
dh_signer :: proc(seed: u8) -> (a: Dh_Signer) {
	raw: [32]u8
	raw[0] = seed
	if !ed25519.private_key_set_bytes(&a.key, raw[:]) {panic("synthetic private key rejected")}
	pub: ed25519.Public_Key
	ed25519.public_key_set_priv(&pub, &a.key)
	ed25519.public_key_bytes(&pub, a.pub[:])
	return
}

@(private = "file")
dh_topic :: proc() -> wb.Topic_ID {
	t, _ := wb.topic_make("topic:alpha")
	return t
}

@(private = "file")
dh_text :: proc(s: string) -> ta.Text {
	t, _ := ta.text_make(s)
	return t
}

@(private = "file")
dh_edit :: proc(t: ^testing.T, s: ^wb.State, cmd: wb.Command, loc := #caller_location) -> wb.Result {
	r := wb.apply(s, s.version, cmd)
	testing.expect_value(t, r.reason, wb.Reason.None, loc = loc)
	return r
}

@(private = "file")
dh_status :: proc(s: ^wb.State, id: wb.Task_ID, to: wb.Status) -> wb.Reason {
	return wb.apply(s, s.version, wb.Set_Status{id, to, s.tasks[wb.find_task(s, id)].revision}).reason
}

@(private = "file")
dh_request :: proc(b: ^Dh_Board, task: wb.Task_ID, action: wb.Action, actor: wb.Key) -> (req: wb.Request) {
	row := &b.s.tasks[wb.find_task(&b.s, task)]
	h := &b.s.handover
	req.action, req.topic, req.task, req.actor = action, row.topic, task, actor
	req.device, req.inode = h.device, h.inode
	req.version, req.revision, req.content = b.s.version, row.revision, wb.task_content(row)
	req.nonce[0] = 7
	if i := wb.managed_index(h, task); i >= 0 {
		m := h.tasks[i]
		req.generation, req.attempt, req.prev = m.generation, m.attempt, m.head
	}
	return
}

@(private = "file")
dh_sign :: proc(who: ^Dh_Signer, req: ^wb.Request) -> (sig: wb.Signature) {
	canon := wb.request_canonical(req)
	defer delete(canon)
	ed25519.sign(&who.key, canon, sig[:])
	return
}

@(private = "file")
dh_signed :: proc(b: ^Dh_Board, who: ^Dh_Signer, req: wb.Request) -> wb.Reason {
	local := req
	return wb.handover_apply(&b.s, b.s.version, local, dh_sign(who, &local)).reason
}

@(private = "file")
dh_assign :: proc(b: ^Dh_Board) -> wb.Request {
	req := dh_request(b, b.managed, .Assign, b.owner.pub)
	req.worker, req.reviewer = b.worker.pub, b.reviewer.pub
	return req
}

@(private = "file")
dh_run_facts :: proc() -> wb.Run_Facts {
	run := wb.Run_Facts{device = 31, inode = 32, run_id = 5, revision = 1}
	run.definition[0], run.policy[0], run.digest[0] = 1, 2, 3
	return run
}

@(private = "file")
dh_session :: proc(t: ^testing.T, b: ^Dh_Board, action: wb.Session_Action) {
	row := &b.s.tasks[wb.find_task(&b.s, b.managed)]
	m := b.s.handover.tasks[wb.managed_index(&b.s.handover, b.managed)]
	run := dh_run_facts()
	in_: wb.Session_Intent
	in_.action, in_.topic, in_.task, in_.actor = action, row.topic, b.managed, b.owner.pub
	in_.nonce, in_.device, in_.inode = b.s.handover.nonce, b.s.handover.device, b.s.handover.inode
	in_.run_device, in_.run_inode, in_.run_id = run.device, run.inode, run.run_id
	in_.definition, in_.policy = run.definition, run.policy
	in_.run_revision, in_.run_digest = run.revision, run.digest
	in_.version, in_.revision, in_.edit_version = b.s.version, row.revision, row.edit_version
	in_.content, in_.head = wb.task_content(row), m.head
	in_.generation, in_.attempt = m.generation, m.attempt
	if action == .Request {in_.reason, in_.sinks = "later", {.File}}
	canon := wb.session_canonical(&in_)
	defer delete(canon)
	sig: wb.Signature
	ed25519.sign(&b.owner.key, canon, sig[:])
	r := wb.session_apply(&b.s, b.s.version, in_, sig, run, 50)
	testing.expect_value(t, r.reason, wb.Session_Reason.None)
}

@(private = "file")
dh_delegate :: proc(t: ^testing.T, b: ^Dh_Board) {
	policy := wb.Policy_Facts{device = 21, inode = 22, bot = 42, revision = 1, active = true}
	req := dh_request(b, b.delegated, .Assign, b.owner.pub)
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
	r := wb.delegation_apply(&b.s, b.s.version, req, dh_sign(&b.owner, &req), 100, policy)
	testing.expect_value(t, r.reason, wb.Reason.None)
}

@(private = "file")
dh_take_command :: proc(b: ^Dh_Board) -> wb.Attempt_Command {
	row := &b.s.tasks[wb.find_task(&b.s, b.claimed)]
	h := &b.s.handover
	src := ta.Source{
		topic = dh_text("topic:alpha"), task = u64(b.claimed), revision = row.revision, edit_version = row.edit_version,
		content = ta.Digest(wb.task_content(row)), device = h.device, inode = h.inode, handover = dh_text("h1"),
		source_attempt = dh_text("old-attempt"), source_session = dh_text("old-session"), generation = 1, fence = 4,
		superseded = 4, workflow = dh_text("flow"), resume_step = dh_text("implement"), outcome = dh_text("reconciled"),
	}
	src.required.n, src.required.at[0] = 1, dh_text("implement")
	src.deliverables.n, src.deliverables.at[0] = 1, dh_text("report")
	src.digest = ta.source_digest(src)
	return wb.Attempt_Command{
		op = .Take, expected_version = b.s.version, revision = row.revision, topic = dh_topic(), task = b.claimed,
		device = h.device, inode = h.inode, now_ms = 1000, source = src, decision = dh_text("decision"),
		credential = ta.sha256(transmute([]u8)string("lease")),
		binding = ta.Binding{actor = dh_text("alice"), host = dh_text("host-1"), attempt = dh_text("attempt"), session = dh_text("session")},
	}
}

@(private = "file")
dh_finish_command :: proc(b: ^Dh_Board) -> wb.Attempt_Command {
	c := b.take
	c.op, c.now_ms, c.expected_version = .Finish, 3000, b.s.version
	c.revision = b.s.tasks[wb.find_task(&b.s, b.claimed)].revision
	c.binding.generation, c.binding.fence = 2, 5
	c.payload = ta.sha256(transmute([]u8)string("payload"))
	e := ta.Evidence{
		session = c.binding.session, workflow = dh_text("flow"), completed = true,
		started_ms = 1000, ended_ms = 2000, step_count = 1, snapshot_ok = true,
	}
	e.steps[0] = ta.Step{id = dh_text("implement"), execution = dh_text("e1"), completed = true, verified = true}
	e.observed.n = 1
	e.observed.at[0] = ta.Item{id = dh_text("report"), length = 4, digest = ta.sha256(transmute([]u8)string("done"))}
	e.granted = e.observed
	c.evidence = e
	return c
}

// Four tasks: a managed one, a delegated one, a waiting one for the attempt and
// a Backlog one that serves as the unfinished prerequisite.
@(private = "file")
dh_build :: proc(t: ^testing.T, parts: Dh_Parts, device: u64 = 11, inode: u64 = 12) -> (b: Dh_Board) {
	b.s = wb.state_init()
	b.s.handover.device, b.s.handover.inode = device, inode
	b.owner, b.worker, b.reviewer = dh_signer(1), dh_signer(2), dh_signer(3)
	for id in ([]^wb.Task_ID{&b.managed, &b.delegated, &b.claimed, &b.other}) {
		id^ = dh_edit(t, &b.s, wb.Create{dh_topic(), .Task, "item", 0}).task
	}
	dh_edit(t, &b.s, wb.Set_Status{b.managed, .Todo, 0})
	dh_edit(t, &b.s, wb.Set_Status{b.delegated, .Todo, 0})
	dh_edit(t, &b.s, wb.Set_Status{b.claimed, .In_Progress, 0})
	dh_edit(t, &b.s, wb.Set_Status{b.claimed, .Waiting_User, 1})
	if .Managed in parts {
		req := dh_assign(&b)
		testing.expect_value(t, dh_signed(&b, &b.owner, req), wb.Reason.None)
	}
	if .Delegated in parts {dh_delegate(t, &b)}
	if .Session in parts {
		dh_session(t, &b, .Bind)
		dh_session(t, &b, .Request)
	}
	if .Attempt in parts {
		b.take = dh_take_command(&b)
		cmd := b.take
		testing.expect_value(t, wb.attempt_apply(&b.s, &cmd).reason, ta.Reason.None)
	}
	if .Links in parts {
		dh_edit(t, &b.s, wb.Add_External{dh_topic(), b.managed, .Note, "evidence"})
		dh_edit(t, &b.s, wb.Add_External{dh_topic(), b.claimed, .Drone, "drone-7"})
	}
	return
}

// ---- independent expected bytes -------------------------------------------

@(private = "file")
dh_le :: proc(out: ^[dynamic]u8, v: u64, width: int) {
	for i in 0 ..< width {append(out, u8(v >> (8 * u64(i))))}
}

@(private = "file")
dh_envelope :: proc(inner: []u8, count: u64, pairs: []wb.Dependency) -> (out: [dynamic]u8) {
	append(&out, "NKWB0011")
	dh_le(&out, u64(len(inner)), 4)
	append(&out, ..inner)
	dh_pairs(&out, count, pairs)
	return
}

@(private = "file")
dh_pairs :: proc(out: ^[dynamic]u8, count: u64, pairs: []wb.Dependency) {
	dh_le(out, count, 4)
	for d in pairs {
		dh_le(out, u64(d.task), 8)
		dh_le(out, u64(d.required), 8)
	}
}

// The image of a board with pairs, derived from its image without any.
@(private = "file")
dh_expected :: proc(base: []u8, pairs: []wb.Dependency) -> (out: [dynamic]u8) {
	switch string(base[:8]) {
	case "NKWB0001": append(&out, "NKWB0008")
	case "NKWB0002": append(&out, "NKWB0010")
	case: return dh_envelope(base, u64(len(pairs)), pairs)
	}
	append(&out, ..base[8:])
	dh_pairs(&out, u64(len(pairs)), pairs)
	return
}

@(private = "file")
dh_refused :: proc(t: ^testing.T, data: []u8, loc := #caller_location) {
	s, why := decode_image(data, context.allocator, true)
	testing.expect(t, why != .None, loc = loc)
	if why == .None {wb.state_release(&s)}
}

@(private = "file")
dh_image :: proc(t: ^testing.T, s: ^wb.State, loc := #caller_location) -> []u8 {
	image, why := encode_image(s, context.allocator)
	testing.expect_value(t, why, wb.Reason.None, loc = loc)
	return image
}

// ---- round trips over every base, kind and external combination -------------

@(private = "file")
dh_round_trip :: proc(t: ^testing.T, parts: Dh_Parts) {
	b := dh_build(t, parts)
	defer wb.state_release(&b.s)
	base := dh_image(t, &b.s)
	defer delete(base)
	version := b.s.version

	dh_edit(t, &b.s, wb.Add_Dependency{dh_topic(), b.managed, b.other})
	dh_edit(t, &b.s, wb.Add_Dependency{dh_topic(), b.claimed, b.other})
	b.s.version = version
	image := dh_image(t, &b.s)
	defer delete(image)
	pairs := []wb.Dependency{{b.managed, b.other}, {b.claimed, b.other}}
	want := dh_expected(base, pairs)
	defer delete(want)
	testing.expectf(t, string(image) == string(want[:]), "%v bytes differ", parts)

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
	defer wb.state_release(&clone)
	testing.expect_value(t, wb.state_digest(&clone), digest)
	clone.deps[0].required = b.delegated
	testing.expect(t, wb.state_digest(&clone) != digest)
	testing.expect_value(t, b.s.deps[0].required, b.other)

	back, bwhy := decode_image(image, context.allocator, true)
	testing.expectf(t, bwhy == .None, "%v decode %v", parts, bwhy)
	if bwhy != .None {return}
	defer wb.state_release(&back)
	testing.expect_value(t, wb.state_digest(&back), digest)
	again := dh_image(t, &back)
	defer delete(again)
	testing.expect_value(t, string(again), string(image))

	// Removing the last edge restores the earlier image exactly.
	dh_edit(t, &back, wb.Remove_Dependency{dh_topic(), b.claimed, b.other})
	dh_edit(t, &back, wb.Remove_Dependency{dh_topic(), b.managed, b.other})
	back.version = version
	removed := dh_image(t, &back)
	defer delete(removed)
	testing.expectf(t, string(removed) == string(base), "%v last edge removal differs", parts)

	// Proper prefixes, trailing bytes and every other final magic digit.
	for n in 0 ..< len(image) {dh_refused(t, image[:n])}
	longer := make([]u8, len(image) + 1)
	defer delete(longer)
	copy(longer, image)
	dh_refused(t, longer)
	for digit in u8('0') ..= u8('9') {
		if digit == image[7] {continue}
		copy(longer, image)
		longer[7] = digit
		dh_refused(t, longer[:len(image)])
	}
}

@(test)
dependency_history_round_trips :: proc(t: ^testing.T) {
	for bits in 0 ..< 32 {
		parts: Dh_Parts
		for p in Dh_Part {
			if bits & (1 << uint(p)) != 0 {parts += {p}}
		}
		// A session needs a managed assignment.
		if .Session in parts && .Managed not_in parts {continue}
		dh_round_trip(t, parts)
	}
}

// ---- refusals ----------------------------------------------------------------

@(test)
dependency_images_refuse_noncanonical_forms :: proc(t: ^testing.T) {
	b := dh_build(t, {})
	defer wb.state_release(&b.s)
	base := dh_image(t, &b.s)
	defer delete(base)
	one := []wb.Dependency{{b.managed, b.other}}
	low, high := wb.Dependency{b.managed, b.other}, wb.Dependency{b.claimed, b.other}

	Case :: struct {
		count: u64,
		pairs: []wb.Dependency,
	}
	cases := []Case {
		{0, nil},
		{u64(wb.MAX_DEPS) + 1, one},
		{0xffff_ffff, one},
		{2, one},
		{1, {{0, b.other}}},
		{1, {{b.managed, 0}}},
		{2, {low, low}},
		{2, {high, low}},
	}
	for c in cases {
		bad: [dynamic]u8
		append(&bad, "NKWB0008")
		append(&bad, ..base[8:])
		dh_pairs(&bad, c.count, c.pairs)
		dh_refused(t, bad[:])
		delete(bad)
	}

	// The envelope never holds a plain, managed, extended or enveloped image.
	plain := dh_expected(base, one)
	defer delete(plain)
	linked := dh_build(t, {.Links})
	defer wb.state_release(&linked.s)
	wrapped := dh_image(t, &linked.s)
	defer delete(wrapped)
	enveloped := dh_expected(wrapped, one)
	defer delete(enveloped)
	managed := dh_build(t, {.Managed})
	defer wb.state_release(&managed.s)
	signed := dh_image(t, &managed.s)
	defer delete(signed)
	signed_pairs := dh_expected(signed, one)
	defer delete(signed_pairs)
	for inner in ([][]u8{base, plain[:], signed, signed_pairs[:], enveloped[:]}) {
		nested := dh_envelope(inner, 1, one)
		dh_refused(t, nested[:])
		delete(nested)
	}

	// A kind byte that disagrees with the enveloped attempt sections.
	claimed := dh_build(t, {.Attempt})
	defer wb.state_release(&claimed.s)
	dh_edit(t, &claimed.s, wb.Add_Dependency{dh_topic(), claimed.claimed, claimed.other})
	attempt := dh_image(t, &claimed.s)
	defer delete(attempt)
	at := ENVELOPE_BYTES + base_size(&claimed.s)
	testing.expect_value(t, attempt[at], KIND_PLAIN)
	for kind in u8(1) ..= u8(5) {
		attempt[at] = kind
		dh_refused(t, attempt)
	}

	// The writer refuses what the reader would refuse.
	bad, ok := wb.state_clone(&b.s)
	testing.expect(t, ok)
	defer wb.state_release(&bad)
	for pairs in ([][]wb.Dependency{{high, low}, {low, low}, {{0, b.other}}}) {
		clear(&bad.deps)
		append(&bad.deps, ..pairs)
		_, why := encode_image(&bad, context.allocator)
		testing.expect_value(t, why, wb.Reason.Corrupt)
	}
	clear(&bad.deps)
	for i in 0 ..= wb.MAX_DEPS {append(&bad.deps, wb.Dependency{wb.Task_ID(i + 1), b.other})}
	_, why := encode_image(&bad, context.allocator)
	testing.expect_value(t, why, wb.Reason.Overflow)
}

// Flips one byte of a signature where it sits in the image and restores it.
@(private = "file")
dh_damaged :: proc(t: ^testing.T, image, sig: []u8, loc := #caller_location) {
	at := strings.index(string(image), string(sig))
	testing.expect(t, at >= 0, loc = loc)
	if at < 0 {return}
	image[at] ~= 1
	dh_refused(t, image, loc)
	image[at] ~= 1
}

@(test)
dependency_images_refuse_damaged_history_and_wrapper_fields :: proc(t: ^testing.T) {
	for parts in ([]Dh_Parts{{.Links}, {.Links, .Managed, .Session}, DH_ALL}) {
		b := dh_build(t, parts)
		defer wb.state_release(&b.s)
		dh_edit(t, &b.s, wb.Add_Dependency{dh_topic(), b.claimed, b.other})
		image := dh_image(t, &b.s)
		defer delete(image)
		testing.expect_value(t, string(image[:len(MAGIC_WRAPPED_DEPS)]), MAGIC_WRAPPED_DEPS)

		for &e in b.s.handover.log {dh_damaged(t, image, e.sig[:])}
		for &e in b.s.handover.sessions {dh_damaged(t, image, e.sig[:])}

		// The wrapper tag must name the schema it holds.
		at := ENVELOPE_BYTES + len(MAGIC_EXTERNAL)
		tag := image[at]
		for other in u8(0) ..= TAG_ATTEMPTS + 1 {
			if other == tag {continue}
			image[at] = other
			dh_refused(t, image)
		}
		image[at] = tag

		// The envelope length must end exactly where the pairs begin.
		length := image[len(MAGIC_WRAPPED_DEPS)]
		for other in ([]u8{length - 1, length + 1}) {
			image[len(MAGIC_WRAPPED_DEPS)] = other
			dh_refused(t, image)
		}
		image[len(MAGIC_WRAPPED_DEPS)] = length

		// Every change above was undone.
		s, why := decode_image(image, context.allocator, true)
		testing.expect_value(t, why, wb.Reason.None)
		if why == .None {wb.state_release(&s)}
	}
}

// ---- gates -------------------------------------------------------------------

@(test)
dependency_gates_block_starts_and_done_does_not_bridge :: proc(t: ^testing.T) {
	b := dh_build(t, {})
	defer wb.state_release(&b.s)
	// managed needs delegated, which is Done but still needs other.
	testing.expect_value(t, dh_status(&b.s, b.delegated, .In_Progress), wb.Reason.None)
	testing.expect_value(t, dh_status(&b.s, b.delegated, .Done), wb.Reason.None)
	dh_edit(t, &b.s, wb.Add_Dependency{dh_topic(), b.managed, b.delegated})
	dh_edit(t, &b.s, wb.Add_Dependency{dh_topic(), b.delegated, b.other})
	digest := wb.state_digest(&b.s)
	testing.expect_value(t, dh_status(&b.s, b.managed, .In_Progress), wb.Reason.Unsatisfied_Dependency)
	testing.expect_value(t, dh_signed(&b, &b.owner, dh_assign(&b)), wb.Reason.Unsatisfied_Dependency)
	testing.expect_value(t, wb.state_digest(&b.s), digest)

	dh_edit(t, &b.s, wb.Add_Dependency{dh_topic(), b.claimed, b.other})
	take := dh_take_command(&b)
	blocked := wb.attempt_apply(&b.s, &take)
	testing.expect_value(t, blocked.board, wb.Reason.Unsatisfied_Dependency)
	testing.expect(t, !blocked.changed)
	testing.expect_value(t, len(b.s.attempts), 0)
}

@(test)
dependency_gate_guards_signed_acceptance :: proc(t: ^testing.T) {
	b := dh_build(t, {.Managed})
	defer wb.state_release(&b.s)
	deliver := dh_request(&b, b.managed, .Deliver, b.worker.pub)
	deliver.payload = transmute([]u8)string("report")
	testing.expect_value(t, dh_signed(&b, &b.worker, deliver), wb.Reason.None)
	dh_edit(t, &b.s, wb.Add_Dependency{dh_topic(), b.managed, b.other})

	accept := dh_request(&b, b.managed, .Accept, b.reviewer.pub)
	accept.ref = b.s.handover.tasks[wb.managed_index(&b.s.handover, b.managed)].delivery
	digest := wb.state_digest(&b.s)
	testing.expect_value(t, dh_signed(&b, &b.reviewer, accept), wb.Reason.Unsatisfied_Dependency)
	testing.expect_value(t, wb.state_digest(&b.s), digest)

	dh_edit(t, &b.s, wb.Remove_Dependency{dh_topic(), b.managed, b.other})
	accept.version = b.s.version
	testing.expect_value(t, dh_signed(&b, &b.reviewer, accept), wb.Reason.None)
}

// ---- the store: live then settled attempt, reopen and failed publication -----

@(private = "file")
dh_make_root :: proc(t: ^testing.T) -> cstring {
	base := posix.getenv("TMPDIR")
	testing.expect(t, base != nil)
	buf: [512]u8
	n := copy(buf[:len(buf) - 1], fmt.tprintf("%s/dependency-board.XXXXXX", string(base)))
	if base == nil || posix.mkdtemp(raw_data(buf[:])) == nil {testing.fail_now(t, "cannot create the private board directory")}
	return strings.clone_to_cstring(string(buf[:n]), context.temp_allocator)
}

@(private = "file")
dh_drop_root :: proc(root: cstring) {
	posix.unlink(fmt.ctprintf("%s/%s", root, IMAGE_NAME))
	posix.rmdir(root)
}

@(private = "file")
dh_open :: proc(t: ^testing.T, root: cstring) -> ^Store {
	fd := i32(posix.open(root, {.DIRECTORY, .CLOEXEC}))
	defer posix_close(fd)
	st, why := open(fd)
	if why != .None {testing.fail_now(t, "cannot open the private board")}
	return st
}

// The committed bytes. The caller releases them.
@(private = "file")
dh_committed :: proc(t: ^testing.T, st: ^Store) -> []u8 {
	fd := i32(posix_open_image(st.dir))
	defer posix_close(fd)
	m, ok := fd_meta(fd)
	testing.expect(t, ok)
	buf := make([]u8, int(m.size))
	testing.expect(t, read_all(fd, buf))
	return buf
}

@(private = "file")
dh_reload :: proc(t: ^testing.T, st: ^Store, b: ^Dh_Board) {
	next, why := snapshot(st)
	testing.expect_value(t, why, wb.Reason.None)
	if why != .None {return}
	wb.state_release(&b.s)
	b.s = next
}

@(test)
dependency_history_survives_reopen_settlement_and_failed_publication :: proc(t: ^testing.T) {
	root := dh_make_root(t)
	defer dh_drop_root(root)
	st := dh_open(t, root)
	device, inode := identity(st)
	b := dh_build(t, DH_ALL, device, inode)
	defer wb.state_release(&b.s)
	first := dh_image(t, &b.s)
	defer delete(first)
	testing.expect_value(t, publish(st, first, b.s.version), wb.Reason.None)

	// An edge added under a running attempt survives reopen and stops its finish.
	added := apply(st, b.s.version, wb.Add_Dependency{dh_topic(), b.claimed, b.other})
	testing.expect_value(t, added.reason, wb.Reason.None)
	close(st)
	st = dh_open(t, root)
	defer close(st)
	dh_reload(t, st, &b)
	testing.expect_value(t, len(b.s.deps), 1)
	finish := dh_finish_command(&b)
	before := dh_committed(t, st)
	defer delete(before)
	held := attempt_apply(st, &finish)
	testing.expect_value(t, held.board, wb.Reason.Unsatisfied_Dependency)
	testing.expect(t, !held.changed)
	unchanged := dh_committed(t, st)
	defer delete(unchanged)
	testing.expect_value(t, string(unchanged), string(before))

	// The heartbeat of the same attempt stays open.
	beat := finish
	beat.op, beat.now_ms = .Beat, 2000
	testing.expect_value(t, attempt_apply(st, &beat).reason, ta.Reason.None)
	dh_reload(t, st, &b)
	testing.expect_value(t, apply(st, b.s.version, wb.Remove_Dependency{dh_topic(), b.claimed, b.other}).reason, wb.Reason.None)
	dh_reload(t, st, &b)
	finish = dh_finish_command(&b)
	done := attempt_apply(st, &finish)
	testing.expect_value(t, done.board, wb.Reason.None)
	testing.expect_value(t, done.reason, ta.Reason.None)
	testing.expect(t, done.changed)

	// A later edge and an unrelated write never deny the exact retry.
	dh_reload(t, st, &b)
	testing.expect_value(t, apply(st, b.s.version, wb.Add_Dependency{dh_topic(), b.claimed, b.other}).reason, wb.Reason.None)
	dh_reload(t, st, &b)
	testing.expect_value(t, apply(st, b.s.version, wb.Add_Comment{b.other, "unrelated", 0}).reason, wb.Reason.None)
	dh_reload(t, st, &b)
	settled := dh_committed(t, st)
	defer delete(settled)
	retried := attempt_apply(st, &finish)
	testing.expect_value(t, retried.board, wb.Reason.None)
	testing.expect_value(t, retried.reason, ta.Reason.None)
	testing.expect(t, !retried.changed)
	replayed := dh_committed(t, st)
	defer delete(replayed)
	testing.expect_value(t, string(replayed), string(settled))
	testing.expect_value(t, len(b.s.deps), 1)
	testing.expect_value(t, len(b.s.externals), 2)
	testing.expect_value(t, len(b.s.handover.sessions), 2)
	testing.expect_value(t, len(b.s.attempts), 1)

	// Each publication cut leaves the old image or reports an unknown commit.
	for cut in 1 ..= 32 {
		old := dh_committed(t, st)
		defer delete(old)
		st.cut = cut
		r := apply(st, b.s.version, wb.Add_Dependency{dh_topic(), b.managed, b.other})
		st.cut = 0
		if r.reason == .None {break}
		now := dh_committed(t, st)
		defer delete(now)
		if r.reason == .Indeterminate {
			dh_reload(t, st, &b)
			if len(b.s.deps) == 2 {break}
		}
		testing.expect_value(t, string(now), string(old))
		testing.expect(t, cut < 32, "publication never succeeded")
	}
	dh_reload(t, st, &b)
	testing.expect_value(t, len(b.s.deps), 2)
}

@(test)
dependency_history_refuses_a_foreign_directory :: proc(t: ^testing.T) {
	for parts in ([]Dh_Parts{{.Managed}, {.Attempt}, DH_ALL}) {
		home := dh_make_root(t)
		defer dh_drop_root(home)
		away := dh_make_root(t)
		defer dh_drop_root(away)
		owner := dh_open(t, home)
		defer close(owner)
		device, inode := identity(owner)
		b := dh_build(t, parts, device, inode)
		defer wb.state_release(&b.s)
		dh_edit(t, &b.s, wb.Add_Dependency{dh_topic(), b.claimed, b.other})
		image := dh_image(t, &b.s)
		defer delete(image)

		// A copy of the image in another directory is neither read nor edited.
		st := dh_open(t, away)
		defer close(st)
		testing.expect_value(t, publish(st, image, b.s.version), wb.Reason.None)
		seen, why := snapshot(st)
		testing.expect_value(t, why, wb.Reason.Foreign_Store)
		if why == .None {wb.state_release(&seen)}
		edited := apply(st, b.s.version, wb.Remove_Dependency{dh_topic(), b.claimed, b.other})
		testing.expect_value(t, edited.reason, wb.Reason.Foreign_Store)
		kept := dh_committed(t, st)
		defer delete(kept)
		testing.expect_value(t, string(kept), string(image))
	}
}

// ---- allocation failures -------------------------------------------------------

// Fails every allocation after the first `left` ones.
@(private = "file")
Dh_Budget :: struct {
	left:    int,
	asked:   int, // every allocation and resize request, refused or granted
	backing: mem.Allocator,
}

@(private = "file")
dh_budget_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	b := (^Dh_Budget)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		b.asked += 1
		if b.left == 0 {return nil, .Out_Of_Memory}
		b.left -= 1
	}
	return b.backing.procedure(b.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
dependency_history_releases_partial_results :: proc(t: ^testing.T) {
	b := dh_build(t, DH_ALL)
	defer wb.state_release(&b.s)
	dh_edit(t, &b.s, wb.Add_Dependency{dh_topic(), b.claimed, b.other})
	digest := wb.state_digest(&b.s)
	good := dh_image(t, &b.s)
	defer delete(good)
	LIMIT :: 1000
	budget := Dh_Budget{backing = context.allocator}
	failing := mem.Allocator{dh_budget_proc, &budget}

	done := 0
	for n in 0 ..< LIMIT {
		budget.left = n
		clone, ok := wb.state_clone(&b.s, failing)
		if !ok {continue}
		testing.expect_value(t, wb.state_digest(&clone), digest)
		wb.state_release(&clone)
		done += 1
		break
	}
	for n in 0 ..< LIMIT {
		budget.left = n
		s, why := decode_image(good, failing, true)
		if why != .None {continue}
		testing.expect_value(t, wb.state_digest(&s), digest)
		wb.state_release(&s)
		done += 1
		break
	}
	for n in 0 ..< LIMIT {
		budget.left = n
		image, why := encode_image(&b.s, failing)
		if why != .None {
			testing.expect_value(t, why, wb.Reason.Out_Of_Memory)
			continue
		}
		testing.expect_value(t, string(image), string(good))
		delete(image, failing)
		done += 1
		break
	}
	testing.expect_value(t, done, 3)
	testing.expect_value(t, wb.state_digest(&b.s), digest)
}

// Sizing, writing and comparing signed records use no storage of their own. A
// refused allocation is a resource failure: never a trap, a corrupt verdict or a
// partial image.
@(test)
dependency_history_codec_needs_no_temporary_growth :: proc(t: ^testing.T) {
	// An attempt is serialized through temporary storage of its own package, so
	// the signed histories are measured on a board without one.
	signed := dh_build(t, {.Managed, .Delegated, .Session})
	defer wb.state_release(&signed.s)
	dh_edit(t, &signed.s, wb.Add_Dependency{dh_topic(), signed.claimed, signed.other})
	signed_digest := wb.state_digest(&signed.s)
	signed_image := dh_image(t, &signed.s)
	defer delete(signed_image)
	denied := Dh_Budget{backing = context.allocator}
	refusing := mem.Allocator{dh_budget_proc, &denied}
	scratch := context.temp_allocator

	context.temp_allocator = refusing
	encoded, encode_why := encode_image(&signed.s, context.allocator)
	context.temp_allocator = scratch
	testing.expect_value(t, denied.asked, 0)
	testing.expect_value(t, encode_why, wb.Reason.None)
	testing.expect_value(t, string(encoded), string(signed_image))
	delete(encoded)

	context.temp_allocator = refusing
	decoded, decode_why := decode_image(signed_image, context.allocator, true)
	context.temp_allocator = scratch
	testing.expect_value(t, denied.asked, 0)
	if testing.expect_value(t, decode_why, wb.Reason.None) {
		testing.expect_value(t, wb.state_digest(&decoded), signed_digest)
		wb.state_release(&decoded)
	}
	testing.expect_value(t, wb.state_digest(&signed.s), signed_digest)

	// Every schema at once, under refused destination storage.
	b := dh_build(t, DH_ALL)
	defer wb.state_release(&b.s)
	dh_edit(t, &b.s, wb.Add_Dependency{dh_topic(), b.claimed, b.other})
	digest := wb.state_digest(&b.s)
	good := dh_image(t, &b.s)
	defer delete(good)
	LIMIT :: 1000
	done := 0
	budget := Dh_Budget{backing = context.allocator}
	failing := mem.Allocator{dh_budget_proc, &budget}
	for n in 0 ..< LIMIT {
		budget.left = n
		image, why := encode_image(&b.s, failing)
		if why != .None {
			testing.expect_value(t, why, wb.Reason.Out_Of_Memory)
			testing.expect(t, image == nil)
			continue
		}
		testing.expect_value(t, string(image), string(good))
		delete(image, failing)
		done += 1
		break
	}
	for n in 0 ..< LIMIT {
		budget.left = n
		s, why := decode_image(good, failing, true)
		if why != .None {
			testing.expect_value(t, why, wb.Reason.Out_Of_Memory)
			continue
		}
		testing.expect_value(t, wb.state_digest(&s), digest)
		wb.state_release(&s)
		done += 1
		break
	}
	testing.expect_value(t, done, 2)
	testing.expect_value(t, wb.state_digest(&b.s), digest)
}
