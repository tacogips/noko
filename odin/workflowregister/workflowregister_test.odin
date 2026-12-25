#+test
package workflowregister

import "core:strings"
import "core:testing"

@(test)
register_grammar_is_exact :: proc(t: ^testing.T) {
	a, e := parse_register({"-", "--id=next-one", "--overwrite", "--output", "json"})
	testing.expect(t, e == .None && a.source == "-" && a.id == "next-one" && a.has_id && a.overwrite && a.output == .Json)
	b, be := parse_register({"w.json"})
	testing.expect(t, be == .None && b.output == .Text && !b.overwrite && !b.has_id)
	cases := []struct {
		args: []string,
		want: Parse_Error,
	} {
		{{}, .Missing_Operand},
		{{"a", "b"}, .Extra_Argument},
		{{"a", "--unknown"}, .Unknown_Flag},
		{{"a", "--overwrite", "--overwrite"}, .Duplicate_Flag},
		{{"a", "--overwrite=true"}, .Unknown_Flag},
		{{"a", "--id"}, .Missing_Value},
		{{"a", "--id", "--overwrite"}, .Missing_Value},
		{{"a", "--id", "../x"}, .Invalid_Id},
		{{"a", "--id=a..b"}, .Invalid_Id},
		{{"a", "--output", "yaml"}, .Invalid_Output},
		{{"a", "--mutable"}, .Removed_Flag},
		{{"a", "--workflow-definition-dir=x"}, .Removed_Flag},
		{{"a", "--session-store", "x"}, .Removed_Flag},
		{{"--exclude-mutable"}, .Removed_Flag},
	}
	for c in cases {
		_, got := parse_register(c.args)
		testing.expect_value(t, got, c.want)
	}
}

@(test)
self_improve_grammar_is_exact :: proc(t: ^testing.T) {
	digest := strings.repeat("a", 64)
	defer delete(digest)
	a, e := parse_self_improve({"demo", "--source-session-id=7", "--yes", "--change-set-id", "cs-1", "--expected-digest", digest, "--reason", "why"})
	testing.expect(t, e == .None && a.yes && !a.dry_run && a.session == 7 && a.expected_digest == digest && a.reason == "why")
	b, be := parse_self_improve({"demo", "--source-session-id", "7", "--dry-run"})
	testing.expect(t, be == .None && b.dry_run && !b.has_reason)
	long := strings.repeat("r", 248)
	defer delete(long)
	_, fits := parse_self_improve({"demo", "--source-session-id", "7", "--dry-run", "--reason", long[:247]})
	testing.expect_value(t, fits, Parse_Error.None)
	_, over := parse_self_improve({"demo", "--source-session-id", "7", "--dry-run", "--reason", long})
	testing.expect_value(t, over, Parse_Error.Invalid_Reason)
	base := []string{"demo", "--source-session-id", "7"}
	cases := []struct {
		tail: []string,
		want: Parse_Error,
	} {
		{{}, .Mode_Required},
		{{"--dry-run", "--yes"}, .Mode_Required},
		{{"--yes"}, .Apply_Arguments_Required},
		{{"--dry-run", "--review-session-id=1"}, .Review_Session},
		{{"--dry-run", "--mutable"}, .Removed_Flag},
		{{"--dry-run", "--expected-digest", "abc"}, .Invalid_Digest},
		{{"--dry-run", "--reason", "  "}, .Invalid_Reason},
		{{"--dry-run", "--reason", "a\nb"}, .Invalid_Reason},
		{{"--dry-run", "extra"}, .Extra_Argument},
		{{"--dry-run", "--dry-run"}, .Duplicate_Flag},
	}
	for c in cases {
		args := make([dynamic]string, context.temp_allocator)
		append(&args, ..base)
		append(&args, ..c.tail)
		_, got := parse_self_improve(args[:])
		testing.expect_value(t, got, c.want)
	}
	for session in ([]string{"0", "07", "-1", "x", "18446744073709551616"}) {
		_, got := parse_self_improve({"demo", "--source-session-id", session, "--dry-run"})
		testing.expect_value(t, got, Parse_Error.Invalid_Session)
	}
}

@(test)
register_overwrite_gate :: proc(t: ^testing.T) {
	for bits in 0 ..< 32 {
		f := Register_Facts{bits & 1 != 0, bits & 2 != 0, bits & 4 != 0, bits & 8 != 0, bits & 16 != 0}
		want := !f.exists || (f.overwrite && f.user_owned && f.live && !f.claimed)
		testing.expect_value(t, register_mutates(decide_register(f)), want)
	}
	testing.expect_value(t, decide_register({exists = true, user_owned = true, overwrite = true}), Register_Decision.Deleted_Refused)
}

@(test)
self_improve_apply_needs_every_fact :: proc(t: ^testing.T) {
	ready := Self_Improve_Facts {
		mode = .Apply, session_confirmed = true, session_succeeded = true, evidence_matches = true,
		workflow_available = true, proposal_matches = true, change_set_present = true,
		expected_present = true, reason_present = true, change_set_matches = true,
		expected_matches = true, base_revision_matches = true,
	}
	testing.expect_value(t, decide_self_improve(ready), Self_Improve_Decision.Apply_Commit)
	dry := ready
	dry.mode = .Dry_Run
	testing.expect_value(t, decide_self_improve(dry), Self_Improve_Decision.Propose)
	f := ready
	f.expected_matches = false
	testing.expect_value(t, decide_self_improve(f), Self_Improve_Decision.Digest_Mismatch)
	f = ready
	f.session_confirmed = false
	testing.expect_value(t, decide_self_improve(f), Self_Improve_Decision.Session_Evidence_Missing)
	f = ready
	f.base_revision_matches = false
	testing.expect_value(t, decide_self_improve(f), Self_Improve_Decision.Definition_Conflict)
	f.prior_settled = true
	testing.expect_value(t, decide_self_improve(f), Self_Improve_Decision.Replayed_Applied)
	f = ready
	f.reason_present = false
	testing.expect_value(t, decide_self_improve(f), Self_Improve_Decision.Missing_Apply_Arguments)
}

@(test)
evidence_shape_is_strict :: proc(t: ^testing.T) {
	digest := strings.repeat("b", 64)
	defer delete(digest)
	good := strings.concatenate({`{"workflowId":"demo","baseDigest":"`, digest, `","replacementText":"x","nodeId":"n"}` + "\n"})
	defer delete(good)
	e, ok := parse_evidence(transmute([]u8)good, context.allocator)
	testing.expect(t, ok && e.workflow_id == "demo" && e.replacement_text == "x" && e.node_id == "n" && e.base_digest == digest)
	release_evidence(&e)
	trailing := strings.concatenate({good, "x"})
	defer delete(trailing)
	extra := strings.concatenate({`{"workflowId":"demo","baseDigest":"`, digest, `","replacementText":"x","other":"y"}`})
	defer delete(extra)
	for bad in ([]string{trailing, extra, `[]`, `{}`, `{"workflowId":"demo","baseDigest":"ab","replacementText":"x"}`, "not json"}) {
		_, bad_ok := parse_evidence(transmute([]u8)bad, context.allocator)
		testing.expect(t, !bad_ok)
	}
}

@(test)
identifiers_and_output_are_deterministic :: proc(t: ^testing.T) {
	a, b: [PROPOSAL_ID_BYTES]u8
	first := proposal_id(&a, "7", {0 = 1}, 3)
	testing.expect_value(t, proposal_id(&b, "7", {0 = 1}, 3), first)
	testing.expect(t, strings.has_prefix(first, PROPOSAL_PREFIX) && valid_id(first))
	testing.expect(t, proposal_id(&b, "8", {0 = 1}, 3) != first)
	cs: [CHANGE_SET_ID_BYTES]u8
	testing.expect(t, valid_id(change_set_id(&cs, "7", first, {}, "00")))
	one := self_improve_request_id({}, "demo", "cs-1", "d")
	testing.expect(t, one != ([16]u8{}) && one != self_improve_request_id({}, "demo", "cs-2", "d"))
	out := strings.builder_make()
	defer strings.builder_destroy(&out)
	register_render(&out, .Json, "demo", "ab", 2)
	testing.expect_value(t, strings.to_string(out), `{"digest":"ab","id":"demo","revision":2,"workflow_id":"demo"}` + "\n")
	strings.builder_reset(&out)
	self_improve_render(&out, {base_revision = "b", change_set_id = "c", operator_reason = `q"`, proposal_id = "p", source_session_id = "7", status = "proposed"})
	testing.expect_value(t, strings.to_string(out), `{"baseRevision":"b","changeSetId":"c","expectedDigest":null,"operatorReason":"q\"","proposalId":"p","reason":null,"replayed":false,"sourceSessionId":"7","status":"proposed"}` + "\n")
}
