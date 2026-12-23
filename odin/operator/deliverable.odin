package operator

// Registry entries of the local work deliverables. They are appended after the
// topic entry so no earlier ordinal moves. Membership conveys no authority.
// The parser, the planner and the stores still check the grant, the exact
// version, and the confirmed accepted parent on every call.

@(private)
DELIVERABLE_SYNTAX_TAIL :: " --store DIR --topic TOPIC --task N --revision R --generation G --attempt A --delivery HEX --accept HEX"

@(private)
DELIVERABLE_FENCE_FLAGS :: ` --task 3 --revision 5 --generation 1 --attempt 1 --delivery "$DELIVERY" --accept "$ACCEPT"`

@(private)
DELIVERABLE_OFFLINE :: "noko work handover-show --store DIR --topic TOPIC TASK; noko work deliverable-ACTION --help"

ENTRY_WORK_DELIVERABLE_RECORD :: Entry {
	op        = .Work_Deliverable_Record,
	id        = "noko.work.deliverable-record",
	group     = .Handover,
	label     = "record one typed local deliverable for an accepted delivery",
	syntax    = "noko work deliverable-record" + DELIVERABLE_SYNTAX_TAIL + " --profile local --target local --operation noko.work.deliverable-record --write --expected VERSION < FRAME",
	example   = `noko work deliverable-record --store "$DIR" --topic topic:demo` + DELIVERABLE_FENCE_FLAGS + ` --profile local --target local --operation noko.work.deliverable-record --write --expected 7 < frame.bin`,
	effect    = {.Reads_Store, .Writes_Store},
	effect_in = "reads one frame from standard input, then commits one immutable row below DIR/deliverables; the board is never edited and no task is closed",
	grant     = .Store_Write,
	condition = "private DIR; grant naming this exact operation and the current board VERSION; FRAME is a four byte big endian length, one typed JSON value, then the exact signed delivery bytes through EOF",
	offline   = DELIVERABLE_OFFLINE,
	limit     = "typed value at most 16384 bytes, payload 1-4096 bytes equal to the signed delivery, 4096 rows; the accepted parent must still be current; exact repeats return the first row; an unknown commit is reported as indeterminate",
	result    = .Report,
}

ENTRY_WORK_DELIVERABLE_LIST :: Entry {
	op        = .Work_Deliverable_List,
	id        = "noko.work.deliverable-list",
	group     = .Handover,
	label     = "list the deliverables of one confirmed accepted delivery",
	syntax    = "noko work deliverable-list" + DELIVERABLE_SYNTAX_TAIL + " [--after SEQ] [--limit N] [--json]",
	example   = `noko work deliverable-list --store "$DIR" --topic topic:demo` + DELIVERABLE_FENCE_FLAGS + ` --json`,
	effect    = {.Reads_Store},
	effect_in = "takes the work lock, reloads the board and reads the database; creates nothing; missing storage is an empty list",
	grant     = .None,
	condition = "private DIR; the fence must match the confirmed accepted parent",
	offline   = DELIVERABLE_OFFLINE,
	limit     = "at most 32 rows per page in ascending commit order; ids, kind, sequence, digest and length only, never labels, paths, payloads or signatures",
	result    = .Report,
}

ENTRY_WORK_DELIVERABLE_VERIFY :: Entry {
	op        = .Work_Deliverable_Verify,
	id        = "noko.work.deliverable-verify",
	group     = .Handover,
	label     = "verify one stored deliverable against its signed delivery",
	syntax    = "noko work deliverable-verify" + DELIVERABLE_SYNTAX_TAIL + " --id HEX [--export] [--json]",
	example   = `noko work deliverable-verify --store "$DIR" --topic topic:demo` + DELIVERABLE_FENCE_FLAGS + ` --id "$ID" --export`,
	effect    = {.Reads_Store},
	effect_in = "reopens the database, recomputes the ID, digest and length and compares every byte with the signed delivery; only an explicit --export writes the verified bytes to standard output",
	grant     = .None,
	condition = "private DIR; the fence must match the confirmed accepted parent; --export cannot be combined with --json",
	offline   = DELIVERABLE_OFFLINE,
	limit     = "one record per call; payload at most 4096 bytes; a short write fails and is never replayed",
	result    = .Report,
}
