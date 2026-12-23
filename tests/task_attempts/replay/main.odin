#+build darwin
package main

// Replays model inputs through the public production board procedure. stdin
// holds one command per line: op staleVer staleRev sourceOk bound cred good dt.
// Each output line is the observed state. No expected value is ever read.

import "core:fmt"
import "core:strings"
import "core:strconv"
import "core:sys/posix"
import ta "../../../odin/taskattempt"
import wb "../../../odin/workboard"

txt :: proc(s: string) -> ta.Text {
	t, _ := ta.text_make(s)
	return t
}

digest :: proc(s: string) -> ta.Digest {
	return ta.sha256(transmute([]u8)s)
}

command :: proc(s: ^wb.State, topic: wb.Topic_ID, task: wb.Task_ID, op: string, flags: []bool, now: u64) -> wb.Attempt_Command {
	stale_ver, stale_rev, source_ok, bound, cred, good := flags[0], flags[1], flags[2], flags[3], flags[4], flags[5]
	row := &s.tasks[wb.find_task(s, task)]
	c := wb.Attempt_Command{
		expected_version = s.version - (1 if stale_ver else 0),
		revision = row.revision - (1 if stale_rev else 0),
		topic = topic, task = task, device = 7, inode = 9, now_ms = now, decision = txt("decision"),
		// A claim has no earlier binding to disagree with. The model ignores
		// both flags there, so they must not change what the claim records.
		credential = digest("lease" if cred || op == "claim" else "other"),
		binding = ta.Binding{
			actor = txt("alice"), host = txt("host-1" if bound || op == "claim" else "host-2"), attempt = txt("attempt"),
			session = txt("session"), generation = 2, fence = 5,
		},
	}
	switch op {
	case "claim":
		c.op = .Take
		src := ta.Source{
			topic = txt("topic:alpha"), task = u64(task), revision = row.revision, edit_version = row.edit_version,
			content = ta.Digest(wb.task_content(row)), device = 7, inode = 9, handover = txt("h1"),
			source_attempt = txt("old-attempt"), source_session = txt("old-session"), generation = 1, fence = 4,
			superseded = 4, workflow = txt("flow"), resume_step = txt("implement"), outcome = txt("reconciled"),
		}
		src.required.n, src.required.at[0] = 1, txt("implement")
		src.deliverables.n, src.deliverables.at[0] = 1, txt("report")
		src.digest = ta.source_digest(src)
		if !source_ok {src.fence += 1}
		c.source = src
	case "beat":
		c.op = .Beat
	case "finish":
		c.op = .Finish
		c.payload = digest("payload")
		// A repeated finish presents the original grant, whose revision is the
		// one before the commit.
		if i := wb.attempt_index(s, task); i >= 0 && s.attempts[i].phase == .Settled {c.revision -= 1}
		e := ta.Evidence{
			session = txt("session"), workflow = txt("flow"), completed = true,
			started_ms = now, ended_ms = now, step_count = 1, snapshot_ok = good,
		}
		e.steps[0] = ta.Step{id = txt("implement"), execution = txt("e1"), completed = true, verified = true}
		e.observed.n = 1
		e.observed.at[0] = ta.Item{id = txt("report"), length = 4, digest = digest("done")}
		e.granted = e.observed
		c.evidence = e
	case "retry":
		c.op = .Receipt
		c.payload = digest("payload" if good else "changed")
	}
	return c
}

main :: proc() {
	input: [64 * 1024]u8
	total := 0
	for total < len(input) {
		n := posix.read(posix.FD(0), raw_data(input[total:]), uint(len(input) - total))
		if n <= 0 {break}
		total += int(n)
	}
	s := wb.state_init()
	defer wb.state_release(&s)
	s.handover.device, s.handover.inode = 7, 9
	topic, _ := wb.topic_make("topic:alpha")
	r := wb.apply(&s, 0, wb.Register_Topic{topic})
	r = wb.apply(&s, r.version, wb.Create{topic = topic, kind = .Task, title = "work"})
	task := r.task
	r = wb.apply(&s, r.version, wb.Set_Status{task, .In_Progress, 0})
	r = wb.apply(&s, r.version, wb.Set_Status{task, .Waiting_User, 1})
	if r.reason != .None {return}
	now := u64(1000)
	writes := 0
	text := string(input[:total])
	for line in strings.split_lines_iterator(&text) {
		words := strings.fields(line, context.temp_allocator)
		if len(words) != 8 {continue}
		flags: [6]bool
		for i in 0 ..< 6 {flags[i] = words[i + 1] == "1"}
		dt, ok := strconv.parse_u64(words[7])
		if !ok {return}
		now += dt
		cmd := command(&s, topic, task, words[0], flags[:], now)
		got := wb.attempt_apply(&s, &cmd)
		if got.changed {writes += 1}
		row := &s.tasks[wb.find_task(&s, task)]
		phase, fence, generation, expiry: u64
		if i := wb.attempt_index(&s, task); i >= 0 {
			rec := &s.attempts[i]
			phase = 1 if rec.phase == .Authorized else 2
			fence, generation, expiry = rec.fence, rec.generation, rec.expiry_ms
		}
		fmt.println(got.reason, s.version, row.revision, phase, fence, generation, expiry, now, writes)
	}
}
