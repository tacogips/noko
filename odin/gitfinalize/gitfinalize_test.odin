#+test
package gitfinalize

import "core:testing"

P_HEX :: "1111111111111111111111111111111111111111"
C_HEX :: "2222222222222222222222222222222222222222"
W_HEX :: "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"
REF_TXT :: "refs/heads/noko-finalize/main"

SINK_TEXT :: "noko-git-v1 " + W_HEX + " " + REF_TXT + " " + P_HEX + " " + C_HEX

sink_text :: proc() -> string {
	return SINK_TEXT
}

request_of :: proc(s: Sink) -> Request {
	return Request{w = s.w, ref = s.ref, ref_len = s.ref_len, p = s.p, c = s.c}
}

@(test)
sink_roundtrip_and_strictness :: proc(t: ^testing.T) {
	s, r := sink_parse(sink_text())
	testing.expect_value(t, r, Reason.None)
	testing.expect(t, string(s.ref[:s.ref_len]) == REF_TXT)
	bad := []string{
		"", SINK_TEXT + " ", SINK_TEXT + "\n", " " + SINK_TEXT,
		"noko-git-v2 " + W_HEX + " " + REF_TXT + " " + P_HEX + " " + C_HEX,
		"noko-git-v1  " + W_HEX + " " + REF_TXT + " " + P_HEX + " " + C_HEX,
		"noko-git-v1 " + W_HEX + " " + REF_TXT + " " + P_HEX,
		"noko-git-v1 " + W_HEX + " " + REF_TXT + " " + P_HEX + " " + P_HEX,
		"noko-git-v1 " + W_HEX + " refs/heads/main " + P_HEX + " " + C_HEX,
		"noko-git-v1 0011 " + REF_TXT + " " + P_HEX + " " + C_HEX,
	}
	for text in bad {
		_, reason := sink_parse(text)
		testing.expect(t, reason != .None, text)
	}
}

@(test)
ref_namespace_is_exact :: proc(t: ^testing.T) {
	testing.expect(t, ref_valid("refs/heads/noko-finalize/a"))
	testing.expect(t, ref_valid("refs/heads/noko-finalize/a0-b"))
	for text in ([]string{
		"refs/heads/noko-finalize/", "refs/heads/noko-finalize/-a", "refs/heads/noko-finalize/0a",
		"refs/heads/noko-finalize/A", "refs/heads/noko-finalize/a/b", "refs/heads/noko-finalize/a..b",
		"refs/heads/main", "refs/tags/noko-finalize/a", "HEAD", "refs/heads/noko-finalize/a.lock",
		"refs/heads/noko-finalize/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
	}) {
		testing.expect(t, !ref_valid(text), text)
	}
}

@(test)
oid_rejects_zero_case_and_length :: proc(t: ^testing.T) {
	testing.expect(t, oid_valid(P_HEX))
	testing.expect(t, !oid_valid("0000000000000000000000000000000000000000"))
	testing.expect(t, !oid_valid("ABCDEFABCDEFABCDEFABCDEFABCDEFABCDEFABCD"))
	testing.expect(t, !oid_valid("abc"))
}

@(test)
select_requires_every_field :: proc(t: ^testing.T) {
	s, _ := sink_parse(sink_text())
	req := request_of(s)
	g := Generation{run_id = 7, revision = 3, ticket = {1, 0, 0, 0}, attempt = 1}
	testing.expect_value(t, select(s, req, g, g, true, false, false), Reason.None)
	testing.expect_value(t, select(s, req, g, g, false, false, false), Reason.Missing_Evidence)
	testing.expect_value(t, select(s, req, g, g, true, true, false), Reason.Missing_Evidence)
	testing.expect_value(t, select(s, req, g, g, true, false, true), Reason.Missing_Evidence)
	other := g
	other.digest[0] = 1
	testing.expect_value(t, select(s, req, g, other, true, false, false), Reason.Identity)
	other = g
	other.revision = 4
	testing.expect_value(t, select(s, req, g, other, true, false, false), Reason.Identity)
	forged := req
	forged.p[0] = '3'
	testing.expect_value(t, select(s, forged, g, g, true, false, false), Reason.Lineage)
	moved := req
	moved.w[0] = '1'
	testing.expect_value(t, select(s, moved, g, g, true, false, false), Reason.Workspace)
}

@(test)
lineage_needs_one_parent_equal_to_p :: proc(t: ^testing.T) {
	s, _ := sink_parse(sink_text())
	testing.expect_value(t, lineage(true, true, 1, s.p, s.p), Reason.None)
	testing.expect_value(t, lineage(true, true, 2, s.p, s.p), Reason.Lineage)
	testing.expect_value(t, lineage(true, true, 0, s.p, s.p), Reason.Lineage)
	testing.expect_value(t, lineage(true, true, 1, s.c, s.p), Reason.Lineage)
	testing.expect_value(t, lineage(false, true, 1, s.p, s.p), Reason.Lineage)
	testing.expect_value(t, lineage(true, false, 1, s.p, s.p), Reason.Lineage)
}

@(test)
recovery_table_is_exact :: proc(t: ^testing.T) {
	testing.expect_value(t, observe(false, .Absent, .Is_P), Decision{.Start_Intent, .None})
	testing.expect_value(t, observe(false, .Absent, .Is_C), Decision{.Deny, .No_Intent})
	testing.expect_value(t, observe(false, .Absent, .Other), Decision{.Deny, .No_Intent})
	testing.expect_value(t, observe(true, .Pending, .Is_P), Decision{.Send_Cas, .Unchanged})
	testing.expect_value(t, observe(true, .Pending, .Is_C), Decision{.Settle_Done, .None})
	testing.expect_value(t, observe(true, .Pending, .Other), Decision{.Record_Conflict, .Divergent})
	testing.expect_value(t, observe(true, .Done, .Is_C), Decision{.Return_Done, .Done})
	testing.expect_value(t, observe(true, .Done, .Is_P), Decision{.Report_Divergence, .Drift})
	testing.expect_value(t, observe(true, .Done, .Other), Decision{.Report_Divergence, .Drift})
	testing.expect_value(t, observe(true, .Conflict, .Is_P), Decision{.Report_Divergence, .Conflict})
	for phase in Phase {
		testing.expect_value(t, observe(true, phase, .Unknown).action, Action.Report_Unknown)
		testing.expect_value(t, observe(true, phase, .Missing).action, Action.Report_Unknown)
	}
}

@(test)
reconcile_at_c_never_sends_cas :: proc(t: ^testing.T) {
	for present in ([]bool{false, true}) {
		for phase in Phase {
			for tip in Tip {
				d := observe(present, phase, tip)
				if tip == .Is_C {
					testing.expect(t, d.action != .Send_Cas && d.action != .Start_Intent)
				}
				if d.action == .Send_Cas {
					testing.expect(t, present && phase == .Pending && tip == .Is_P)
				}
			}
		}
	}
}

@(test)
publication_requires_every_guard :: proc(t: ^testing.T) {
	ok := Guards{true, true, true, true, true, true, true, true, true, true, false, false}
	testing.expect_value(t, publish_allowed(ok), Reason.None)
	for i in 0 ..< 12 {
		g := ok
		fields := [12]^bool{&g.owner_valid, &g.cursor_valid, &g.generation_ok, &g.root_ok, &g.host_ok, &g.binding_ok, &g.receipt_ok, &g.workspace_ok, &g.ref_direct, &g.claim_exact, &g.revoked, &g.cancelled}
		fields[i]^ = !fields[i]^
		testing.expect(t, publish_allowed(g) != .None, "one flipped guard must deny")
	}
}

@(test)
adoption_is_same_lineage_and_monotone :: proc(t: ^testing.T) {
	s, _ := sink_parse(sink_text())
	c := Claim{workspace = s.w, ref = s.ref, ref_len = s.ref_len, p = s.p, c = s.c, epoch = 1}
	r := Record{phase = .Pending, claim = c}
	e, reason := adopt(r, c)
	testing.expect_value(t, reason, Reason.None)
	testing.expect_value(t, e, u64(2))
	other_run := c
	other_run.generation.run_id = 9
	_, reason = adopt(r, other_run)
	testing.expect_value(t, reason, Reason.Identity)
	r.claim.epoch = MAX_EPOCH
	_, reason = adopt(r, c)
	testing.expect_value(t, reason, Reason.Exhausted)
	r = Record{phase = .Done, claim = c}
	_, reason = adopt(r, c)
	testing.expect_value(t, reason, Reason.Conflict)
}

child_evidence_vector :: proc() -> Child_Evidence {
	return Child_Evidence{
		generation = {run_id = 8, revision = 3, ticket = {1, 0, 0, 0}, attempt = 1},
		parent = 7, parent_revision = 5,
	}
}

// The same vectors as the Lean examples. One field changes in each negative.
@(test)
derived_eligibility_requires_exact_evidence_and_own_approval :: proc(t: ^testing.T) {
	e := child_evidence_vector()
	ok := Child_Approval{repo = true, grant = true, parent_grant = true, policy = true}
	testing.expect_value(t, derived_eligible(e, e, ok), Reason.None)
	o := e
	o.generation.run_id = 9
	testing.expect_value(t, derived_eligible(e, o, ok), Reason.Identity)
	o = e
	o.generation.revision = 4
	testing.expect_value(t, derived_eligible(e, o, ok), Reason.Identity)
	o = e
	o.generation.definition[0] = 1
	testing.expect_value(t, derived_eligible(e, o, ok), Reason.Identity)
	o = e
	o.generation.policy[0] = 1
	testing.expect_value(t, derived_eligible(e, o, ok), Reason.Identity)
	o = e
	o.generation.digest[0] = 1
	testing.expect_value(t, derived_eligible(e, o, ok), Reason.Identity)
	o = e
	o.generation.ticket[0] = 2
	testing.expect_value(t, derived_eligible(e, o, ok), Reason.Identity)
	o = e
	o.generation.attempt = 2
	testing.expect_value(t, derived_eligible(e, o, ok), Reason.Identity)
	o = e
	o.lineage[0] = 1
	testing.expect_value(t, derived_eligible(e, o, ok), Reason.Lineage)
	o = e
	o.parent = 6
	testing.expect_value(t, derived_eligible(e, o, ok), Reason.Lineage)
	o = e
	o.parent_revision = 6
	testing.expect_value(t, derived_eligible(e, o, ok), Reason.Lineage)
	o = e
	o.parent_chain[0] = 1
	testing.expect_value(t, derived_eligible(e, o, ok), Reason.Lineage)
	a := ok
	a.repo = false
	testing.expect_value(t, derived_eligible(e, e, a), Reason.Grant)
	a = ok
	a.grant = false
	testing.expect_value(t, derived_eligible(e, e, a), Reason.Grant)
	a = ok
	a.policy = false
	testing.expect_value(t, derived_eligible(e, e, a), Reason.Unsupported_Policy)
}

@(test)
derived_publication_repeats_evidence_after_live_guards :: proc(t: ^testing.T) {
	e := child_evidence_vector()
	ok := Child_Approval{repo = true, grant = true, policy = true}
	live := Guards{true, true, true, true, true, true, true, true, true, true, false, false}
	testing.expect_value(t, derived_publish_allowed(e, e, ok, live), Reason.None)
	changed := e
	changed.lineage[0] = 1
	testing.expect_value(t, derived_publish_allowed(e, changed, ok, live), Reason.Lineage)
	revoked := live
	revoked.revoked = true
	testing.expect_value(t, derived_publish_allowed(e, changed, ok, revoked), Reason.Revoked)
}
