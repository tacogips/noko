// Private Hako SQLite inbox of one host directory. It records the immutable
// request, its ordered dependencies and one receipt row. Every row transition
// is decided by instruction.step and written by a conditional update.
package instruction_store

import instruction ".."

SCHEMA_VERSION :: 1
FILE_NAME :: "inbox.db"

Error :: enum u8 {
	None,
	Missing,
	Busy,
	Full,
	Unsafe,
	Corrupt,
	Version,
	Conflict,
	Out_Of_Memory,
	Write_Failed,
	Indeterminate,
	Invalid,
}

// Test control for the real commit path. The default injects nothing. With die
// the process ends at the boundary without cleanup, as a crash would.
Cut :: enum u8 {
	None,
	Intake_Request, // after the request row, before the edges
	Intake_Edges, // before the intake commit
	Intake_Committed, // the acknowledgement is lost
	Claim_Committed,
	Start_Committed,
	Complete_Before, // the board delivery exists, the receipt is not written
	Complete_Committed,
}

Options :: struct {
	cut: Cut,
	die: bool,
}

// One stored request with its receipt. It owns no heap memory.
Record :: struct {
	drone:            instruction.ID,
	run_key:          instruction.Digest,
	binding:          instruction.Digest,
	task, generation: u64,
	attempt, epoch:   u64,
	row:              instruction.Row,
	evidence:         instruction.Digest,
	digest:           instruction.Digest,
	after:            [instruction.MAX_AFTER]instruction.ID,
	after_count:      int,
	topic_n:          int,
	topic_bytes:      [instruction.MAX_TOPIC]u8,
	text_n:           int,
	text_bytes:       [instruction.MAX_TEXT]u8,
}

record_text :: proc(r: ^Record) -> string {
	return string(r.text_bytes[:r.text_n])
}

record_topic :: proc(r: ^Record) -> string {
	return string(r.topic_bytes[:r.topic_n])
}
