package operator

// Registry entries of the signed task handover actions. They sit apart from
// the main table so that the shared fields exist once. Membership conveys no
// authority: the parser, the planner and the store still check every grant,
// the exact version, the signer and each fence.

@(private)
HANDOVER_SYNTAX_TAIL :: " EDIT --request HEX --signature HEX"

@(private)
HANDOVER_EDIT_AUTH :: "private DIR; EDIT grant naming this exact operation and the current store VERSION; HEX is lowercase hex, --request the canonical signed request, --signature its 64 byte detached Ed25519 signature made offline by the key the action requires"

@(private)
HANDOVER_EDIT_EFFECT :: "one atomic signed edit of board.img in DIR; history is append only and payload bytes stay in the store"

@(private)
HANDOVER_EDIT_OFFLINE :: "noko work handover-show --store DIR --topic TOPIC TASK; noko work ACTION --help"

@(private)
HANDOVER_EDIT_FLAGS :: ` --profile local --target local --operation noko.work.`

@(private)
HANDOVER_EDIT_TAIL :: ` --write --expected 3 --request "$REQUEST" --signature "$SIGNATURE"`

ENTRY_WORK_ASSIGN :: Entry {
	op        = .Work_Assign,
	id        = "noko.work.assign",
	group     = .Handover,
	label     = "enroll the owner and assign a worker and reviewer",
	syntax    = "noko work assign" + HANDOVER_SYNTAX_TAIL,
	example   = `noko work assign --store "$DIR" --topic topic:demo` + HANDOVER_EDIT_FLAGS + "assign" + HANDOVER_EDIT_TAIL,
	effect    = {.Reads_Store, .Writes_Store},
	effect_in = HANDOVER_EDIT_EFFECT,
	grant     = .Store_Write,
	condition = HANDOVER_EDIT_AUTH,
	offline   = HANDOVER_EDIT_OFFLINE,
	limit     = "unmanaged Todo task; the first owner binds the store once; owner, worker and reviewer keys differ; result In_Progress",
	result    = .Report,
}

ENTRY_WORK_DELIVER :: Entry {
	op        = .Work_Deliver,
	id        = "noko.work.deliver",
	group     = .Handover,
	label     = "seal one delivery for review",
	syntax    = "noko work deliver" + HANDOVER_SYNTAX_TAIL,
	example   = `noko work deliver --store "$DIR" --topic topic:demo` + HANDOVER_EDIT_FLAGS + "deliver" + HANDOVER_EDIT_TAIL,
	effect    = {.Reads_Store, .Writes_Store},
	effect_in = HANDOVER_EDIT_EFFECT,
	grant     = .Store_Write,
	condition = HANDOVER_EDIT_AUTH,
	offline   = HANDOVER_EDIT_OFFLINE,
	limit     = "current worker signs; In_Progress with no delivery; payload 1-4096 bytes; result Pending_Review",
	result    = .Report,
}

ENTRY_WORK_REJECT :: Entry {
	op        = .Work_Reject,
	id        = "noko.work.reject",
	group     = .Handover,
	label     = "return a delivery to its worker with a finding",
	syntax    = "noko work reject" + HANDOVER_SYNTAX_TAIL,
	example   = `noko work reject --store "$DIR" --topic topic:demo` + HANDOVER_EDIT_FLAGS + "reject" + HANDOVER_EDIT_TAIL,
	effect    = {.Reads_Store, .Writes_Store},
	effect_in = HANDOVER_EDIT_EFFECT,
	grant     = .Store_Write,
	condition = HANDOVER_EDIT_AUTH,
	offline   = HANDOVER_EDIT_OFFLINE,
	limit     = "current reviewer signs the exact delivery; finding 1-4096 bytes; result Todo for the same worker",
	result    = .Report,
}

ENTRY_WORK_RETRY :: Entry {
	op        = .Work_Retry,
	id        = "noko.work.retry",
	group     = .Handover,
	label     = "restart rejected work with a fresh attempt",
	syntax    = "noko work retry" + HANDOVER_SYNTAX_TAIL,
	example   = `noko work retry --store "$DIR" --topic topic:demo` + HANDOVER_EDIT_FLAGS + "retry" + HANDOVER_EDIT_TAIL,
	effect    = {.Reads_Store, .Writes_Store},
	effect_in = HANDOVER_EDIT_EFFECT,
	grant     = .Store_Write,
	condition = HANDOVER_EDIT_AUTH,
	offline   = HANDOVER_EDIT_OFFLINE,
	limit     = "responsible worker signs the rejected attempt and finding sequence; result In_Progress",
	result    = .Report,
}

ENTRY_WORK_SUPERSEDE :: Entry {
	op        = .Work_Supersede,
	id        = "noko.work.supersede",
	group     = .Handover,
	label     = "replace the current attempt with a new assignment",
	syntax    = "noko work supersede" + HANDOVER_SYNTAX_TAIL,
	example   = `noko work supersede --store "$DIR" --topic topic:demo` + HANDOVER_EDIT_FLAGS + "supersede" + HANDOVER_EDIT_TAIL,
	effect    = {.Reads_Store, .Writes_Store},
	effect_in = HANDOVER_EDIT_EFFECT,
	grant     = .Store_Write,
	condition = HANDOVER_EDIT_AUTH,
	offline   = HANDOVER_EDIT_OFFLINE,
	limit     = "recorded owner signs; active, pending or returned work; new worker and reviewer; old delivery and review are fenced",
	result    = .Report,
}

ENTRY_WORK_ACCEPT :: Entry {
	op        = .Work_Accept,
	id        = "noko.work.accept",
	group     = .Handover,
	label     = "accept a verified delivery and close the task",
	syntax    = "noko work accept" + HANDOVER_SYNTAX_TAIL,
	example   = `noko work accept --store "$DIR" --topic topic:demo` + HANDOVER_EDIT_FLAGS + "accept" + HANDOVER_EDIT_TAIL,
	effect    = {.Reads_Store, .Writes_Store},
	effect_in = HANDOVER_EDIT_EFFECT,
	grant     = .Store_Write,
	condition = HANDOVER_EDIT_AUTH,
	offline   = HANDOVER_EDIT_OFFLINE,
	limit     = "current reviewer signs the exact verified delivery once; closes local work only; result Done",
	result    = .Report,
}

ENTRY_WORK_REOPEN :: Entry {
	op        = .Work_Reopen,
	id        = "noko.work.reopen",
	group     = .Handover,
	label     = "reopen closed work with a new assignment",
	syntax    = "noko work reopen" + HANDOVER_SYNTAX_TAIL,
	example   = `noko work reopen --store "$DIR" --topic topic:demo` + HANDOVER_EDIT_FLAGS + "reopen" + HANDOVER_EDIT_TAIL,
	effect    = {.Reads_Store, .Writes_Store},
	effect_in = HANDOVER_EDIT_EFFECT,
	grant     = .Store_Write,
	condition = HANDOVER_EDIT_AUTH,
	offline   = HANDOVER_EDIT_OFFLINE,
	limit     = "recorded owner signs the accepted head; closed history is kept; new worker and reviewer; result In_Progress",
	result    = .Report,
}

ENTRY_WORK_HANDOVER_SHOW :: Entry {
	op        = .Work_Handover_Show,
	id        = "noko.work.handover-show",
	group     = .Handover,
	label     = "show signing inputs and signed history of one task",
	syntax    = "noko work handover-show READ TASK",
	example   = `noko work handover-show --store "$DIR" --topic topic:demo 3`,
	effect    = {.Reads_Store},
	effect_in = "reads board.img; never creates, locks or repairs; offers a fresh nonce for an unbound store without writing",
	grant     = .None,
	condition = WORK_READ_AUTH,
	offline   = "itself; noko work handover-show --help",
	limit     = "one task; at most 4096 history rows; findings shown, payload bytes never",
	result    = .Report,
}
