#+test
package routine

import "core:testing"

@(private = "file")
TARGET :: "0123456789abcdef0123456789abcdef"

@(private = "file")
T0 :: i64(1_700_000_000_000)

@(private = "file")
link_one :: proc() -> Link {
	l := Link{sequence = 1}
	l.authority[0] = 7
	return l
}

@(private = "file")
create_command :: proc() -> Command {
	l := link_one()
	return Command{action = .Create, name = "parity", task = "synthetic task", workflow = "example", step_minutes = 30, authority = l.authority, sequence = l.sequence}
}

@(private = "file")
fresh :: proc(t: ^testing.T) -> Record {
	l := link_one()
	r, e := decide({}, false, create_command(), "local", TARGET, T0, &l)
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, r.revision, i64(1))
	testing.expect_value(t, r.status, Status.Active)
	return r
}

@(private = "file")
edit :: proc(action: Action, expected: i64) -> Command {
	return Command{action = action, target = TARGET, expected = expected}
}

@(test)
completion_is_terminal_until_delete :: proc(t: ^testing.T) {
	r := fresh(t)
	done := edit(.Complete, 1)
	done.note, done.has_note = "finished", true
	c, e := decide(r, true, done, "local", "", T0 + 5, nil)
	testing.expect_value(t, e, Error.None)
	testing.expect_value(t, c.completed_ms, T0 + 5)
	l := link_one()
	enable := edit(.Set_Status, 2)
	enable.status = .Active
	for command in ([]Command{enable, edit(.Complete, 2)}) {
		same, err := decide(c, true, command, "local", "", T0 + 9, &l)
		testing.expect_value(t, err, Error.Transition)
		testing.expect(t, same == c)
	}
	policy := edit(.Set_Overlap, 2)
	policy.policy = .Queue
	_, pe := decide(c, true, policy, "local", "", T0 + 9, nil)
	testing.expect_value(t, pe, Error.Transition)
	gone, de := decide(c, true, edit(.Delete, 2), "local", "", T0 + 9, nil)
	testing.expect_value(t, de, Error.None)
	testing.expect(t, gone.deleted && gone.revision == 3 && gone.completed_ms == T0 + 5 && gone.note == "finished")
	_, again := decide(gone, true, edit(.Delete, 3), "local", "", T0 + 10, nil)
	testing.expect_value(t, again, Error.Missing)
}

@(test)
refusals_keep_the_prior_record :: proc(t: ^testing.T) {
	r := fresh(t)
	stale := edit(.Delete, 2)
	got, e := decide(r, true, stale, "local", "", T0, nil)
	testing.expect_value(t, e, Error.Stale)
	testing.expect(t, got == r)
	_, other_owner := decide(r, true, edit(.Delete, 1), "other", "", T0, nil)
	testing.expect_value(t, other_owner, Error.Missing)
	_, back := decide(r, true, edit(.Delete, 1), "local", "", T0 - 1, nil)
	testing.expect_value(t, back, Error.Time)
	disable := edit(.Set_Status, 1)
	disable.status = .Disabled
	d, de := decide(r, true, disable, "local", "", T0 + 1, nil)
	testing.expect_value(t, de, Error.None)
	enable := edit(.Set_Status, 2)
	enable.status = .Active
	moved := link_one()
	moved.sequence = 2
	_, ne := decide(d, true, enable, "local", "", T0 + 2, nil)
	testing.expect_value(t, ne, Error.Unapproved)
	_, me := decide(d, true, enable, "local", "", T0 + 2, &moved)
	testing.expect_value(t, me, Error.Unapproved)
	l := link_one()
	a, ae := decide(d, true, enable, "local", "", T0 + 2, &l)
	testing.expect_value(t, ae, Error.None)
	testing.expect_value(t, a.anchor_ms, T0 + 2)
	exhausted := r
	exhausted.revision = max(i64)
	_, xe := decide(exhausted, true, edit(.Delete, max(i64)), "local", "", T0, nil)
	testing.expect_value(t, xe, Error.Exhausted)
	// Admission: identity, then scope, then the launch grant.
	testing.expect_value(t, admit(false, .Admin, .Read, true), Admission.Unauthenticated)
	testing.expect_value(t, admit(true, .None, .Read, true), Admission.Scope_Insufficient)
	testing.expect_value(t, admit(true, .Read, .Operate, true), Admission.Scope_Insufficient)
	testing.expect_value(t, admit(true, .Admin, .None, true), Admission.Scope_Insufficient)
	testing.expect_value(t, admit(true, .Admin, .Operate, false), Admission.Grant_Mismatch)
	testing.expect_value(t, admit(true, .Operate, .Operate, true), Admission.Allow)
	testing.expect_value(t, admit(true, .Admin, .Read, true), Admission.Allow)
	// Visibility: the owner, or an explicit admin. Never an anonymous actor.
	testing.expect(t, visible("local", "local", false) && !visible("local", "other", false))
	testing.expect(t, visible("local", "other", true))
	testing.expect(t, !visible("", "", false) && !visible("local", "", true))
}

@(test)
command_shapes_and_text_bounds :: proc(t: ^testing.T) {
	good := create_command()
	testing.expect(t, command_valid(good))
	for bad in ([]string{"", "  \t", "a\x00b", "\xff"}) {
		c := good
		c.name = bad
		testing.expectf(t, !command_valid(c), "%q accepted", bad)
	}
	long: [NAME_MAX + 1]u8
	for &b in long { b = 'a' }
	c := good
	c.name = string(long[:NAME_MAX])
	testing.expect(t, command_valid(c))
	c.name = string(long[:])
	testing.expect(t, !command_valid(c))
	for wf in ([]string{"", ".x", "a..b", "a/b"}) {
		d := good
		d.workflow = wf
		testing.expect(t, !command_valid(d))
	}
	caps := good
	caps.cap = 1
	testing.expect(t, !command_valid(caps))
	caps.policy = .Skip
	testing.expect(t, !command_valid(caps))
	caps.policy = .Queue
	testing.expect(t, command_valid(caps))
	meta := good
	meta.instruction, meta.has_instruction = "", true
	meta.timezone, meta.has_timezone = "UTC", true
	meta.bot_id, meta.has_bot_id = "bot", true
	testing.expect(t, command_valid(meta))
	zone := meta
	zone.timezone = "Asia/Tokyo"
	blank := meta
	blank.bot_id = " "
	hidden := good
	hidden.instruction = "unflagged"
	edited := edit(.Delete, 1)
	edited.meta = meta.meta
	for bad in ([]Command{zone, blank, hidden, edited}) {
		testing.expect(t, !command_valid(bad))
	}
}

@(test)
utc_text_is_canonical_and_checked :: proc(t: ^testing.T) {
	for text in ([]string{"1970-01-01T00:00:00.000Z", "2000-02-29T12:34:56.789Z", "2024-02-29T00:00:00.000Z", "2026-01-31T23:59:59.999Z", "2026-02-01T00:00:00.000Z", "9999-12-31T23:59:59.999Z"}) {
		ms, ok := parse_utc(text)
		testing.expectf(t, ok, "%s refused", text)
		out: [UTC_BYTES]u8
		testing.expect(t, format_utc(ms, &out))
		testing.expect_value(t, string(out[:]), text)
	}
	for text in ([]string{"1969-12-31T23:59:59.999Z", "2100-02-29T00:00:00.000Z", "2023-02-29T00:00:00.000Z", "2026-04-31T00:00:00.000Z", "2026-01-01T00:00:60.000Z", "2026-01-01T24:00:00.000Z", "2026-01-01T00:00:00Z", "2026-01-01T00:00:00.000+00:00", "2026-01-01T00:00:00.000Z "}) {
		_, ok := parse_utc(text)
		testing.expectf(t, !ok, "%s accepted", text)
	}
	top, ok := parse_utc("9999-12-31T23:59:59.999Z")
	testing.expect(t, ok && top == MAX_MS)
	out: [UTC_BYTES]u8
	testing.expect(t, !format_utc(MAX_MS + 1, &out) && !format_utc(-1, &out))
}

@(test)
schedules_normalize_and_due_is_exact :: proc(t: ^testing.T) {
	a, aok := parse_every("30m")
	b, bok := parse_schedule("*/30 * * * *")
	testing.expect(t, aok && bok && a == 30 && a == b)
	for bad in ([]string{"0m", "7m", "030m", "+5m", "-5m", "1.5m", "5h", "m", "61m", "90m"}) {
		_, ok := parse_every(bad)
		testing.expectf(t, !ok, "%s accepted", bad)
	}
	for bad in ([]string{"*/7 * * * *", "30 * * * *", "*/30 * * * 1", "*/30 * * * * UTC", "* * * * *", "@hourly"}) {
		_, ok := parse_schedule(bad)
		testing.expectf(t, !ok, "%s accepted", bad)
	}
	due, ok := next_due(0, 30)
	testing.expect(t, ok && due == 30 * MINUTE_MS)
	at_boundary, _ := next_due(due, 30)
	testing.expect_value(t, at_boundary, 60 * MINUTE_MS)
	_, over := next_due(MAX_MS, 30)
	testing.expect(t, !over)
	r := fresh(t)
	first, _ := next_due(r.anchor_ms, r.step_minutes)
	v, c := project(r, first - 1, true, {})
	testing.expect(t, v == .Ineligible && c == {})
	v, c = project(r, first, true, {})
	testing.expect(t, v == .Start && c == {active = 1})
	v, _ = project(r, first, false, {})
	testing.expect_value(t, v, Verdict.Ineligible)
}

@(test)
overlap_caps_and_promotion :: proc(t: ^testing.T) {
	busy := Counts{active = 1}
	v, c := overlap(.None, 0, busy)
	testing.expect(t, v == .Skip && c == busy)
	v, c = overlap(.Cancel_Running, 0, {active = 3})
	testing.expect(t, v == .Replace && c.active == 1)
	v, c = overlap(.Queue, 0, busy)
	testing.expect(t, v == .Enqueue && c.queued == 1)
	v, c = overlap(.Queue, 0, c)
	testing.expect(t, v == .Full && c.queued == 1)
	v, c = overlap(.Queue, 2, {active = 1, queued = 1})
	testing.expect(t, v == .Enqueue && c.queued == 2)
	v, c = overlap(.Concurrent, 2, busy)
	testing.expect(t, v == .Start && c.active == 2)
	v, c = overlap(.Concurrent, 2, c)
	testing.expect(t, v == .Skip && c.active == 2)
	v, c = overlap(.Concurrent, 0, {active = max(u32)})
	testing.expect(t, v == .Start && c.active == max(u32))
	testing.expect_value(t, finish({}), Counts{})
	testing.expect_value(t, finish({active = 1, queued = 2}), Counts{active = 1, queued = 1})
	testing.expect_value(t, finish({active = 2}), Counts{active = 1})
}

@(test)
codec_round_trips_and_refuses_damage :: proc(t: ^testing.T) {
	r := fresh(t)
	buf: [RECORD_MAX]u8
	n, ok := encode_record(r, buf[:])
	testing.expect(t, ok)
	back, dok := decode_record(buf[:n])
	testing.expect(t, dok && back == r)
	for cut in 0 ..< n {
		_, short := decode_record(buf[:cut])
		testing.expect(t, !short)
	}
	_, trailing := decode_record(buf[:n + 1])
	testing.expect(t, !trailing)
	// Rows without metadata keep version 1. Metadata appends under version 2.
	testing.expect_value(t, buf[0], VERSION)
	m := r
	m.instruction, m.has_instruction = "quietly", true
	m.bot_id, m.has_bot_id = "bot-7", true
	wide: [RECORD_MAX]u8
	wn, wok := encode_record(m, wide[:])
	testing.expect(t, wok && wn > n)
	testing.expect_value(t, wide[0], VERSION_METADATA)
	testing.expect(t, string(wide[1:n]) == string(buf[1:n]))
	mback, mok := decode_record(wide[:wn])
	testing.expect(t, mok && mback == m)
	for cut in 0 ..< wn {
		_, short := decode_record(wide[:cut])
		testing.expect(t, !short)
	}
	// Version 2 without any metadata is not canonical.
	empty: [RECORD_MAX]u8
	copy(empty[:], buf[:n])
	empty[0] = VERSION_METADATA
	// Three empty strings and three false flags.
	_, hollow := decode_record(empty[:n + 9])
	testing.expect(t, !hollow)
	// An unknown version and an unowned row are refused, never repaired.
	future: [RECORD_MAX]u8
	copy(future[:], buf[:n])
	future[0] = VERSION_METADATA + 1
	_, newer := decode_record(future[:n])
	testing.expect(t, !newer)
	orphan := r
	orphan.owner = ""
	lone: [RECORD_MAX]u8
	on, ook := encode_record(orphan, lone[:])
	_, unowned := decode_record(lone[:on])
	testing.expect(t, ook && !unowned)
	// A deleted completion keeps its own time between the anchor and the update.
	tomb := r
	tomb.status, tomb.deleted, tomb.revision = .Completed, true, 3
	tomb.updated_ms = tomb.anchor_ms + 3000
	Case :: struct { completed: i64, deleted, valid: bool }
	for c in ([]Case{
		{tomb.anchor_ms, true, true}, {tomb.anchor_ms + 1000, true, true}, {tomb.updated_ms, true, true},
		{tomb.anchor_ms - 1, true, false}, {tomb.updated_ms + 1, true, false},
		{tomb.anchor_ms + 1000, false, false}, {tomb.updated_ms, false, true},
	}) {
		row := tomb
		row.completed_ms, row.deleted = c.completed, c.deleted
		raw: [RECORD_MAX]u8
		rn, wrote := encode_record(row, raw[:])
		kept, read_ok := decode_record(raw[:rn])
		testing.expect(t, wrote)
		testing.expect_value(t, read_ok, c.valid)
		if c.valid { testing.expect(t, kept == row) }
	}
}

@(test)
receipts_and_commit_are_atomic_decisions :: proc(t: ^testing.T) {
	testing.expect_value(t, receipt_verdict(false, false), Receipt_Verdict.Fresh)
	testing.expect_value(t, receipt_verdict(true, true), Receipt_Verdict.Replay)
	testing.expect_value(t, receipt_verdict(true, false), Receipt_Verdict.Conflict)
	testing.expect(t, commit_allowed(1, true))
	testing.expect(t, !commit_allowed(1, false) && !commit_allowed(0, true) && !commit_allowed(2, true))
}
