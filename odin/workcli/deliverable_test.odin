#+test
package workcli

import wd "../workdeliverables"
import wp "../workplan"
import "core:strings"
import "core:testing"

DIGEST_A :: "aa00000000000000000000000000000000000000000000000000000000000001"
DIGEST_B :: "bb00000000000000000000000000000000000000000000000000000000000002"

@(private)
fence_args :: proc(action: string, extra: ..string) -> []string {
	out := make([dynamic]string, 0, 24, context.temp_allocator)
	append(&out, action, "--store", "/work/dir", "--topic", "topic:demo", "--task", "3", "--revision", "5", "--generation", "1", "--attempt", "2", "--delivery", DIGEST_A, "--accept", DIGEST_B)
	append(&out, ..extra)
	return out[:]
}

@(test)
frames_split_exactly :: proc(t: ^testing.T) {
	data := []u8{0, 0, 0, 2, '{', '}', 'a', 'b'}
	meta, payload, why := frame_split(data)
	testing.expect_value(t, why, Frame_Error.None)
	testing.expect_value(t, string(meta), "{}")
	testing.expect_value(t, string(payload), "ab")
	_, _, why = frame_split(data[:3])
	testing.expect_value(t, why, Frame_Error.Truncated)
	_, _, why = frame_split(data[:5])
	testing.expect_value(t, why, Frame_Error.Truncated)
	_, _, why = frame_split(data[:6])
	testing.expect_value(t, why, Frame_Error.Empty_Payload)
	_, _, why = frame_split([]u8{0, 0, 0, 1, '{', 'a'})
	testing.expect_value(t, why, Frame_Error.Bad_Length)
	_, _, why = frame_split([]u8{0xff, 0xff, 0xff, 0xff, 1})
	testing.expect_value(t, why, Frame_Error.Bad_Length)
	big := make([]u8, 4 + 2 + wd.MAX_PAYLOAD + 1, context.temp_allocator)
	big[3] = 2
	_, _, why = frame_split(big)
	testing.expect_value(t, why, Frame_Error.Too_Large)
	exact := make([]u8, 4 + 2 + wd.MAX_PAYLOAD, context.temp_allocator)
	exact[3] = 2
	exact[6] = 1
	_, payload, why = frame_split(exact)
	testing.expect_value(t, why, Frame_Error.None)
	testing.expect_value(t, len(payload), wd.MAX_PAYLOAD)
	huge := make([]u8, MAX_FRAME + 1, context.temp_allocator)
	_, _, why = frame_split(huge)
	testing.expect_value(t, why, Frame_Error.Too_Large)
}

@(test)
parsing_requires_every_fence_and_rejects_forms :: proc(t: ^testing.T) {
	p, why := parse_deliverable(.List, fence_args("deliverable-list"))
	testing.expect_value(t, why, Usage.None)
	testing.expect_value(t, u64(p.fence.task), u64(3))
	testing.expect_value(t, p.fence.revision, u64(5))
	testing.expect_value(t, p.fence.attempt, u64(2))
	testing.expect_value(t, p.limit, wd.MAX_PAGE)
	// Every fence option is required.
	full := fence_args("deliverable-list")
	for skip in 0 ..< 6 {
		args := make([dynamic]string, context.temp_allocator)
		append(&args, full[0], full[1], full[2], full[3], full[4])
		for i := 5; i < len(full); i += 2 {
			if (i - 5) / 2 == skip {continue}
			append(&args, full[i], full[i + 1])
		}
		_, why = parse_deliverable(.List, args[:])
		testing.expect_value(t, why, Usage.Missing_Fence)
	}
	_, why = parse_deliverable(.List, fence_args("deliverable-list", "--limit", "33"))
	testing.expect_value(t, why, Usage.Invalid_Number)
	_, why = parse_deliverable(.List, fence_args("deliverable-list", "--limit", "0"))
	testing.expect_value(t, why, Usage.Invalid_Number)
	p, why = parse_deliverable(.List, fence_args("deliverable-list", "--limit", "32", "--after", "7"))
	testing.expect(t, why == .None && p.limit == 32 && p.after == 7)
	_, why = parse_deliverable(.List, fence_args("deliverable-list", "--limit", "1", "--limit", "2"))
	testing.expect_value(t, why, Usage.Repeated_Option)
	_, why = parse_deliverable(.List, fence_args("deliverable-list", "--id", DIGEST_A))
	testing.expect_value(t, why, Usage.Unknown_Option)
	_, why = parse_deliverable(.List, fence_args("deliverable-list", "--write"))
	testing.expect_value(t, why, Usage.Write_Option_On_Read)
	_, why = parse_deliverable(.Verify, fence_args("deliverable-verify"))
	testing.expect_value(t, why, Usage.Missing_Fence)
	_, why = parse_deliverable(.Verify, fence_args("deliverable-verify", "--id", "ZZ"))
	testing.expect_value(t, why, Usage.Invalid_Digest)
	_, why = parse_deliverable(.Verify, fence_args("deliverable-verify", "--id", strings.repeat("0", 64, context.temp_allocator)))
	testing.expect_value(t, why, Usage.Invalid_Digest)
	_, why = parse_deliverable(.Verify, fence_args("deliverable-verify", "--id", DIGEST_A, "--export", "--json"))
	testing.expect_value(t, why, Usage.Unknown_Option)
	p, why = parse_deliverable(.Verify, fence_args("deliverable-verify", "--id", DIGEST_A, "--export"))
	testing.expect(t, why == .None && p.export && p.has_id)
	_, why = parse_deliverable(.Record, fence_args("deliverable-record", "--export"))
	testing.expect_value(t, why, Usage.Unknown_Option)
	_, why = parse_deliverable(.Record, fence_args("deliverable-record", "--after", "1"))
	testing.expect_value(t, why, Usage.Unknown_Option)
	_, why = parse_deliverable(.Record, fence_args("deliverable-record", "stray"))
	testing.expect_value(t, why, Usage.Wrong_Arguments)
	_, why = parse_deliverable(.Record, fence_args("deliverable-record", "--task", "4"))
	testing.expect_value(t, why, Usage.Repeated_Option)
	zero := fence_args("deliverable-list")
	zero[6] = "0"
	_, why = parse_deliverable(.List, zero)
	testing.expect_value(t, why, Usage.Invalid_Number)
	p, why = parse_deliverable(.List, []string{"deliverable-list", "--help"})
	testing.expect(t, why == .None && p.help)
	_, why = parse_deliverable(.List, []string{"deliverable-list", "--help", "--json"})
	testing.expect_value(t, why, Usage.Help_Not_Alone)
}

@(test)
admission_follows_the_work_rules :: proc(t: ^testing.T) {
	grants := []string{"--profile", "local", "--target", "local", "--operation", "noko.work.deliverable-record", "--write", "--expected", "9"}
	p, why := parse_deliverable(.Record, fence_args("deliverable-record", ..grants))
	testing.expect_value(t, why, Usage.None)
	cap := p.cap
	cap.store = true
	testing.expect_value(t, wp.deliverable_admit(.Record, p.topic, cap), wp.Refusal.None)
	testing.expect_value(t, cap.expected, u64(9))
	// Each missing or wrong grant has its own refusal.
	missing := cap
	missing.profile = .Absent
	testing.expect_value(t, wp.deliverable_admit(.Record, p.topic, missing), wp.Refusal.Denied_Profile)
	missing = cap
	missing.target = .Other
	testing.expect_value(t, wp.deliverable_admit(.Record, p.topic, missing), wp.Refusal.Denied_Target)
	missing = cap
	missing.write = false
	testing.expect_value(t, wp.deliverable_admit(.Record, p.topic, missing), wp.Refusal.Denied_Write)
	missing = cap
	missing.granted = .List
	testing.expect_value(t, wp.deliverable_admit(.Record, p.topic, missing), wp.Refusal.Denied_Operation)
	missing = cap
	missing.op_grant = .Unknown
	testing.expect_value(t, wp.deliverable_admit(.Record, p.topic, missing), wp.Refusal.Denied_Operation)
	missing = cap
	missing.has_expected = false
	testing.expect_value(t, wp.deliverable_admit(.Record, p.topic, missing), wp.Refusal.Denied_Version)
	missing = cap
	missing.store = false
	testing.expect_value(t, wp.deliverable_admit(.Record, p.topic, missing), wp.Refusal.Denied_Store)
	// A read accepts no grant at all.
	testing.expect_value(t, wp.deliverable_admit(.List, p.topic, cap), wp.Refusal.Write_On_Read)
	read := wp.Deliverable_Cap{store = true}
	testing.expect_value(t, wp.deliverable_admit(.List, p.topic, read), wp.Refusal.None)
	testing.expect_value(t, wp.deliverable_admit(.Verify, p.topic, read), wp.Refusal.None)
	// Names are exact.
	for op in wp.Deliverable_Op {
		got, ok := wp.deliverable_parse(wp.deliverable_name(op))
		testing.expect(t, ok && got == op)
		id := strings.concatenate({wp.DELIVERABLE_PREFIX, wp.deliverable_name(op)}, context.temp_allocator)
		got, ok = wp.deliverable_parse_id(id)
		testing.expect(t, ok && got == op)
	}
	_, ok := wp.deliverable_parse("deliverable-")
	testing.expect(t, !ok)
	_, ok = wp.deliverable_parse_id("noko.work.deliverable")
	testing.expect(t, !ok)
}

@(test)
rendering_never_prints_inputs :: proc(t: ^testing.T) {
	rep := Deliverable_Report {
		op       = .Record,
		outcome  = .Ok,
		has_item = true,
		item     = Deliverable_Item{id = wd.Digest{0 = 0xab}, seq = 4, kind = .Local_Only, digest = wd.Digest{0 = 0xcd}, length = 11, version = 8},
		has_board = true,
		board    = 8,
	}
	b: Buffer
	defer buffer_release(&b)
	render_deliverable(&rep, true, &b)
	text := string(b.data[:])
	testing.expect(t, strings.has_prefix(text, `{"op":"deliverable-record","outcome":"ok"`))
	testing.expect(t, strings.contains(text, `"id":"ab00`) && strings.contains(text, `"sequence":4`) && strings.contains(text, `"length":11`))
	testing.expect(t, strings.has_suffix(text, "}\n") && strings.count(text, "\n") == 1)
	rep.outcome, rep.reason, rep.has_item = .Stale_Task, "stale", false
	clear(&b.data)
	render_deliverable(&rep, false, &b)
	testing.expect_value(t, string(b.data[:]), "noko work deliverable-record: stale_task (stale)\nversion: 8\n")
}

@(test)
every_reason_has_an_outcome_and_a_stable_slug :: proc(t: ^testing.T) {
	for r in wd.Reason {
		slug := wd.reason_slug(r)
		testing.expect(t, len(slug) > 0)
		o := outcome_of_deliverable(r)
		testing.expect_value(t, exit_code(o) == 0, r == .None)
	}
	testing.expect_value(t, outcome_of_deliverable(.Stale), Outcome.Stale_Task)
	testing.expect_value(t, outcome_of_deliverable(.Indeterminate), Outcome.Indeterminate)
}
