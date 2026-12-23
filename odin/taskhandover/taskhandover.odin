// Pure decisions of local task handover packets
// (docs/migration/noko-task-handover-packets.md). No host, storage or transport
// import. Every effect belongs to the caller.
package taskhandover

// Verification-only defect switch. Production builds leave it empty.
TASKHANDOVER_MUTANT :: #config(TASKHANDOVER_MUTANT, "")

QUESTION_BYTES :: 224
MAX_GENERATIONS :: 16
MAX_TASKS :: 64
MAX_TRAITS :: 8
MAX_TRAIT_BYTES :: 32
MAX_TOPIC_BYTES :: 128
ID_BYTES :: 34 // two byte prefix and 32 hex characters

PRESENCE_TRAIT :: "screen"

Phase :: enum u8 {
	Absent,
	Bound,
	Requested,
	Sealed,
}

Decision :: enum u8 {
	Conflict,
	Apply,
	Replay,
	Absent,
}

// The durable identity of one task attempt. Every member must still be equal
// before a request or a seal.
Fence :: struct {
	root_device, root_inode, run_id, generation: u64,
	park_revision, head_revision:                u64,
	binding, head_chain:                         [32]u8,
	question:                                    [QUESTION_BYTES]u8,
}

// What the confirmed run shows now.
Live :: struct {
	fence:                                                  Fence,
	pending, sole_reserved, terminal, stopped, in_budget: bool,
}

Row :: struct {
	phase:   Phase,
	current: bool,
	fence:   Fence,
}

live_ok :: proc(l: Live) -> bool {
	return l.pending && l.sole_reserved && !l.terminal && !l.stopped && l.in_budget
}

fence_matches :: proc(stored, observed: Fence) -> bool {
	want, got := stored, observed
	when TASKHANDOVER_MUTANT == "scope" {
		got.root_device, got.root_inode = want.root_device, want.root_inode
	}
	when TASKHANDOVER_MUTANT == "receipt" {
		got.head_revision, got.head_chain = want.head_revision, want.head_chain
	}
	when TASKHANDOVER_MUTANT == "attempt" {
		got.question = want.question
	}
	return want == got
}

decide_request :: proc(row: Row, live: Live) -> Decision {
	if row.phase == .Absent {return .Absent}
	if !row.current || !fence_matches(row.fence, live.fence) || !live_ok(live) {return .Conflict}
	switch row.phase {
	case .Bound:
		return .Apply
	case .Requested:
		return .Replay
	case .Sealed, .Absent:
	}
	return .Conflict
}

// An exact retry of a completed seal replays the same packet. It needs no live
// pause because the caller revalidates the stored packet.
decide_seal :: proc(row: Row, live: Live, request_matches: bool) -> Decision {
	if row.phase == .Absent {return .Absent}
	if !row.current || !request_matches {return .Conflict}
	if row.phase == .Sealed {
		when TASKHANDOVER_MUTANT == "consume" {
			return .Apply
		} else {
			return .Replay
		}
	}
	if row.phase != .Requested || !fence_matches(row.fence, live.fence) || !live_ok(live) {return .Conflict}
	return .Apply
}

Bind :: struct {
	has_current, same_attempt, current_terminal, run_used, live: bool,
	current_generation, expected:                                u64,
	visible_tasks:                                               int,
}

// expected is the current task generation, zero for a first bind.
decide_bind :: proc(b: Bind) -> Decision {
	if !b.has_current {
		if b.run_used || b.expected != 0 || !b.live || b.visible_tasks >= MAX_TASKS {return .Conflict}
		return .Apply
	}
	if b.same_attempt && b.expected + 1 == b.current_generation {return .Replay}
	if b.run_used || !b.current_terminal || b.expected != b.current_generation ||
	   b.current_generation >= MAX_GENERATIONS || !b.live {
		return .Conflict
	}
	return .Apply
}

// Byte order over (createdAt, id).
newer :: proc(at_a, id_a, at_b, id_b: string) -> bool {
	if at_a != at_b {return at_a > at_b}
	when TASKHANDOVER_MUTANT == "tie" {
		return id_a < id_b
	} else {
		return id_a > id_b
	}
}

// Only a confirmed answer record ends the need. A submitted answer or an
// unconfirmed tail proves nothing.
needs_answer :: proc(presence, confirmed, submitted: bool) -> bool {
	when TASKHANDOVER_MUTANT == "unconfirmed" {
		return !presence && !confirmed && !submitted
	} else {
		_ = submitted
		return !presence && !confirmed
	}
}

// An absent filter imposes nothing. A supplied filter must hold every required
// trait, so an empty filter matches only empty requirements.
traits_match :: proc(supplied: bool, traits: []string, presence: bool) -> bool {
	if !supplied || !presence {return true}
	for t in traits {
		if t == PRESENCE_TRAIT {return true}
	}
	return false
}

// One sealed packet.
Candidate :: struct {
	task_id, handover_id, created_at:             string,
	current, terminal, presence, needs_answer: bool,
}

// Writes the indexes of the awaiting packets in ascending (createdAt, id) order.
// The latest packet of a task is chosen before any filter, so an older match is
// never revived. out must hold at least len(rows) entries.
select_awaiting :: proc(rows: []Candidate, supplied: bool, traits: []string, out: []int) -> int {
	if len(out) < len(rows) {return 0}
	n := 0
	for row, i in rows {
		latest := true
		for other, j in rows {
			if i != j && other.task_id == row.task_id && newer(other.created_at, other.handover_id, row.created_at, row.handover_id) {
				latest = false
				break
			}
		}
		if !latest || !row.current || row.terminal || !traits_match(supplied, traits, row.presence) {continue}
		at := n
		for at > 0 && newer(rows[out[at - 1]].created_at, rows[out[at - 1]].handover_id, row.created_at, row.handover_id) {
			out[at] = out[at - 1]
			at -= 1
		}
		out[at] = i
		n += 1
	}
	return n
}

Profile :: enum u8 {
	None,
	Request,
	Packet,
	Awaiting,
	Answer,
}

// The one root each launch profile admits.
admit :: proc(profile: Profile, identity, mutation: bool, field: string) -> bool {
	if !identity {return false}
	when TASKHANDOVER_MUTANT == "grant" {
		return profile != .None
	}
	switch profile {
	case .Request:
		return mutation && field == "requestTaskHandover"
	case .Packet:
		return !mutation && field == "taskHandover"
	case .Awaiting:
		return !mutation && field == "tasksAwaitingHandover"
	case .Answer:
		return mutation && field == "answerTask"
	case .None:
	}
	return false
}

@(private)
lower_or_digit :: proc(c: u8) -> bool {
	return c >= 'a' && c <= 'z' || c >= '0' && c <= '9'
}

@(private)
hex_text :: proc(s: string) -> bool {
	for i in 0 ..< len(s) {
		c := s[i]
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {return false}
	}
	return true
}

// t-[a-z0-9]{1,32}
task_id_ok :: proc(s: string) -> bool {
	if len(s) < 3 || len(s) > 34 || s[:2] != "t-" {return false}
	for i in 2 ..< len(s) {
		if !lower_or_digit(s[i]) {return false}
	}
	return true
}

topic_ok :: proc(s: string) -> bool {
	if len(s) <= 6 || len(s) > MAX_TOPIC_BYTES || s[:6] != "topic:" {return false}
	for i in 6 ..< len(s) {
		if !lower_or_digit(s[i]) && s[i] != '-' {return false}
	}
	return true
}

trait_ok :: proc(s: string) -> bool {
	if len(s) < 1 || len(s) > MAX_TRAIT_BYTES {return false}
	for i in 0 ..< len(s) {
		if s[i] < 'a' || s[i] > 'z' {return false}
	}
	return true
}

question_id_ok :: proc(s: string) -> bool {
	return len(s) == QUESTION_BYTES && hex_text(s)
}

request_id_ok :: proc(s: string) -> bool {
	return len(s) == ID_BYTES && s[:2] == "x-" && hex_text(s[2:])
}

handover_id_ok :: proc(s: string) -> bool {
	return len(s) == ID_BYTES && s[:2] == "h-" && hex_text(s[2:])
}
