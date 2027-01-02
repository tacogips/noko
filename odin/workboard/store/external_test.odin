#+test
#+build darwin
package store

// Codec boundaries of the reference wrapper, including the private managed and
// delegated schemas. Keys and identities are synthetic.

import wb ".."
import "core:crypto/ed25519"
import "core:testing"

@(private = "file")
topic_a :: proc() -> wb.Topic_ID {
	t, _ := wb.topic_make("topic:a")
	return t
}

@(private = "file")
plain :: proc(t: ^testing.T) -> (s: wb.State, task: wb.Task_ID) {
	s = wb.state_init()
	task = wb.apply(&s, s.version, wb.Create{topic_a(), .Task, "item", 0}).task
	testing.expect(t, task != 0)
	return
}

@(private = "file")
refer :: proc(t: ^testing.T, s: ^wb.State, task: wb.Task_ID, kind: wb.Target_Kind, target: string) {
	r := wb.apply(s, s.version, wb.Add_External{topic_a(), task, kind, target})
	testing.expect_value(t, r.reason, wb.Reason.None)
	testing.expect(t, r.changed)
}

// Encode, decode through the private path and require identical bytes and
// identical logical content.
@(private = "file")
round_trip :: proc(t: ^testing.T, s: ^wb.State, magic: string, tag: u8) {
	image, why := encode_image(s, context.allocator)
	testing.expect_value(t, why, wb.Reason.None)
	defer delete(image)
	testing.expect_value(t, string(image[:8]), magic)
	if tag != 0 {testing.expect_value(t, image[8], tag)}
	back, bwhy := decode_image(image, context.allocator, true)
	testing.expect_value(t, bwhy, wb.Reason.None)
	if bwhy != .None {return}
	defer wb.state_release(&back)
	testing.expect_value(t, wb.state_digest(&back), wb.state_digest(s))
	again, awhy := encode_image(&back, context.allocator)
	testing.expect_value(t, awhy, wb.Reason.None)
	defer delete(again)
	testing.expect_value(t, string(again), string(image))
}

@(private = "file")
refused :: proc(t: ^testing.T, image: []u8, loc := #caller_location) {
	back, why := decode_image(image, context.allocator, true)
	testing.expect(t, why != .None, loc = loc)
	if why == .None {wb.state_release(&back)}
}

@(test)
empty_references_keep_the_first_schema :: proc(t: ^testing.T) {
	s, task := plain(t)
	defer wb.state_release(&s)
	round_trip(t, &s, MAGIC, 0)
	refer(t, &s, task, .Drone, "d")
	round_trip(t, &s, MAGIC_EXTERNAL, TAG_PLAIN)
	public, why := encode(&s)
	testing.expect_value(t, why, wb.Reason.None)
	defer delete(public)
	back, bwhy := decode(public)
	testing.expect_value(t, bwhy, wb.Reason.None)
	defer wb.state_release(&back)
	testing.expect_value(t, len(back.externals), 1)
	testing.expect_value(t, encoded_size(&s), len(public))
}

@(test)
wrapper_rejects_every_damaged_form :: proc(t: ^testing.T) {
	s, task := plain(t)
	defer wb.state_release(&s)
	refer(t, &s, task, .Drone, "a")
	refer(t, &s, task, .Note, "b")
	good, why := encode_image(&s, context.allocator)
	testing.expect_value(t, why, wb.Reason.None)
	defer delete(good)
	for n in 0 ..< len(good) {refused(t, good[:n])}

	mutated :: proc(good: []u8, extra: int) -> []u8 {
		out := make([]u8, len(good) + extra)
		copy(out, good)
		return out
	}
	trailing := mutated(good, 1)
	defer delete(trailing)
	refused(t, trailing)

	// Each suffix entry is task, kind, length and one byte of text.
	ENTRY :: 8 + 1 + 4 + 1
	second := len(good) - ENTRY
	first := second - ENTRY
	count_at := first - 4
	cases := []struct {
		at:    int,
		value: u8,
	} {
		{8, 0}, // unknown tag
		{8, TAG_MANAGED}, // tag and payload disagree
		{9, 0}, // base length
		{count_at, 0}, // empty table is not canonical
		{count_at, 3},
		{first, 99}, // dangling task
		{first + 8, 0}, // kind
		{first + 8, 3},
		{len(good) - 1, 0}, // NUL text
	}
	for c in cases {
		bad := mutated(good, 0)
		bad[c.at] = c.value
		refused(t, bad)
		delete(bad)
	}
	unordered := mutated(good, 0)
	defer delete(unordered)
	copy(unordered[first:], good[second:])
	copy(unordered[second:], good[first:second])
	refused(t, unordered)
	duplicate := mutated(good, 0)
	defer delete(duplicate)
	copy(duplicate[second:], good[first:second])
	refused(t, duplicate)
}

@(private = "file")
Signer :: struct {
	key: ed25519.Private_Key,
	pub: wb.Key,
}

@(private = "file")
signer :: proc(t: ^testing.T, seed: u8) -> (a: Signer) {
	raw: [32]u8
	raw[0] = seed
	testing.expect(t, ed25519.private_key_set_bytes(&a.key, raw[:]))
	pub: ed25519.Public_Key
	ed25519.public_key_set_priv(&pub, &a.key)
	ed25519.public_key_bytes(&pub, a.pub[:])
	return
}

@(private = "file")
sign :: proc(who: ^Signer, req: ^wb.Request) -> (sig: wb.Signature) {
	canon := wb.request_canonical(req)
	defer delete(canon)
	ed25519.sign(&who.key, canon, sig[:])
	return
}

@(private = "file")
fenced :: proc(s: ^wb.State, task: wb.Task_ID, action: wb.Action, actor: wb.Key) -> (req: wb.Request) {
	row := &s.tasks[wb.find_task(s, task)]
	req.action, req.topic, req.task, req.actor = action, row.topic, task, actor
	req.device, req.inode, req.version, req.revision = 11, 12, s.version, row.revision
	req.content = wb.task_content(row)
	req.nonce[0] = 7
	if i := wb.managed_index(&s.handover, task); i >= 0 {
		m := s.handover.tasks[i]
		req.generation, req.attempt, req.prev = m.generation, m.attempt, m.head
	}
	return
}

@(private = "file")
todo :: proc(t: ^testing.T) -> (s: wb.State, task: wb.Task_ID) {
	s, task = plain(t)
	r := wb.apply(&s, s.version, wb.Set_Status{task, .Todo, 0})
	testing.expect_value(t, r.reason, wb.Reason.None)
	s.handover.device, s.handover.inode = 11, 12
	return
}

@(test)
managed_history_survives_references_and_later_writes :: proc(t: ^testing.T) {
	s, task := todo(t)
	defer wb.state_release(&s)
	owner, worker, reviewer := signer(t, 1), signer(t, 2), signer(t, 3)
	assign := fenced(&s, task, .Assign, owner.pub)
	assign.worker, assign.reviewer = worker.pub, reviewer.pub
	testing.expect_value(t, wb.handover_apply(&s, s.version, assign, sign(&owner, &assign)).reason, wb.Reason.None)
	round_trip(t, &s, MAGIC_MANAGED, 0)
	refer(t, &s, task, .Note, "evidence-looking text")
	round_trip(t, &s, MAGIC_EXTERNAL, TAG_MANAGED)

	image, why := encode_image(&s, context.allocator)
	testing.expect_value(t, why, wb.Reason.None)
	defer delete(image)
	// Only the private path reads a wrapped managed image.
	hidden, hwhy := decode(image)
	testing.expect_value(t, hwhy, wb.Reason.Corrupt)
	if hwhy == .None {wb.state_release(&hidden)}
	_, pwhy := encode(&s)
	testing.expect_value(t, pwhy, wb.Reason.Unsupported)

	back, bwhy := decode_image(image, context.allocator, true)
	testing.expect_value(t, bwhy, wb.Reason.None)
	if bwhy != .None {return}
	defer wb.state_release(&back)
	deliver := fenced(&back, task, .Deliver, worker.pub)
	deliver.payload = transmute([]u8)string("report")
	testing.expect_value(t, wb.handover_apply(&back, back.version, deliver, sign(&worker, &deliver)).reason, wb.Reason.None)
	testing.expect_value(t, len(back.externals), 1)
	testing.expect_value(t, len(back.handover.log), 2)
	round_trip(t, &back, MAGIC_EXTERNAL, TAG_MANAGED)
}

@(test)
delegated_history_survives_references_and_later_writes :: proc(t: ^testing.T) {
	s, task := todo(t)
	defer wb.state_release(&s)
	owner, worker, reviewer := signer(t, 1), signer(t, 2), signer(t, 3)
	policy := wb.Policy_Facts{device = 21, inode = 22, bot = 42, revision = 1, active = true}
	req := fenced(&s, task, .Assign, owner.pub)
	req.worker, req.reviewer = worker.pub, reviewer.pub
	d := &req.delegation
	d.present, d.route = true, .Delegate
	d.id[0] = 1
	d.bot, d.topic_device, d.topic_inode, d.policy = 42, 21, 22, 1
	d.edit_version = s.tasks[wb.find_task(&s, task)].edit_version
	d.owner = owner.pub
	d.name, _ = wb.name_make("helper")
	d.deadline = 160
	req.payload = transmute([]u8)string("ready")
	pre, _ := wb.predecessors(&s, task)
	d.snapshot = wb.snapshot_digest(req.payload, pre)
	first := wb.delegation_apply(&s, s.version, req, sign(&owner, &req), 100, policy)
	testing.expect_value(t, first.reason, wb.Reason.None)
	round_trip(t, &s, MAGIC_DELEGATED, 0)
	refer(t, &s, task, .Drone, "drone-7")
	round_trip(t, &s, MAGIC_EXTERNAL, TAG_DELEGATED)

	image, why := encode_image(&s, context.allocator)
	testing.expect_value(t, why, wb.Reason.None)
	defer delete(image)
	back, bwhy := decode_image(image, context.allocator, true)
	testing.expect_value(t, bwhy, wb.Reason.None)
	if bwhy != .None {return}
	defer wb.state_release(&back)
	m := back.handover.tasks[wb.managed_index(&back.handover, task)]
	renew := fenced(&back, task, .Renew, worker.pub)
	renew.worker, renew.reviewer = m.worker, m.reviewer
	r := &renew.delegation
	r^ = req.delegation
	// The renewal carries no payload.
	r.route, r.id[0] = .Renew, 2
	r.edit_version = back.tasks[wb.find_task(&back, task)].edit_version
	r.epoch, r.prior_deadline, r.snapshot, r.deadline = m.epoch, m.deadline, m.snapshot, 200
	second := wb.delegation_apply(&back, back.version, renew, sign(&worker, &renew), 110, policy)
	testing.expect_value(t, second.reason, wb.Reason.None)
	testing.expect_value(t, len(back.externals), 1)
	round_trip(t, &back, MAGIC_EXTERNAL, TAG_DELEGATED)
}
