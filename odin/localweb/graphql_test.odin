#+test
package localweb

import "core:testing"

@(private = "file")
LIVE :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

@(test)
graphql_needs_json_the_served_profile_and_the_exact_bearer :: proc(t: ^testing.T) {
	bearer := Header{"Authorization", "Bearer " + LIVE}
	json_type := Header{"Content-Type", "application/json; charset=utf-8"}
	testing.expect_value(t, graphql_admit([]Header{json_type, bearer}, "team", LIVE), Reject.None)
	testing.expect_value(t, graphql_admit([]Header{json_type, bearer, {"X-Noko-Profile", "team"}}, "team", LIVE), Reject.None)
	testing.expect_value(t, graphql_admit([]Header{bearer}, "team", LIVE), Reject.Media_Type)
	testing.expect_value(t, graphql_admit([]Header{json_type, bearer, {"X-Riela-Profile", "other"}}, "team", LIVE), Reject.Invalid_Profile)
	testing.expect_value(t, graphql_admit([]Header{json_type}, "team", LIVE), Reject.Invalid_Bearer)
	testing.expect_value(t, graphql_admit([]Header{json_type, bearer, bearer}, "team", LIVE), Reject.Invalid_Bearer)
	testing.expect_value(t, graphql_admit([]Header{json_type, {"Authorization", "Bearer " + LIVE + "a"}}, "team", LIVE), Reject.Invalid_Bearer)
	testing.expect_value(t, graphql_admit([]Header{json_type, {"X-Noko-CSRF", LIVE}}, "team", LIVE), Reject.Invalid_Bearer)
	testing.expect_value(t, graphql_admit([]Header{json_type, bearer}, "team", ""), Reject.Invalid_Bearer)

	scratch: [64]u8
	claimed, canonical := graphql_target("/graphql", scratch[:])
	testing.expect(t, claimed && canonical)
	for target in ([]string{"/graphql?x=1", "/%67raphql"}) {
		claimed, canonical = graphql_target(target, scratch[:])
		testing.expectf(t, claimed && !canonical, "canonical %s", target)
	}
	claimed, _ = graphql_target("/graphql/x", scratch[:])
	testing.expect(t, !claimed)
}

@(test)
graphql_attempt_reads_once_and_stays_refused :: proc(t: ^testing.T) {
	testing.expect_value(t, graphql_cap(1024), u64(1024))
	testing.expect_value(t, graphql_cap(max(int)), u64(GRAPHQL_BODY_MAX))
	testing.expect_value(t, graphql_cap(-1), u64(0))

	a: Graphql_Attempt
	testing.expect(t, graphql_head(&a, true, 8, 8))
	testing.expect(t, !graphql_read(&a, true))
	testing.expect(t, graphql_receive(&a, 8) && graphql_dispatch(&a, true, true))
	testing.expect(t, !graphql_read(&a, false))
	testing.expect(t, graphql_read(&a, true) && !graphql_read(&a, true) && a.reads == 1)

	over: Graphql_Attempt
	testing.expect(t, graphql_head(&over, true, 0, 8) && graphql_receive(&over, 8))
	testing.expect(t, !graphql_receive(&over, max(u64)))
	testing.expect(t, over.refusal == .Too_Large && !graphql_dispatch(&over, true, true) && !graphql_read(&over, true))

	stale: Graphql_Attempt
	testing.expect(t, graphql_head(&stale, true, 0, 8) && !graphql_dispatch(&stale, true, false))
	testing.expect(t, stale.phase == .Refused && stale.refusal == .Stale)
	testing.expect(t, !graphql_dispatch(&stale, true, true) && !graphql_send(&stale, true))

	probe: Graphql_Attempt
	testing.expect(t, graphql_send(&probe, true) && graphql_reply(&probe, true) && probe.phase == .Succeeded)
	remote: Graphql_Attempt
	testing.expect(t, !graphql_send(&remote, false) && !graphql_reply(&remote, true) && remote.refusal == .Unsafe_Target)
}

@(private = "file")
dispatched_attempt :: proc() -> (a: Graphql_Attempt) {
	_ = graphql_head(&a, true, 0, 8)
	_ = graphql_dispatch(&a, true, true)
	return
}

@(test)
graphql_field_authority_names_one_field :: proc(t: ^testing.T) {
	own := Graphql_Authority{field = "switchProfileConfiguration", scope = .Admin, write = true}
	testing.expect(t, graphql_authority_allows(own, "switchProfileConfiguration", .Admin, true, true))
	testing.expect(t, !graphql_authority_allows(own, "removeProfileConfiguration", .Admin, true, true))
	testing.expect(t, !graphql_authority_allows(own, "switchProfileConfiguration", .Admin, true, false))
	own.scope = .Operate
	testing.expect(t, !graphql_authority_allows(own, "switchProfileConfiguration", .Admin, true, true))
	own.scope, own.write = .Admin, false
	testing.expect(t, !graphql_authority_allows(own, "switchProfileConfiguration", .Admin, true, true))
}

@(test)
graphql_composite_spends_each_decision_once :: proc(t: ^testing.T) {
	testing.expect(t, graphql_allows(.Read, .Read, false, false, true))
	testing.expect(t, graphql_allows(.Admin, .Operate, true, true, true))
	testing.expect(t, !graphql_allows(.Read, .Operate, true, true, true))
	testing.expect(t, !graphql_allows(.Operate, .Operate, true, false, true))
	testing.expect(t, !graphql_allows(.Admin, .Read, false, false, false))
	testing.expect(t, !graphql_allows(.Admin, .Read, true, true, true))

	early: Graphql_Attempt
	testing.expect(t, !graphql_slot_issue(&early, true, true, 1))
	testing.expect(t, !graphql_write(&early, .Operate, true, true, true, true, true))

	reads := dispatched_attempt()
	testing.expect(t, !graphql_slot_issue(&reads, false, true, 1))
	testing.expect(t, !graphql_slot_issue(&reads, true, false, 1))
	testing.expect(t, graphql_slot_issue(&reads, true, true, 7))
	testing.expect(t, !graphql_slot_issue(&reads, true, true, 8))
	testing.expect(t, !graphql_slot_consume(&reads, 0, true, 8))
	testing.expect(t, !graphql_slot_consume(&reads, 1, true, 7))
	testing.expect(t, !graphql_slot_consume(&reads, 0, false, 7))
	testing.expect(t, graphql_slot_consume(&reads, 0, true, 7))
	testing.expect(t, !graphql_slot_consume(&reads, 0, true, 7))
	testing.expect(t, !graphql_read(&reads, true))
	testing.expect(t, !graphql_write(&reads, .Operate, true, true, true, true, true))
	for n in 1 ..< GRAPHQL_READ_SLOTS {
		testing.expect(t, graphql_slot_issue(&reads, true, true, 7) && graphql_slot_consume(&reads, u8(n), true, 7))
	}
	testing.expect(t, !graphql_slot_issue(&reads, true, true, 7))
	testing.expect_value(t, reads.used, u8(GRAPHQL_READ_SLOTS))

	write := dispatched_attempt()
	testing.expect(t, !graphql_write(&write, .Read, true, true, true, true, true))
	testing.expect(t, !graphql_write(&write, .Operate, false, true, true, true, true))
	testing.expect(t, !graphql_write(&write, .Operate, true, false, true, true, true))
	testing.expect(t, !graphql_write(&write, .Operate, true, true, false, true, true))
	testing.expect(t, !graphql_write(&write, .Operate, true, true, true, false, true))
	testing.expect(t, !graphql_write(&write, .Operate, true, true, true, true, false))
	testing.expect_value(t, write.writes, u8(0))
	testing.expect(t, graphql_write(&write, .Admin, true, true, true, true, true))
	testing.expect(t, !graphql_write(&write, .Admin, true, true, true, true, true))
	testing.expect(t, !graphql_slot_issue(&write, true, true, 1) && !graphql_read(&write, true))

	single := dispatched_attempt()
	testing.expect(t, graphql_read(&single, true) && !graphql_slot_issue(&single, true, true, 1))
	testing.expect(t, !graphql_write(&single, .Operate, true, true, true, true, true))
}

@(test)
probe_record_needs_one_literal_token :: proc(t: ^testing.T) {
	buf: [RECORD_BUF]u8
	record := render_record(buf[:], 7, 4100, LIVE)
	port, token, ok := parse_probe_record(transmute([]u8)record)
	testing.expect(t, ok && port == 4100 && token == LIVE)
	refused := []string {
		`{"host":"127.0.0.1","pid":7,"port":4100}`,
		`{"host":"0.0.0.0","pid":7,"port":4100,"probe_token":"` + LIVE + `"}`,
		`{"host":"localhost","pid":7,"port":4100,"probe_token":"` + LIVE + `"}`,
		`{"host":"127.0.0.1","pid":7,"port":0,"probe_token":"` + LIVE + `"}`,
		`{"host":"127.0.0.1","pid":7,"port":4100,"probe_token":"abc"}`,
		`{"host":"127.0.0.1","pid":7,"port":4100,"probe_token":1}`,
		`{"host":"127.0.0.1","pid":7,"port":4100,"probe_token":"` + LIVE + `","probe_token":"` + LIVE + `"}`,
		`{"host":"127.0.0.1","pid":7,"port":4100,"probe_token":"\u0061` + "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" + `"}`,
	}
	for data in refused {
		_, _, accepted := parse_probe_record(transmute([]u8)data)
		testing.expectf(t, !accepted, "accepted %s", data)
	}
}
