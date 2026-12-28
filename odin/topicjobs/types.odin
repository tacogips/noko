// Pure topic job transitions. Routine and payload strings borrow the image
// arena supplied by the adapter and must survive until publication completes.
package topicjobs

import "../routine"
import sf "../schedulefire"
import tp "../topics"

Kind :: enum u8 { Invalid, Upkeep, Look_Around }
Action :: enum u8 { Invalid, History, Suggestions, Bind, Rebind, Revoke, Run, Feedback, Accept, Dismiss, Fire }
Rating :: enum u8 { Invalid, Helpful, Too_Frequent }
Failure :: enum u8 { Internal, None, Usage, Denied, Missing, Conflict, Busy, Unsafe, Corrupt, Exhausted, IO, Unknown }
Stage :: enum u8 { Invalid, Due, Queued, Skipped, Claimed, Dispatched, Finished }
Outcome :: enum u8 { None, Succeeded, Failed, Cancelled, Collapsed, Overlap, Stale, Refused }
Choice :: enum u8 { Pending, Accepted, Dismissed }

MAX_BINDINGS :: 64
MAX_OCCURRENCES :: 2048
MAX_RECORDS :: 8192
MAX_FEEDBACK :: 1024
MAX_SUGGESTIONS :: 1024
MANUAL_CAP :: 16

Subject :: struct {
	device, inode: u64,
	bot: tp.MainBot_ID,
	topic: tp.Topic_ID,
	kind: Kind,
}

Authority :: struct {
	subject: Subject,
	policy: tp.Revision,
	generation: u64,
	// The adapter must supply this from a live owner check.
	active: bool,
}

Memory_Pin :: struct {
	revision, version: u64,
	digest: [32]u8,
}

Pins :: struct {
	policy: tp.Revision,
	generation: u64,
	schedule: i64,
	link: routine.Link,
	memory: Memory_Pin,
	input_digest, instance: [32]u8,
}

Provision :: struct {
	request: Request,
	policy: tp.Revision,
	grant: [32]u8,
}

Grant_Change :: struct {
	request: Request,
	policy: tp.Revision,
	prior: u64,
}

Binding :: struct {
	subject: Subject,
	policy: tp.Revision,
	generation: u64,
	revoked: bool,
	record: routine.Record,
	watermark: i64,
	grant: [32]u8,
	clock: sf.State,
	fire_device, fire_inode: u64,
	prefer_manual: bool,
	provision: Provision,
	change: Grant_Change,
}

Request :: struct {
	action: Action,
	id: u64,
	base: i64,
	target: u64,
	rating: Rating,
	digest: [32]u8,
}

Occurrence :: struct {
	subject: Subject,
	id: u64,
	pins: Pins,
	manual: Request,
	second, fired_at: i64,
	payload, inputs: string,
	stage: Stage,
	outcome: Outcome,
	attempt, run_number: u64,
	event_receipt: string,
	offer_started: bool,
}

Entry :: struct {
	sequence, occurrence: u64,
	subject: Subject,
	stage: Stage,
	outcome: Outcome,
	attempt, run_number: u64,
	event_receipt: string,
}

Feedback :: struct {
	id: u64,
	subject: Subject,
	command: Request,
	policy: tp.Revision,
	generation, suggestion: u64,
}

Suggestion :: struct {
	id, feedback, occurrence: u64,
	subject: Subject,
	base: i64,
	policy: tp.Revision,
	generation: u64,
	workflow: string,
	link: routine.Link,
	before: routine.Policy,
	before_cap: u32,
	digest: [32]u8,
	choice: Choice,
	decision: Request,
	receipt: u64,
}

Image :: struct {
	// Fixed capacities make exhaustion an explicit refusal and allow all
	// multi-row writes to reserve space before changing any observable state.
	bindings: [MAX_BINDINGS]Binding,
	occurrences: [MAX_OCCURRENCES]Occurrence,
	entries: [MAX_RECORDS]Entry,
	feedback: [MAX_FEEDBACK]Feedback,
	suggestions: [MAX_SUGGESTIONS]Suggestion,
	binding_count, occurrence_count, entry_count, feedback_count, suggestion_count: int,
	last_id: u64,
}

Result :: struct {
	failure: Failure,
	id: u64,
	changed: bool,
}
