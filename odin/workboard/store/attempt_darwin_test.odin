#+test
#+build darwin
package store

// The production attempt decisions on a real board image in memory: claim,
// expiry, heartbeat, settlement, exact retry, restart through the codec and
// refusals that leave every byte unchanged.

import wb ".."
import ta "../../taskattempt"
import "core:testing"

@(private = "file")
txt :: proc(s: string) -> ta.Text {
	t, _ := ta.text_make(s)
	return t
}

// Topic, anchor and one task moved to waiting-user. Version 4, revision 2.
@(private = "file")
board :: proc(t: ^testing.T) -> (s: wb.State, topic: wb.Topic_ID, task: wb.Task_ID) {
	s = wb.state_init()
	s.handover.device, s.handover.inode = 7, 9
	topic, _ = wb.topic_make("topic:alpha")
	r := wb.apply(&s, 0, wb.Register_Topic{topic})
	r = wb.apply(&s, r.version, wb.Create{topic = topic, kind = .Task, title = "work"})
	task = r.task
	r = wb.apply(&s, r.version, wb.Set_Status{task, .In_Progress, 0})
	r = wb.apply(&s, r.version, wb.Set_Status{task, .Waiting_User, 1})
	testing.expect_value(t, r.reason, wb.Reason.None)
	return
}

@(private = "file")
take_command :: proc(s: ^wb.State, topic: wb.Topic_ID, task: wb.Task_ID) -> wb.Attempt_Command {
	row := &s.tasks[wb.find_task(s, task)]
	src := ta.Source{
		topic = txt("topic:alpha"), task = u64(task), revision = row.revision, edit_version = row.edit_version,
		content = ta.Digest(wb.task_content(row)), device = 7, inode = 9, handover = txt("h1"),
		source_attempt = txt("old-attempt"), source_session = txt("old-session"), generation = 1, fence = 4,
		superseded = 4, workflow = txt("flow"), resume_step = txt("implement"), outcome = txt("reconciled"),
	}
	src.required.n, src.required.at[0] = 1, txt("implement")
	src.deliverables.n, src.deliverables.at[0] = 1, txt("report")
	src.digest = ta.source_digest(src)
	return wb.Attempt_Command{
		op = .Take, expected_version = s.version, revision = row.revision, topic = topic, task = task,
		device = 7, inode = 9, now_ms = 1000, source = src, decision = txt("decision"),
		credential = ta.sha256(transmute([]u8)string("lease")),
		binding = ta.Binding{actor = txt("alice"), host = txt("host-1"), attempt = txt("attempt"), session = txt("session")},
	}
}

@(private = "file")
later :: proc(s: ^wb.State, take: wb.Attempt_Command, op: wb.Attempt_Op, now: u64) -> wb.Attempt_Command {
	c := take
	c.op, c.now_ms = op, now
	c.expected_version = s.version
	c.revision = s.tasks[wb.find_task(s, take.task)].revision
	c.binding.generation, c.binding.fence = 2, 5
	return c
}

@(private = "file")
evidence :: proc(c: wb.Attempt_Command) -> (e: ta.Evidence) {
	e = ta.Evidence{
		session = c.binding.session, workflow = txt("flow"), completed = true,
		started_ms = 1000, ended_ms = 2000, step_count = 1, snapshot_ok = true,
	}
	e.steps[0] = ta.Step{id = txt("implement"), execution = txt("e1"), completed = true, verified = true}
	e.observed.n = 1
	e.observed.at[0] = ta.Item{id = txt("report"), length = 4, digest = ta.sha256(transmute([]u8)string("done"))}
	e.granted = e.observed
	return
}

@(private = "file")
reload :: proc(t: ^testing.T, s: ^wb.State) {
	image, why := encode_image(s, context.allocator)
	testing.expect_value(t, why, wb.Reason.None)
	defer delete(image)
	next, derr := decode_image(image, context.allocator, true)
	testing.expect_value(t, derr, wb.Reason.None)
	if derr != .None {return}
	testing.expect_value(t, wb.state_digest(&next), wb.state_digest(s))
	// The public decoder refuses the attempt image.
	_, public := decode(image)
	testing.expect_value(t, public, wb.Reason.Corrupt)
	wb.state_release(s)
	s^ = next
	s.handover.device, s.handover.inode = 7, 9
}

@(private = "file")
refused :: proc(t: ^testing.T, s: ^wb.State, c: wb.Attempt_Command, want: ta.Reason) {
	before := wb.state_digest(s)
	cmd := c
	r := wb.attempt_apply(s, &cmd)
	testing.expect_value(t, r.board, wb.Reason.None)
	testing.expect_value(t, r.reason, want)
	testing.expect(t, !r.changed)
	testing.expect_value(t, wb.state_digest(s), before)
}

@(test)
attempt_lifecycle_survives_reload_and_refuses_stale_calls :: proc(t: ^testing.T) {
	s, topic, task := board(t)
	defer wb.state_release(&s)
	take := take_command(&s, topic, task)

	stale := take
	stale.expected_version -= 1
	refused(t, &s, stale, .Stale_Version)
	forged := take
	forged.source.fence += 1
	refused(t, &s, forged, .Bad_Source)

	r := wb.attempt_apply(&s, &take)
	testing.expect_value(t, r.reason, ta.Reason.None)
	testing.expect_value(t, r.record.fence, u64(5))
	testing.expect_value(t, r.record.expiry_ms, u64(301000))
	testing.expect_value(t, s.version, u64(5))
	reload(t, &s)

	again := take
	again.expected_version, again.revision = s.version, 3
	refused(t, &s, again, .Not_Waiting)
	blocked := wb.apply(&s, s.version, wb.Retitle{task, "bypass"})
	testing.expect_value(t, blocked.reason, wb.Reason.Managed_Task)

	beat := later(&s, take, .Beat, 2000)
	wrong := beat
	wrong.credential = ta.sha256(transmute([]u8)string("other"))
	refused(t, &s, wrong, .Bad_Credential)
	wrong = beat
	wrong.binding.host = txt("host-2")
	refused(t, &s, wrong, .Foreign_Binding)
	wrong = beat
	wrong.now_ms = 301000
	refused(t, &s, wrong, .Expired)
	b := wb.attempt_apply(&s, &beat)
	testing.expect_value(t, b.reason, ta.Reason.None)
	testing.expect_value(t, b.record.expiry_ms, u64(302000))
	testing.expect_value(t, b.record.fence, u64(5))
	reload(t, &s)

	finish := later(&s, take, .Finish, 3000)
	finish.evidence = evidence(take)
	finish.payload = ta.sha256(transmute([]u8)string("payload"))
	incomplete := finish
	incomplete.evidence.step_count = 0
	refused(t, &s, incomplete, .Bad_Evidence)
	done := wb.attempt_apply(&s, &finish)
	testing.expect_value(t, done.reason, ta.Reason.None)
	testing.expect_value(t, done.record.fence, u64(6))
	testing.expect_value(t, s.tasks[wb.find_task(&s, task)].status, wb.Status.Done)
	reload(t, &s)

	// The original settle grant replays. Its changed payload does not.
	raced := finish
	settled := wb.state_digest(&s)
	replayed := wb.attempt_apply(&s, &raced)
	testing.expect_value(t, replayed.reason, ta.Reason.None)
	testing.expect(t, !replayed.changed)
	testing.expect_value(t, wb.state_digest(&s), settled)
	changed := finish
	changed.payload = ta.sha256(transmute([]u8)string("changed"))
	refused(t, &s, changed, .Bad_Receipt)
	// Unrelated version advances never deny an exact retry.
	advanced := finish
	advanced.expected_version += 40
	other := wb.attempt_apply(&s, &advanced)
	testing.expect_value(t, other.reason, ta.Reason.None)
	wrong_revision := finish
	wrong_revision.revision += 7
	refused(t, &s, wrong_revision, .Stale_Revision)
	retry := later(&s, take, .Receipt, 4000)
	retry.payload = finish.payload
	before := wb.state_digest(&s)
	got := wb.attempt_apply(&s, &retry)
	testing.expect_value(t, got.reason, ta.Reason.None)
	testing.expect(t, !got.changed)
	testing.expect_value(t, wb.state_digest(&s), before)
	altered := retry
	altered.payload = ta.sha256(transmute([]u8)string("changed"))
	refused(t, &s, altered, .Bad_Receipt)
	expired := retry
	expired.now_ms = 302000
	refused(t, &s, expired, .Expired)

	// A damaged receipt fails the whole image.
	s.attempts[0].receipt.successor += 1
	testing.expect_value(t, wb.attempts_validate(&s), wb.Reason.Corrupt)
	s.attempts[0].receipt.successor -= 1
	testing.expect_value(t, wb.attempts_validate(&s), wb.Reason.None)
}

@(test)
attempt_image_refuses_truncation_and_the_public_encoder :: proc(t: ^testing.T) {
	s, topic, task := board(t)
	defer wb.state_release(&s)
	take := take_command(&s, topic, task)
	r := wb.attempt_apply(&s, &take)
	testing.expect_value(t, r.reason, ta.Reason.None)

	_, public := encode(&s, context.allocator)
	testing.expect_value(t, public, wb.Reason.Unsupported)
	image, why := encode_image(&s, context.allocator)
	testing.expect_value(t, why, wb.Reason.None)
	defer delete(image)

	for n in 0 ..< len(image) {
		state, derr := decode_image(image[:n], context.allocator, true)
		testing.expectf(t, derr != .None, "a %d byte prefix loaded", n)
		if derr == .None {wb.state_release(&state)}
	}
	longer := make([]u8, len(image) + 1)
	defer delete(longer)
	copy(longer, image)
	state, derr := decode_image(longer, context.allocator, true)
	testing.expect(t, derr != .None)
	if derr == .None {wb.state_release(&state)}
}
