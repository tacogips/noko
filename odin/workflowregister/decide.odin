package workflowregister

// Facts of the current catalog head, established by the host.
Register_Facts :: struct {
	exists, live, user_owned, claimed, overwrite: bool,
}

Register_Decision :: enum u8 {Create, Overwrite, Duplicate_Refused, Ownership_Conflict, Deleted_Refused}

register_mutates :: proc(d: Register_Decision) -> bool {
	return d == .Create || d == .Overwrite
}

decide_register :: proc(f: Register_Facts) -> Register_Decision {
	if !f.exists {return .Create}
	if !f.live {return .Deleted_Refused}
	if !f.user_owned || f.claimed {return .Ownership_Conflict}
	if !f.overwrite {return .Duplicate_Refused}
	return .Overwrite
}

Mode :: enum u8 {Dry_Run, Apply}

// Every field is a fact the host verified. prior_settled means a durable
// receipt for this exact change already holds the expected content.
Self_Improve_Facts :: struct {
	mode:                                                Mode,
	session_confirmed, session_succeeded, evidence_matches: bool,
	workflow_available:                                  bool,
	proposal_matches:                                    bool,
	change_set_present, expected_present, reason_present: bool,
	change_set_matches, expected_matches:                bool,
	prior_settled, base_revision_matches:                bool,
}

Self_Improve_Decision :: enum u8 {
	Propose,
	Apply_Commit,
	Replayed_Applied,
	Definition_Conflict,
	Change_Set_Mismatch,
	Proposal_Mismatch,
	Digest_Mismatch,
	Missing_Apply_Arguments,
	Session_Evidence_Missing,
	Workflow_Unavailable,
}

self_improve_mutates :: proc(d: Self_Improve_Decision) -> bool {
	return d == .Apply_Commit
}

decide_self_improve :: proc(f: Self_Improve_Facts) -> Self_Improve_Decision {
	if !f.session_confirmed || !f.session_succeeded || !f.evidence_matches {return .Session_Evidence_Missing}
	if !f.workflow_available {return .Workflow_Unavailable}
	if !f.proposal_matches {return .Proposal_Mismatch}
	if f.mode == .Dry_Run {
		return .Propose if f.base_revision_matches else .Definition_Conflict
	}
	if !f.change_set_present || !f.expected_present || !f.reason_present {return .Missing_Apply_Arguments}
	if !f.change_set_matches {return .Change_Set_Mismatch}
	if f.prior_settled {return .Replayed_Applied}
	if !f.base_revision_matches {return .Definition_Conflict}
	if !f.expected_matches {return .Digest_Mismatch}
	return .Apply_Commit
}
