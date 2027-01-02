package main

// Wire types from the three reviewed Quint modules. Expected outputs are
// checked for shape and width here and for value by each native consumer.
JUDGMENT := [?]Field{
	{"gate", .Text, nil},
	{"execution", .Text, nil},
	{"stepId", .Text, nil},
	{"verdict", .Text, nil},
	{"finding", .Text, nil},
}

HISTORY_INPUT := [?]Field{
	{"op", .Text, nil},
	{"fixture", .Text, nil},
	{"kind", .Text, nil},
	{"edge", .Text, nil},
	{"row", .Record, JUDGMENT[:]},
}

HISTORY_OUTPUT := [?]Field{
	{"rows", .Record_List, JUDGMENT[:]},
	{"visitsG", .Unsigned, nil},
	{"visitsH", .Unsigned, nil},
	{"roundsG", .Unsigned, nil},
	{"roundsH", .Unsigned, nil},
	{"violations", .Text_List, nil},
	{"missing", .Text_List, nil},
	{"clear", .Boolean, nil},
	{"stop", .Boolean, nil},
	{"state", .Text, nil},
	{"refusal", .Text, nil},
}

SNAPSHOT := [?]Field{
	{"phase", .Text, nil},
	{"version", .Natural, nil},
	{"fence", .Natural, nil},
	{"output", .Record, HISTORY_OUTPUT[:]},
}

HISTORY_ROW := [?]Field{
	{"baseline", .Record, SNAPSHOT[:]},
	{"durable", .Record, SNAPSHOT[:]},
	{"fixture", .Text, nil},
	{"input", .Record, HISTORY_INPUT[:]},
	{"phase", .Text, nil},
	{"result", .Record, HISTORY_OUTPUT[:]},
	{"rows", .Record_List, JUDGMENT[:]},
}

INTERRUPT_INPUT := [?]Field{
	{"op", .Text, nil},
	{"mode", .Text, nil},
	{"actionName", .Text, nil},
	{"binding", .Text, nil},
	{"cut", .Text, nil},
	{"escalation", .Boolean, nil},
	{"localBackend", .Boolean, nil},
	{"actor", .Natural, nil},
	{"wall", .Natural, nil},
	{"tick", .Natural, nil},
	{"stored", .Natural, nil},
}

PIN := [?]Field{
	{"cause", .Text, nil},
	{"ordinal", .Natural, nil},
	{"wall", .Natural, nil},
	{"idle", .Natural, nil},
	{"at", .Natural, nil},
}

OUTCOME := [?]Field{
	{"status", .Text, nil},
	{"state", .Text, nil},
	{"failure", .Text, nil},
	{"exitCode", .Natural, nil},
	{"stops", .Natural, nil},
}

INTERRUPT_STATE := [?]Field{
	{"mode", .Text, nil},
	{"actionName", .Text, nil},
	{"stage", .Text, nil},
	{"escalation", .Boolean, nil},
	{"localBackend", .Boolean, nil},
	{"pending", .Boolean, nil},
	{"cancelled", .Boolean, nil},
	{"lost", .Boolean, nil},
	{"polled", .Boolean, nil},
	{"wallSound", .Boolean, nil},
	{"tickSound", .Boolean, nil},
	{"known", .Boolean, nil},
	{"warning", .Boolean, nil},
	{"stopped", .Boolean, nil},
	{"ownerLoss", .Boolean, nil},
	{"owner", .Natural, nil},
	{"attempts", .Natural, nil},
	{"entries", .Natural, nil},
	{"version", .Natural, nil},
	{"fence", .Natural, nil},
	{"ordinal", .Natural, nil},
	{"expiry", .Natural, nil},
	{"wall", .Natural, nil},
	{"tick", .Natural, nil},
	{"anchorWall", .Natural, nil},
	{"anchorTick", .Natural, nil},
	{"pollWall", .Natural, nil},
	{"pollTick", .Natural, nil},
	{"elapsed", .Natural, nil},
	{"idle", .Natural, nil},
	{"accepted", .Natural, nil},
	{"publications", .Natural, nil},
	{"pin", .Record, PIN[:]},
	{"outcome", .Record, OUTCOME[:]},
}

INTERRUPT_REPLY := [?]Field{
	{"disposition", .Text, nil},
	{"refusal", .Text, nil},
}

INTERRUPT_ROW := [?]Field{
	{"input", .Record, INTERRUPT_INPUT[:]},
	{"reply", .Record, INTERRUPT_REPLY[:]},
	{"state", .Record, INTERRUPT_STATE[:]},
}

AUTHORITY_INPUT := [?]Field{
	{"op", .Text, nil},
	{"mode", .Text, nil},
	{"binding", .Text, nil},
	{"cut", .Text, nil},
	{"stepName", .Text, nil},
	{"actor", .Natural, nil},
	{"wall", .Natural, nil},
	{"finalWall", .Natural, nil},
	{"ttl", .Natural, nil},
	{"approvalEnd", .Natural, nil},
	{"ordinal", .Natural, nil},
	{"prefixVisits", .Natural, nil},
	{"suffixVisits", .Natural, nil},
	{"planLength", .Natural, nil},
	{"elapsed", .Signed, nil},
	{"signature", .Boolean, nil},
	{"approved", .Boolean, nil},
	{"compose", .Boolean, nil},
}

PROPOSAL := [?]Field{
	{"store", .Natural, nil},
	{"host", .Natural, nil},
	{"sourceId", .Natural, nil},
	{"answer", .Natural, nil},
	{"manifest", .Natural, nil},
	{"destination", .Natural, nil},
	{"issuer", .Natural, nil},
	{"instance", .Natural, nil},
	{"ticket", .Natural, nil},
	{"slot", .Natural, nil},
	{"generation", .Natural, nil},
	{"commitment", .Natural, nil},
	{"nonce", .Natural, nil},
	{"lease", .Natural, nil},
	{"prefixVisits", .Natural, nil},
	{"suffixVisits", .Natural, nil},
	{"suffix", .Text_List, nil},
}

SLOT := [?]Field{
	{"approval", .Boolean, nil},
	{"token", .Boolean, nil},
	{"frozen", .Record, PROPOSAL[:]},
	{"expiresAt", .Natural, nil},
	{"leaseTtl", .Natural, nil},
}

AUTHORITY_DB := [?]Field{
	{"phase", .Text, nil},
	{"registration", .Text, nil},
	{"durableStatus", .Text, nil},
	{"version", .Natural, nil},
	{"fence", .Natural, nil},
	{"generation", .Natural, nil},
	{"winner", .Natural, nil},
	{"cursor", .Natural, nil},
	{"receipt", .Natural, nil},
	{"reports", .Natural, nil},
	{"humanResult", .Natural, nil},
	{"release", .Boolean, nil},
	{"reservation", .Boolean, nil},
	{"sourceSpent", .Boolean, nil},
	{"nonceSpent", .Boolean, nil},
	{"claim", .Boolean, nil},
	{"accepted", .Text_List, nil},
}

AUTHORITY_HOST := [?]Field{
	{"mode", .Text, nil},
	{"closed", .Boolean, nil},
	{"uncertain", .Boolean, nil},
	{"expired", .Boolean, nil},
	{"signed", .Boolean, nil},
	{"queuedPending", .Boolean, nil},
	{"validPending", .Boolean, nil},
	{"humanAuthority", .Boolean, nil},
	{"usedHuman", .Boolean, nil},
	{"a", .Record, SLOT[:]},
	{"b", .Record, SLOT[:]},
	{"entries", .Natural, nil},
	{"sinks", .Natural, nil},
	{"effect", .Natural, nil},
	{"restored", .Natural, nil},
}

AUTHORITY_REPLY := [?]Field{
	{"disposition", .Text, nil},
	{"refusal", .Text, nil},
	{"decision", .Text, nil},
	{"exitCode", .Natural, nil},
	{"consumed", .Boolean, nil},
}

AUTHORITY_ROW := [?]Field{
	{"db", .Record, AUTHORITY_DB[:]},
	{"host", .Record, AUTHORITY_HOST[:]},
	{"input", .Record, AUTHORITY_INPUT[:]},
	{"reply", .Record, AUTHORITY_REPLY[:]},
}

model_fields :: proc(model: Model) -> []Field {
	switch model {
	case .History: return HISTORY_ROW[:]
	case .Interrupt: return INTERRUPT_ROW[:]
	case .Authority: return AUTHORITY_ROW[:]
	}
	return nil
}
