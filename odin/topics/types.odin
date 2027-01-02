// Pure typed topic authority for the one human-facing MainBot. A topic is a
// policy and timeline partition, never an actor, bot or provider account.
// This package has no filesystem, clock, environment, network or foreign
// dependency. It decides and records; it never executes anything.
package topics

import wb "../workboard"

Topic_ID :: wb.Topic_ID

// Distinct counters: none converts to another without an explicit cast.
MainBot_ID :: distinct u64
Request_ID :: distinct u64
Revision :: distinct u64
Order_Version :: distinct u64
Sequence :: distinct u64
Tick :: distinct u64

MAX_TOPICS :: 32
MAX_RECEIPTS :: 1024
MAX_TITLE :: 256
MAX_HISTORY :: 32
MAX_SNOOZE :: 86400
MAX_TICK :: Tick(1 << 63 - 1)
// Leaves room so receipts can never overflow an event sequence.
MAX_REVISION :: Revision(max(u64) - MAX_RECEIPTS)

// Compile-time seeded defects for negative controls. Empty in production.
MUTANT :: #config(TOPICS_MUTANT, "")

Lifecycle :: enum u8 {
	Active,
	Paused,
	Snoozed,
	Settled,
	Archived,
}

Reason :: enum u8 {
	None,
	Invalid, // malformed argument, zero identifier or request id
	Invalid_Topic, // not a canonical workboard.Topic_ID
	Invalid_Title, // over 256 bytes or fails workboard.text_valid
	Wrong_Bot, // instance already bound to another MainBot_ID
	Missing, // no such topic, or instance has no policy yet
	Duplicate, // create of a topic that already exists, or duplicate title
	Stale, // key revision differs from the topic's revision
	Stale_Order, // expected order version differs
	Scope_Mismatch, // key names another topic or bot than the target
	No_Op, // edit would change nothing
	Illegal_Transition, // lifecycle does not allow the edit
	Not_Active, // admission denied: topic is not Active
	Not_Due, // resume of a snooze before its deadline
	Bad_Deadline, // snooze duration outside 1..86400 or tick out of range
	Clock_Regressed, // clock sample before topic's last timed edit
	Conflict, // request id already bound to another topic or revision
	Limit, // topic table full
	Admission_Full, // receipt table full, fresh requests only
	Overflow, // revision or order counter at its cap
	Cursor_Future,
	Cursor_Expired,
	// Storage reasons are produced only by odin/topics/store.
	Busy,
	Unsafe,
	Unsupported,
	Corrupt,
	Out_Of_Memory,
	IO,
	Indeterminate,
	// Repository refusals are appended so earlier values keep their numbers.
	Not_Repository, // a sync mode on a topic without a repository
	Remote_Ref_Unsupported,
}

// Stored form of one topic. Titles are inline exact bytes.
Event_Kind :: enum u8 {
	Created,
	Renamed,
	Reordered,
	Pinned,
	Unpinned,
	Paused,
	Resumed,
	Snoozed,
	Settled,
	Archived,
	Admitted,
	Policy_Set, // argument is always zero
	Permission_Requested,
	Permission_Resolved,
}

Event :: struct {
	seq:      Sequence,
	kind:     Event_Kind,
	revision: Revision, // revision the topic had after the event
	arg:      u64, // reorder index, deadline, resume clock or request id
}

Topic :: struct {
	id:        Topic_ID,
	title_n:   u16,
	title:     [MAX_TITLE]u8,
	life:      Lifecycle,
	pinned:    bool,
	revision:  Revision,
	deadline:  Tick, // meaningful only while Snoozed
	last_tick: Tick, // last committed timed edit (snooze or snoozed resume)
	timed:     bool,
	next_seq:  Sequence, // sequence of the next event, from 1
	n_events:  u8,
	events:    [MAX_HISTORY]Event, // newest last
	policy:    Policy,
	repository: Repository,
}

Receipt :: struct {
	request:  Request_ID,
	topic:    Topic_ID,
	revision: Revision,
}

// Complete authority state. Large, so create it with state_new.
State :: struct {
	allocator: wb.mem_allocator,
	bot:       MainBot_ID, // zero until the first create binds it
	order:     Order_Version,
	n_topics:  u8,
	topics:    [MAX_TOPICS]Topic, // display order: pinned first
	n_receipts: u16,
	receipts:  [MAX_RECEIPTS]Receipt, // insertion order, never evicted
	n_permissions: u8,
	permissions: [MAX_PERMISSIONS]Permission,
}

// Public, allocation-free copy of one topic. Obtained from get/list and used
// as the exact key of later edits.
View :: struct {
	id:       Topic_ID,
	title_n:  u16,
	title:    [MAX_TITLE]u8,
	life:     Lifecycle,
	pinned:   bool,
	revision: Revision,
	deadline: Tick,
	index:    u8,
	policy:   Policy,
	repository: Repository,
}

view_title :: proc(v: ^View) -> string {
	return string(v.title[:v.title_n])
}

// Exact edit/admission key: the observed (bot, topic, revision).
Key :: struct {
	bot:      MainBot_ID,
	topic:    Topic_ID,
	revision: Revision,
}

Create :: struct {
	title:      string,
	policy:     Policy,
	repository: Repository_Request,
}
// Replace all delegation settings together. An omitted mode is retained.
Set_Policy :: struct {
	policy: Policy,
	sync:   Sync_Request,
}
Rename :: struct {
	title: string,
}
// Move the target to a zero-based final index within its pin group.
Reorder :: struct {
	index: u8,
}
Pin :: struct {}
Unpin :: struct {}
Pause :: struct {}
Resume :: struct {
	now: Tick,
}
Snooze :: struct {
	now, until: Tick,
}
Settle :: struct {}
Archive :: struct {}

Op :: union {
	Create,
	Rename,
	Reorder,
	Pin,
	Unpin,
	Pause,
	Resume,
	Snooze,
	Settle,
	Archive,
	Set_Policy,
}

Command :: struct {
	bot:    MainBot_ID, // create binds it; later commands must match
	target: Topic_ID,
	key:    Key, // revision 0 for create; otherwise the observed revision
	order:  Order_Version, // used by create, reorder, pin
	op:     Op,
}

Result :: struct {
	reason:  Reason,
	view:    View, // the topic after success, or as found on denial
	order:   Order_Version,
}

Admit_Result :: struct {
	reason: Reason,
	fresh:  bool, // true only for the one call that recorded the receipt
	life:   Lifecycle, // lifecycle seen on denial
	revision: Revision,
}

Receipt_State :: enum u8 {
	Absent,
	Current,
	Revoked,
	Conflict, // request id recorded for a different binding
}

Page :: struct {
	reason: Reason,
	events: [MAX_HISTORY]Event,
	permissions: [MAX_HISTORY]Permission_Detail,
	n:      u8,
	cursor: Sequence, // last delivered sequence; unchanged when empty
	oldest: Sequence, // oldest retained sequence, for restart
	latest: Sequence,
}
