#+test
package runstate

import "core:testing"
import fc "../flowcore"

@(test)
test_capacity_and_fail_replay_guards :: proc(t: ^testing.T) {
	literal :: `{"format":"noko-local-v1","id":"test","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"x"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
	fail :: `{"format":"noko-local-v1","id":"test","entryStepId":"s","nodes":[{"id":"n","kind":"fail"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
	for variant in 0..<2 {
		json := literal if variant == 0 else fail
		p, code := fc.plan_compile(transmute([]u8)string(json), context.allocator)
		testing.expect(t, code == .None && p != nil)
		if p == nil {return}
		s, scratch, saved := new(Workspace), new(Workspace), new(Workspace)
		h := Header{identity = {run_id = 91, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100, stall_ms = 10}
		testing.expect(t, create(s, p, h))
		for step in 0..<2 {
			c := Command{event = {op = .Reserve}}
			if step == 1 {c.op = .Dispatch; c.key = s.active[0].key}
			d := prepare(s, p, h.identity, s.revision, {now_ms = u64(step+1)}, c, scratch)
			testing.expect_value(t, d.status, Status.Prepared)
			if d.status != .Prepared {return}
			s, scratch = scratch, s
		}
		key := s.active[0].key
		if variant == 0 {
			s.revision = MAX_REVISION-1
			saved^ = s^
			d := prepare(s, p, h.identity, s.revision, {now_ms = 3}, {event = {op = .Stop, reason = .Exhausted}}, scratch)
			testing.expect(t, d.status == .Invalid && d.record == (Record{}) && s^ == saved^)
			d = prepare(s, p, h.identity, s.revision, {now_ms = 3}, {event = {op = .Progress, key = key}}, scratch)
			testing.expect(t, d.status == .Prepared && d.record.event.reason == .Exhausted)
			times := [3]u64{1, 100, 12}
			for now in times {
				bad := d.record
				bad.now_ms = now
				testing.expectf(t, !apply_record(s, p, bad, nil, scratch) && scratch.revision == 0, "exhaustion time %d", now)
			}
		} else {
			d := prepare(s, p, h.identity, s.revision, {now_ms = 3}, {event = {op = .Complete, key = key, outcome = .Failed}}, scratch)
			testing.expect_value(t, d.status, Status.Prepared)
			bad := d.record
			bad.event.outcome = .Success
			testing.expect(t, !apply_record(s, p, bad, nil, scratch) && scratch.revision == 0)
		}
		free(s); free(scratch); free(saved)
		fc.plan_release(&p)
	}
}

@(private)
Journal :: struct {
	records: [32]Record,
	bytes: [32]string,
	n, cursor: int,
}

// Reject impossible replay times and payloads, then reuse both revoked buffers.
@(test)
test_rebuild_rejects_impossible_times_and_payloads :: proc(t: ^testing.T) {
	json :: `{"format":"noko-local-v1","id":"test","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"x"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
	p, code := fc.plan_compile(transmute([]u8)string(json), context.allocator)
	testing.expect(t, code == .None && p != nil)
	if p == nil {return}
	defer fc.plan_release(&p)
	s, scratch, a, b := new(Workspace), new(Workspace), new(Workspace), new(Workspace)
	defer free(s)
	defer free(scratch)
	defer free(a)
	defer free(b)
	h := Header{identity = {run_id = 41, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100, stall_ms = 10}
	testing.expect(t, create(s, p, h))
	j: Journal
	for step in 0..<3 {
		c := Command{event = {op = .Reserve}}
		if step > 0 {
			c.key = s.active[0].key
			c.op = .Dispatch if step == 1 else .Progress
		}
		d := prepare(s, p, h.identity, s.revision, {now_ms = u64(step+1)}, c, scratch)
		testing.expect_value(t, d.status, Status.Prepared)
		if d.status != .Prepared {return}
		j.records[j.n] = d.record
		j.n += 1
		s, scratch = scratch, s
	}
	pristine := j.records[2]
	for variant in 0..<5 {
		bad := pristine
		bytes := ""
		switch variant {
		case 0: bad.now_ms = 2
		case 1: bad.now_ms = 1
		case 2: bad.now_ms = 100
		case 3: bad.now_ms = 12
		case 4: bytes = "unexpected"
		}
		j.records[2], j.bytes[2], j.cursor = bad, bytes, 0
		head, ok := rebuild(a, b, p, h, h.identity, s.revision, read_next, &j)
		testing.expectf(t, !ok && head == nil && a.revision == 0 && b.revision == 0, "malformed replay %d", variant)
		j.records[2], j.bytes[2], j.cursor = pristine, "", 0
		head, ok = rebuild(a, b, p, h, h.identity, s.revision, read_next, &j)
		testing.expectf(t, ok && head != nil && head^ == s^, "clean replay after malformed case %d", variant)
	}
	// Start from the same dispatched prefix and construct valid terminal records.
	// Each negative case changes only the time or the supplied payload.
	for variant in 0..<2 {
		j.n, j.cursor = 2, 0
		prefix, ok := rebuild(a, b, p, h, h.identity, 3, read_next, &j)
		testing.expect(t, ok && prefix != nil)
		if !ok {return}
		other := a if prefix == b else b
		command := Command{event = {op = .Stop, reason = .Clock_Lost}}
		if variant == 1 {
			command = {event = {op = .Complete, key = pristine.event.key, outcome = .Failed}}
		}
		d := prepare(prefix, p, h.identity, prefix.revision, {now_ms = 3}, command, other)
		testing.expect_value(t, d.status, Status.Prepared)
		if d.status != .Prepared {return}
		j.records[2], j.bytes[2], j.n, j.cursor = d.record, "", 3, 0
		_, valid := rebuild(a, b, p, h, h.identity, 4, read_next, &j)
		testing.expectf(t, valid, "valid terminal baseline %d", variant)
		if variant == 0 {j.records[2].now_ms += 1} else {j.bytes[2] = "unexpected"}
		j.cursor = 0
		head, accepted := rebuild(a, b, p, h, h.identity, 4, read_next, &j)
		testing.expectf(t, !accepted && head == nil && a.revision == 0 && b.revision == 0, "terminal mutation %d", variant)
		j.records[2], j.bytes[2], j.cursor = d.record, "", 0
		_, valid = rebuild(a, b, p, h, h.identity, 4, read_next, &j)
		testing.expectf(t, valid, "terminal baseline reused %d", variant)
	}
}

@(private)
read_next :: proc(ctx: rawptr) -> (Record, []u8, Read_Status) {
	j := (^Journal)(ctx)
	if j.cursor == j.n {return {}, nil, .End}
	i := j.cursor
	j.cursor += 1
	return j.records[i], transmute([]u8)j.bytes[i], .Next
}

@(private)
read_failed :: proc(ctx: rawptr) -> (Record, []u8, Read_Status) {
	return {}, nil, .Failed
}

@(private)
read_extra_end :: proc(ctx: rawptr) -> (Record, []u8, Read_Status) {
	return {}, transmute([]u8)string("extra"), .End
}

@(test)
test_reject_unexpected_command_payload :: proc(t: ^testing.T) {
	json :: `{"format":"noko-local-v1","id":"test","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"x"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
	p, code := fc.plan_compile(transmute([]u8)string(json), context.allocator)
	testing.expect(t, code == .None && p != nil)
	if p == nil {return}
	defer fc.plan_release(&p)
	s, scratch, a, b, saved := new(Workspace), new(Workspace), new(Workspace), new(Workspace), new(Workspace)
	defer free(s); defer free(scratch); defer free(a); defer free(b); defer free(saved)
	h := Header{identity = {run_id = 44, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
	testing.expect(t, create(s, p, h))
	j: Journal
	for step in 0..<2 {
		c := Command{event = {op = .Reserve}}
		if step == 1 {c.op = .Dispatch; c.key = s.active[0].key}
		d := prepare(s, p, h.identity, s.revision, {}, c, scratch)
		testing.expect_value(t, d.status, Status.Prepared)
		if d.status != .Prepared {return}
		j.records[j.n] = d.record
		j.n += 1
		s, scratch = scratch, s
	}
	key := s.active[0].key
	for variant in 0..<3 {
		c := Command{event = {op = .Complete, key = key, outcome = .Success}, payload = transmute([]u8)string("unexpected")}
		if variant == 1 {c.outcome = .Failed}
		if variant == 2 {c.event = {op = .Poll}}
		saved^ = s^
		d := prepare(s, p, h.identity, s.revision, {}, c, scratch)
		testing.expectf(t, d.status == .Invalid && d.record == (Record{}) && s^ == saved^, "unexpected payload %d", variant)
	}
	d := prepare(s, p, h.identity, s.revision, {}, {event = {op = .Complete, key = key, outcome = .Success}}, scratch)
	testing.expect_value(t, d.status, Status.Prepared)
	if d.status != .Prepared {return}
	testing.expect(t, !apply_record(s, p, d.record, transmute([]u8)string("unexpected"), a) && a.revision == 0)
	j.records[j.n], j.bytes[j.n] = d.record, "unexpected"
	j.n += 1
	_, ok := rebuild(a, b, p, h, h.identity, d.record.revision, read_next, &j)
	testing.expect(t, !ok && a.revision == 0 && b.revision == 0)
	j.bytes[j.n-1], j.cursor = "", 0
	head, valid := rebuild(a, b, p, h, h.identity, d.record.revision, read_next, &j)
	testing.expect(t, valid && head != nil && head^ == scratch^)
}

// Rejections must not change the committed head or prevent a fresh owner
// from reconstructing and making the same subsequent decision.
@(test)
test_rebuild_after_prepare_rejections :: proc(t: ^testing.T) {
	json :: `{"format":"noko-local-v1","id":"test","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"x"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
	p, pc := fc.plan_compile(transmute([]u8)string(json), context.allocator)
	q, qc := fc.plan_compile(transmute([]u8)string(json), context.allocator)
	testing.expect(t, pc == .None && qc == .None && p != nil && q != nil)
	if p == nil || q == nil {return}
	defer fc.plan_release(&p)
	defer fc.plan_release(&q)
	s, scratch, a, b, saved := new(Workspace), new(Workspace), new(Workspace), new(Workspace), new(Workspace)
	defer free(s)
	defer free(scratch)
	defer free(a)
	defer free(b)
	defer free(saved)
	h := Header{identity = {run_id = 19, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 999}
	testing.expect(t, create(s, p, h))
	j: Journal
	for variant in 0..<6 {
		identity, revision := h.identity, s.revision
		command := Command{event = {op = .Poll}}
		expected := Status.Idle
		switch variant {
		case 0: identity.run_id += 1; expected = .Rejected_Identity
		case 1: revision += 1; expected = .Rejected_Revision
		case 2: command.op = .Dispatch; expected = .Stale
		case 3: command.op = .Stop; expected = .Invalid
		case 4: expected = .Idle
		case 5:
			d := prepare(s, p, h.identity, s.revision, {now_ms = 1}, {event = {op = .Stop, reason = .Internal}}, scratch)
			testing.expect_value(t, d.status, Status.Prepared)
			j.records[j.n] = d.record
			j.n += 1
			s, scratch = scratch, s
			revision = s.revision
			expected = .Frozen
		}
		saved^ = s^
		d := prepare(s, p, identity, revision, {now_ms = 1}, command, scratch)
		testing.expectf(t, d.status == expected && d.record == (Record{}) && s^ == saved^, "rejection variant %d", variant)
		scratch^ = {}
		j.cursor = 0
		rebuilt, ok := rebuild(a, b, q, h, h.identity, s.revision, read_next, &j)
		testing.expectf(t, ok && rebuilt != nil && rebuilt^ == saved^, "rebuild variant %d", variant)
		if !ok {return}
		next := prepare(s, p, h.identity, s.revision, {now_ms = 2}, {event = {op = .Reserve}}, scratch)
		other := a if rebuilt == b else b
		again := prepare(rebuilt, q, h.identity, rebuilt.revision, {now_ms = 2}, {event = {op = .Reserve}}, other)
		testing.expectf(t, next == again, "next decision variant %d", variant)
	}
}

@(private)
check_rebuild_guards :: proc(t: ^testing.T, plan: ^fc.Plan, h: Header) {
	a, b := new(Workspace), new(Workspace)
	defer free(a)
	defer free(b)
	j: Journal
	wrong := h.identity
	wrong.run_id += 1
	for variant in 0..<9 {
		x, y := a, b
		identity, revision, read := h.identity, u64(1), read_next
		switch variant {
		case 0: x = nil
		case 1: y = nil
		case 2: y = x
		case 3: read = nil
		case 4: revision = 0
		case 5: revision = MAX_REVISION+1
		case 6: identity = wrong
		case 7: read = read_failed
		case 8: read = read_extra_end
		}
		head, ok := rebuild(x, y, plan, h, identity, revision, read, &j)
		testing.expectf(t, !ok && head == nil, "rebuild guard %d", variant)
	}
}

@(private)
check_prefix :: proc(t: ^testing.T, j: ^Journal, plan: ^fc.Plan, current: ^Workspace) {
	a, b := new(Workspace), new(Workspace)
	defer free(a)
	defer free(b)
	j.cursor = 0
	s, ok := rebuild(a, b, plan, current.header, current.header.identity, current.revision, read_next, j)
	testing.expectf(t, ok && s != nil, "rebuild at revision %d", current.revision)
	if !ok {return}
	testing.expect(t, current^ == s^)
	if j.n == 0 {return}
	last := j.n-1
	j.records[last].revision += 1
	j.cursor = 0
	_, forged := rebuild(a, b, plan, current.header, current.header.identity, current.revision, read_next, j)
	testing.expect(t, !forged && a.revision == 0 && b.revision == 0)
	revoked_workspaces := [2]^Workspace{a, b}
	for revoked in revoked_workspaces {
		testing.expect(t, head_revision(revoked) == 0 && len(active_view(revoked)) == 0 && len(input_view(revoked)) == 0)
		_, has_terminal := terminal_view(revoked)
		_, _, has_result := terminal_result(revoked)
		_, has_receipt := receipt(revoked, current.active[0].key.ticket)
		_, _, has_reservation := reservation_input(revoked, plan, current.active[0].key)
		testing.expect(t, !has_terminal && !has_result && !has_receipt && !has_reservation)
	}
	j.records[last].revision -= 1
	// A corrupt record must revoke both scratch buffers, and a subsequent
	// rebuild into those same buffers must succeed from the pristine journal.
	pristine := j.records[last]
	for variant in 0..<27 {
		bad := pristine
		if variant == 22 && !pristine.has_route {continue}
		if variant >= 23 && (!pristine.has_route || pristine.route.kind != .Fanout) {continue}
		switch variant {
		case 0: bad.identity.run_id += 1
		case 1: bad.expected += 1
		case 2: bad.issued_count += 1
		case 3: bad.closed_count += 1
		case 4: bad.terminal.revision += 1
		case 5: bad.event.op = Operation(255)
		case 6: bad.event.outcome = Outcome(255)
		case 7: bad.event.reason = Stop_Reason(255)
		case 8: bad.has_route = !bad.has_route
		case 9: bad.issued[1].attempt += 1
		case 10: bad.closed[1].attempt += 1
		case 11: bad.terminal.cause = Cause(255)
		case 12: bad.closed[1].disposition = Disposition(255)
		case 13: bad.terminal.highest_attempt += 1
		case 14: bad.terminal.used += 1
		case 15: bad.terminal.sink.size += 1
		case 16: bad.terminal.uncertain[0].attempt += 1
		case 17: bad.route.next += 1
		case 18: bad.event.op = .Stop; bad.event.reason = .None
		case 19: bad.event.op = .Complete; bad.event.outcome = .None
		case 20: bad.event.op = .Stop; bad.event.reason = .Exhausted
		case 21: bad.event.op = .Reserve; bad.event.key.attempt += 1
		case 22: bad.route.kind = fc.Route_Kind(255)
		case 23: bad.route.worker += 1
		case 24: bad.route.join += 1
		case 25: bad.route.n += 1
		case 26: bad.route.c += 1
		}
		j.records[last] = bad
		j.cursor = 0
		failed_head, accepted := rebuild(a, b, plan, current.header, current.header.identity, current.revision, read_next, j)
		testing.expectf(t, !accepted && failed_head == nil && a.revision == 0 && b.revision == 0, "corrupt record variant %d", variant)
		j.records[last] = pristine
		j.cursor = 0
		restored, valid := rebuild(a, b, plan, current.header, current.header.identity, current.revision, read_next, j)
		testing.expectf(t, valid && restored != nil && restored^ == current^, "rebuild after rejection variant %d", variant)
	}
	if j.n >= 3 {
		// Skip a valid intermediate record while retaining the original head.
		second, second_bytes := j.records[1], j.bytes[1]
		j.records[1], j.bytes[1] = j.records[2], j.bytes[2]
		j.cursor = 0
		gap_head, accepted := rebuild(a, b, plan, current.header, current.header.identity, current.revision, read_next, j)
		testing.expect(t, !accepted && gap_head == nil && a.revision == 0 && b.revision == 0)
		j.records[1], j.bytes[1] = second, second_bytes
		j.cursor = 0
		restored, valid := rebuild(a, b, plan, current.header, current.header.identity, current.revision, read_next, j)
		testing.expect(t, valid && restored != nil && restored^ == current^)
	}
	if current.terminal.cause != .None && j.n < len(j.records) {
		j.records[j.n] = Record{identity = current.header.identity, expected = current.revision, revision = current.revision+1, event = {op = .Reserve}}
		j.bytes[j.n] = ""
		j.n += 1
		j.cursor = 0
		post_head, accepted := rebuild(a, b, plan, current.header, current.header.identity, current.revision+1, read_next, j)
		testing.expect(t, !accepted && post_head == nil && a.revision == 0 && b.revision == 0)
		j.n -= 1
		j.cursor = 0
		restored, valid := rebuild(a, b, plan, current.header, current.header.identity, current.revision, read_next, j)
		testing.expect(t, valid && restored != nil && restored^ == current^)
	}
	// Sequence integrity must be checked independently of each record's contents.
	// Restore the original journal before checking that the buffers remain reusable.
	if j.n >= 2 {
		first, second := j.records[0], j.records[1]
		first_bytes, second_bytes := j.bytes[0], j.bytes[1]
		for variant in 0..<2 {
			if variant == 0 {
				j.records[1], j.bytes[1] = first, first_bytes
			} else {
				j.records[0], j.records[1] = second, first
				j.bytes[0], j.bytes[1] = second_bytes, first_bytes
			}
			j.cursor = 0
			bad_head, accepted := rebuild(a, b, plan, current.header, current.header.identity, current.revision, read_next, j)
			testing.expectf(t, !accepted && bad_head == nil && a.revision == 0 && b.revision == 0, "invalid sequence variant %d", variant)
			j.records[0], j.records[1] = first, second
			j.bytes[0], j.bytes[1] = first_bytes, second_bytes
			j.cursor = 0
			restored, valid := rebuild(a, b, plan, current.header, current.header.identity, current.revision, read_next, j)
			testing.expectf(t, valid && restored != nil && restored^ == current^, "rebuild after invalid sequence variant %d", variant)
		}
	}
	j.cursor = 0
	_, surplus := rebuild(a, b, plan, current.header, current.header.identity, current.revision-1, read_next, j)
	testing.expect(t, !surplus)
	j.n -= 1
	j.cursor = 0
	_, short := rebuild(a, b, plan, current.header, current.header.identity, current.revision, read_next, j)
	testing.expect(t, !short)
	j.n += 1
}

@(test)
test_reverse_join_rebuild_each_prefix :: proc(t: ^testing.T) {
	json :: `{"format":"noko-local-v1","id":"test","entryStepId":"start",
	"nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"child","kind":"agent"},{"id":"join","kind":"pass"}],
	"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"child"},{"id":"end","nodeId":"join"}],
	"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each",
	"joinStepId":"end","fanoutDecl":{"items":["left","right"],"concurrency":2}}}]}`
	p, code := fc.plan_compile(transmute([]u8)string(json), context.allocator)
	testing.expect_value(t, code, fc.Code.None)
	if p == nil {return}
	defer fc.plan_release(&p)
	for limit in 2..=4 {
		s, scratch := new(Workspace), new(Workspace)
		defer free(s)
		defer free(scratch)
		h := Header{identity = {run_id = 9, definition = {0 = 1}, policy = {0 = 2}}, limit = u32(limit), deadline_ms = 999}
		check_rebuild_guards(t, p, h)
		testing.expect(t, create(s, p, h))
		j: Journal
		check_prefix(t, &j, p, s)
		for s.terminal.cause == .None && j.n < len(j.records) {
			c := Command{event = {op = .Reserve}}
			bytes := ""
			if s.active_n != 0 && (!s.scheduler.has_wave || s.scheduler.used == 3) {
				entry := s.active[s.active_n-1]
				c.key = entry.key
				if entry.phase == .Reserved {
					c.op = .Dispatch
					kind, input, live := reservation_input(s, p, c.key)
					testing.expect(t, live)
					if kind == .Agent {
						testing.expect_value(t, input, "left" if c.key.ticket.item == 0 else "right")
					}
				} else {
					c.op, c.outcome = .Complete, .Success
					if c.key.ticket.wave != 0 {
						bytes = "左\n" if c.key.ticket.item == 0 else "a\\b\""
						c.payload = transmute([]u8)bytes
					}
				}
			}
			d := prepare(s, p, h.identity, s.revision, {now_ms = s.revision}, c, scratch)
			testing.expect_value(t, d.status, Status.Prepared)
			if d.status != .Prepared {return}
			j.records[j.n], j.bytes[j.n] = d.record, bytes
			j.n += 1
			s, scratch = scratch, s
			check_prefix(t, &j, p, s)
			if bytes != "" {
				bad := transmute([]u8)string("forged")
				copy_target := new(Workspace)
				testing.expect(t, !apply_record(scratch, p, d.record, bad, copy_target))
				free(copy_target)
			}
		}
		end, output, frozen := terminal_result(s)
		testing.expect(t, frozen)
		testing.expect_value(t, end.used, u32(1 if limit == 2 else limit))
		if limit < 4 {
			testing.expect(t, end.cause == .Step_Limit && output == "")
		} else {
			testing.expect_value(t, end.cause, Cause.Succeeded)
			testing.expect_value(t, output, `["左\u000a","a\\b\""]`)
			testing.expect_value(t, s.scheduler.joins, u32(1))
		}
		late := prepare(s, p, h.identity, s.revision, {cancel = true}, {}, scratch)
		testing.expect_value(t, late.status, Status.Frozen)
	}
}
