// Pure typed domain for the R5 workboard and topic store. No filesystem,
// environment, clock, foreign import or host dependency lives in this package.
package workboard

import "core:mem"
import ta "../taskattempt"

// Distinct counters: a Comment_ID or Link_ID never converts to a Task_ID
// without an explicit cast. Zero is never a valid identifier.
Task_ID :: distinct u64
Comment_ID :: distinct u64
Link_ID :: distinct u64

mem_allocator :: mem.Allocator

MAX_ROWS :: 4096
MAX_TEXT :: 4096
MAX_LOCATIONS :: 20
MAX_DEPS :: 4096
MAX_IMAGE :: 64 * 1024 * 1024
MAX_TOPIC_SLUG :: 64
TOPIC_PREFIX :: "topic:"
LANE_COUNT :: 11

// Canonical topic identity: "topic:" followed by 1-64 lowercase ASCII
// letters, digits or hyphens. Stored inline so it never allocates.
Topic_ID :: struct {
	n:     u8,
	bytes: [len(TOPIC_PREFIX) + MAX_TOPIC_SLUG]u8,
}

Kind :: enum u8 {
	Topic,
	Folder,
	Project,
	Task,
}

// Declaration order is the canonical lane order.
Status :: enum u8 {
	Proposed,
	Backlog,
	Todo,
	In_Progress,
	Waiting_User,
	Pending_Review,
	Approved_For_Merge,
	Verifying_Integration,
	Blocked,
	Done,
	Cancelled,
}

Reason :: enum u8 {
	None,
	Stale_Version,
	Stale_Revision,
	Invalid_Topic,
	Invalid_Text,
	Invalid_Kind,
	Invalid_ID,
	Invalid_Status,
	Missing_Topic,
	No_Anchor,
	Missing_Task,
	Missing_Comment,
	Invalid_Parent,
	Cycle,
	Location_Cap,
	Not_Located,
	Illegal_Transition,
	Self_Link,
	Duplicate_Link,
	Link_Cycle,
	Scope_Mismatch,
	Already_Promoted,
	Table_Full,
	Overflow,
	Corrupt_Graph,
	Out_Of_Memory,
	// Storage reasons are produced only by odin/workboard/store.
	Invalid,
	IO,
	Corrupt,
	Unsupported,
	Busy,
	Unsafe_Path,
	Indeterminate,
	// Handover reasons are produced by handover_apply and the store.
	Stale_Generation,
	Stale_Attempt,
	Stale_History,
	Not_Authorized,
	Bad_Signature,
	Bad_Evidence,
	Foreign_Store,
	Managed_Task,
	// Delegation reasons.
	Stale_Lease,
	Lease_Expired,
	Not_Interrupted,
	Name_Busy,
	Stale_Policy,
	Inactive_Policy,
	Bad_Predecessor,
	Clock_Regressed,
	Conflict,
	// Dependency reasons. Appended so every earlier value keeps its ordinal.
	Unsatisfied_Dependency,
	Self_Dependency,
	Duplicate_Dependency,
	Dependency_Cycle,
	Not_Linked,
	Not_Dependent,
}

Location :: struct {
	parent:   Task_ID,
	position: u64,
	primary:  bool,
}

Task :: struct {
	id:           Task_ID,
	topic:        Topic_ID,
	kind:         Kind,
	status:       Status,
	revision:     u64,
	edit_version: u64,
	title:        string,
	count:        u8,
	locations:    [MAX_LOCATIONS]Location,
}

Comment :: struct {
	id:       Comment_ID,
	task:     Task_ID,
	reply:    Comment_ID,
	body:     string,
	promoted: Task_ID,
}

Link :: struct {
	id:   Link_ID,
	from: Task_ID,
	to:   Task_ID,
}

// A directed prerequisite: `task` needs `required` to be Done before it may
// be assigned, started or closed. It is independent of Link and Location.
Dependency :: struct {
	task:     Task_ID,
	required: Task_ID,
}

// A complete image. Tables are strictly ascending by identifier. The next_*
// counters are the next identifier to issue and only move forward.
State :: struct {
	allocator:    mem.Allocator,
	version:      u64,
	next_task:    u64,
	next_comment: u64,
	next_link:    u64,
	topics:       [dynamic]Topic_ID,
	tasks:        [dynamic]Task,
	comments:     [dynamic]Comment,
	links:        [dynamic]Link,
	externals:    [dynamic]External,
	deps:         [dynamic]Dependency, // strictly ascending by (task, required)
	handover:     Handover,
	// Local task attempts, at most one record per task.
	attempts:     [dynamic]ta.Record,
}

Register_Topic :: struct {
	topic: Topic_ID,
}
// parent zero places the new item under the topic anchor.
Create :: struct {
	topic:  Topic_ID,
	kind:   Kind,
	title:  string,
	parent: Task_ID,
}
Retitle :: struct {
	id:    Task_ID,
	title: string,
}
// parent zero removes the primary location.
Move :: struct {
	id:     Task_ID,
	parent: Task_ID,
}
Locate :: struct {
	id:     Task_ID,
	parent: Task_ID,
}
Unlocate :: struct {
	id:     Task_ID,
	parent: Task_ID,
}
Set_Status :: struct {
	id:                Task_ID,
	status:            Status,
	expected_revision: u64,
}
Add_Link :: struct {
	topic: Topic_ID,
	from:  Task_ID,
	to:    Task_ID,
}
Add_Comment :: struct {
	task:  Task_ID,
	body:  string,
	reply: Comment_ID,
}
Promote :: struct {
	topic:   Topic_ID,
	task:    Task_ID,
	comment: Comment_ID,
}

Remove_Link :: struct {
	topic: Topic_ID,
	from:  Task_ID,
	to:    Task_ID,
}
Add_Dependency :: struct {
	topic:    Topic_ID,
	task:     Task_ID,
	required: Task_ID,
}
Remove_Dependency :: struct {
	topic:    Topic_ID,
	task:     Task_ID,
	required: Task_ID,
}
// Blocked to Todo through the ordinary status decision, never for managed tasks.
Unblock :: struct {
	id:                Task_ID,
	expected_revision: u64,
}

Command :: union {
	Register_Topic,
	Create,
	Retitle,
	Move,
	Locate,
	Unlocate,
	Set_Status,
	Add_Link,
	Add_Comment,
	Promote,
	Add_External,
	Remove_Link,
	Add_Dependency,
	Remove_Dependency,
	Unblock,
}

// Outcome of one command. On any reason other than None the state is
// byte-for-byte unchanged. A successful no-op reports changed = false and
// leaves the version alone.
Result :: struct {
	reason:   Reason,
	changed:  bool,
	version:  u64,
	task:     Task_ID,
	comment:  Comment_ID,
	link:     Link_ID,
	revision: u64,
	edited:   [4]Task_ID,
	edited_n: u8,
	replayed: bool, // an exact repeat of a committed delegated request
}

Anomaly :: enum u8 {
	Missing_Parent,
	Foreign_Parent,
	Cycle,
	Dangling_Location,
	Depth_Bound,
}
Anomalies :: bit_set[Anomaly;u8]

Row :: struct {
	id:        Task_ID,
	topic:     Topic_ID,
	kind:      Kind,
	status:    Status,
	revision:  u64,
	depth:     int,
	position:  u64,
	anomalies: Anomalies,
	title:     string, // borrowed from the state
}

Topic_Lookup :: enum u8 {
	Missing_Topic,
	No_Anchor,
	Anchored,
}

status_names := [Status]string {
	.Proposed              = "proposed",
	.Backlog               = "backlog",
	.Todo                  = "todo",
	.In_Progress           = "in-progress",
	.Waiting_User          = "waiting-user",
	.Pending_Review        = "pending_review",
	.Approved_For_Merge    = "approved-for-merge",
	.Verifying_Integration = "verifying-integration",
	.Blocked               = "blocked",
	.Done                  = "done",
	.Cancelled             = "cancelled",
}

status_pascal := [Status]string {
	.Proposed              = "Proposed",
	.Backlog               = "Backlog",
	.Todo                  = "Todo",
	.In_Progress           = "InProgress",
	.Waiting_User          = "WaitingUser",
	.Pending_Review        = "PendingReview",
	.Approved_For_Merge    = "ApprovedForMerge",
	.Verifying_Integration = "VerifyingIntegration",
	.Blocked               = "Blocked",
	.Done                  = "Done",
	.Cancelled             = "Cancelled",
}

status_parse :: proc(text: string) -> (Status, bool) {
	for s in Status {
		if text == status_names[s] || text == status_pascal[s] {return s, true}
	}
	return .Proposed, false
}

// Two spaces per level.
indent_width :: proc(depth: int) -> int {
	return 2 * depth
}
