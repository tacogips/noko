package main

import fc "../../flowcore"
import rs ".."

ONE :: `{"format":"noko-local-v1","id":"one","entryStepId":"s","nodes":[{"id":"n","kind":"`
REST :: `"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

clock_matrix :: proc(spaces: []rs.Workspace) {
	for fail_node in ([2]bool{false, true}) {
		json := string(ONE+"fail"+REST) if fail_node else string(ONE+"literal"+`","text":"ok`+REST)
		plan, code := fc.plan_compile(transmute([]u8)json, context.allocator)
		assert(code == .None)
		defer fc.plan_release(&plan)
		for scenario in 0..=19 {
			if fail_node && scenario != 0 {continue}
			h := rs.Header{identity={run_id=9, definition={0=1}, policy={0=2}}, limit=1, deadline_ms=30, start_ms=10}
			if scenario == 12 || scenario == 13 {h.stall_ms = 5}
			if scenario == 15 {h.start_ms = max(u64)-1}
			if scenario == 16 {h.deadline_ms = 10000}
			s, scratch := &spaces[0], &spaces[1]
			assert(rs.create(s, plan, h))
			direct, ok := fc.sched_init(plan, 9, 1)
			assert(ok)
			ticket, issued := fc.sched_issue(&direct)
			assert(issued)
			sample := rs.Sample{now_ms=h.start_ms}
			first := rs.prepare(s, plan, h.identity, 1, sample, {event={op=.Reserve}}, scratch)
			assert(first.status == .Prepared && first.record.issued[0].ticket == ticket)
			key := first.record.issued[0]
			s, scratch = scratch, s
			dispatch := rs.prepare(s, plan, h.identity, 2, sample, {event={op=.Dispatch, key=key}}, scratch)
			assert(dispatch.status == .Prepared)
			s, scratch = scratch, s
			command := rs.Command{event={op=.Complete, key=key, outcome=.Success}}
			want := rs.Cause.Succeeded
			if fail_node {
				rejected := rs.prepare(s, plan, h.identity, 3, sample, command, scratch)
				assert(rejected.status == .Invalid)
			}
			switch scenario {
			case 0..=5:
				outcomes := [6]rs.Outcome{.Failed,.Internal,.Out_Of_Memory,.Timeout,.Cancelled,.Lost}
				causes := [6]rs.Cause{.Failed,.Internal,.Out_Of_Memory,.Timeout,.Cancelled,.Ambiguous}
				terms := [6]fc.Term{.Failed,.Internal,.Out_Of_Memory,.Timeout,.Cancelled,.Internal}
				command.outcome, want = outcomes[scenario], causes[scenario]
				if scenario != 5 {assert(fc.sched_settle_fail(&direct, ticket, terms[scenario]))}
			case 6..=9:
				reasons := [4]rs.Stop_Reason{.Cancel,.Clock_Lost,.Internal,.Out_Of_Memory}
				causes := [4]rs.Cause{.Cancelled,.Timeout,.Internal,.Out_Of_Memory}
				command = {event={op=.Stop, reason=reasons[scenario-6]}}
				want = causes[scenario-6]
			case 10: sample.now_ms = 39
			case 11: sample.now_ms, want = 40, .Timeout
			case 12, 13:
				progress := rs.Command{event={op=.Progress,key=key}}
				assert(rs.prepare(s, plan, h.identity, 3, sample, progress, scratch).status == .Idle)
				assert(rs.prepare(s, plan, h.identity, 3, {now_ms=14}, progress, scratch).status == .Prepared)
				s, scratch = scratch, s
				assert(rs.active_view(s)[0].last_progress_ms == 14)
				sample.now_ms = 18
				if scenario == 13 {sample.now_ms, want = 19, .Stalled}
			case 14: sample.now_ms, want = 9, .Timeout
			case 15: sample.now_ms = max(u64)
			case 16:
				for rev in 3..<rs.MAX_REVISION-1 {
					sample.now_ms += 1
					progress := rs.Command{event={op=.Progress,key=key}}
					assert(rs.prepare(s, plan, h.identity, u64(rev), sample, progress, scratch).status == .Prepared)
					s, scratch = scratch, s
				}
				assert(rs.head_revision(s) == rs.MAX_REVISION-1)
				sample.now_ms += 1
				command, want = {event={op=.Progress,key=key}}, .Exhausted
			case 17: sample, want = {now_ms=40, cancel=true}, .Cancelled
			case 18: sample, want = {now_ms=9, cancel=true}, .Cancelled
			case 19: sample.now_ms = 35 // stall disabled
			}
			finish := rs.prepare(s, plan, h.identity, rs.head_revision(s), sample, command, scratch)
			assert(finish.status == .Prepared)
			s, scratch = scratch, s
			end, output, valid := rs.terminal_result(s)
			assert(valid && end.cause == want && end.used == 1)
			assert(output == ("ok" if want == .Succeeded else ""))
			if scenario == 16 {assert(end.revision == rs.MAX_REVISION)}
			late := rs.prepare(s, plan, h.identity, end.revision, sample, {event={op=.Progress,key=key}}, scratch)
			assert(late.status == .Frozen)
		}
	}
}
