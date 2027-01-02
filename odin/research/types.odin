// Pure typed research decisions. No file, environment, clock, SQL, process or
// provider dependency lives in this package.
package research

import wb "../workboard"

Topic_ID :: wb.Topic_ID

MAX_TURN_BYTES :: 65536
MAX_SOURCE_BYTES :: 32768
MAX_HITS :: 20
REF_BYTES :: 36
GENERAL_TOPIC :: "topic:general"

// One question uses at most MAX_ROUNDS answer turns and MAX_DRONES drones. A
// drone answer is cut to MAX_DRONE_BYTES. MAX_BATCH is User, one DroneRef per
// drone and Bot.
MAX_ROUNDS :: 3
MAX_DRONES :: 2
MAX_DRONE_BYTES :: 32768
MAX_BATCH :: 2 + MAX_DRONES

// Compile-time seeded defects for negative controls. Empty in production.
MUTANT :: #config(RESEARCH_MUTANT, "")

Status :: enum u8 {
	Open,
	Closed,
}

Role :: enum u8 {
	User,
	Bot,
	DroneRef,
}

// Canonical lower case hyphenated UUID text.
Thread_Ref :: struct {
	bytes: [REF_BYTES]u8,
}

// The metadata an admission decision reads.
Thread_Facts :: struct {
	owner:     u64,
	topic:     Topic_ID,
	status:    Status,
	failed:    bool,
	archived:  bool,
	conflict:  bool, // a close or promote intent is pending
	revision:  u64,
	last_seq:  i64, // -1 for a thread with no turn
	bytes:     u64, // size of the stored transcript
}

Admission :: struct {
	owner:    u64,
	topic:    Topic_ID,
	revision: u64,
	width:    u64, // turns appended by this batch, 1 to MAX_BATCH
	added:    u64, // transcript bytes this batch adds
}

Admit_Result :: enum u8 {
	Admitted,
	Foreign, // behaves as not found
	Not_Writable, // closed, failed, archived, pending or another topic
	Stale,
	Overflow,
}
