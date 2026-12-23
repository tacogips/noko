package catalog

// Snapshot identifies a revision within one authority and workflow. ID bytes
// are borrowed for the duration of a decision.
Snapshot :: struct {
 authority: [16]u8,
 id: string,
 sequence: i64,
}

Head :: struct {
 key: Snapshot,
 ordinal: i64,
 live: bool,
 user_owned: bool,
 claimed: bool,
 // Zero means active, so every legacy and imported head starts active.
 inactive: bool,
}

Intent :: enum { Import, Update, Restore, Delete, Consolidate }
Decision_Error :: enum { None, Reserved, Missing, Conflict, Pinned, Invalid_Target, Full }
Facts :: struct {
 exists: bool,
 ordinal: i64,
 exclusive_fence: bool,
 target_content_exists: bool,
}
Decision :: struct {
 error: Decision_Error,
 next: Head,
}

// decide performs the reviewed head transition only. The owner must verify
// target membership, acquire the fence and compile content before publication.
decide :: proc(head: Head, intent: Intent, expected: Snapshot, facts: Facts) -> Decision {
 if intent == .Import {
  if facts.exists { return {.Reserved, {}} }
  if facts.ordinal <= 0 || facts.ordinal > 4096 { return {.Full, {}} }
  key := expected
  key.sequence = 1
  return {.None, {key = key, ordinal = facts.ordinal, live = true, user_owned = true}}
 }
 // Consolidation has its own rule in decide_consolidation.
 if intent == .Consolidate { return {.Reserved, {}} }
 if !facts.exists { return {.Missing, {}} }
 if !head.user_owned || head.claimed { return {.Reserved, {}} }
 if head.key != expected { return {.Conflict, {}} }
 if (intent == .Update || intent == .Delete) && !head.live { return {.Missing, {}} }
 if intent == .Delete && !facts.exclusive_fence { return {.Pinned, {}} }
 if intent == .Restore && !facts.target_content_exists { return {.Invalid_Target, {}} }
 if head.key.sequence <= 0 || head.key.sequence == max(i64) { return {.Full, {}} }
 next := head
 next.key.sequence += 1
 next.live = intent != .Delete
 return {.None, next}
}
