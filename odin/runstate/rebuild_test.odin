#+test
package runstate

import "core:testing"
import fr "../flowrun"

@(private)
Journal :: struct {
	records: [32]Record,
	bytes: [32]string,
	n, cursor: int,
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
check_prefix :: proc(t: ^testing.T, j: ^Journal, plan: ^fr.Plan, current: ^Workspace) {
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
	p, code := fr.plan_compile(transmute([]u8)string(json), context.allocator)
	testing.expect_value(t, code, fr.Code.None)
	if p == nil {return}
	defer fr.plan_release(&p)
	for limit in 2..=4 {
		s, scratch := new(Workspace), new(Workspace)
		defer free(s)
		defer free(scratch)
		h := Header{identity = {run_id = 9, definition = {0 = 1}, policy = {0 = 2}}, limit = u32(limit), deadline_ms = 999}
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
