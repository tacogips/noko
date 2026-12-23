package catalog

// Pure consolidation rule. It reads caller-provided facts and returns the heads
// to publish. It performs no storage, transport or allocation.
CONSOLIDATE_MIN_SOURCES :: 2
CONSOLIDATE_MAX_SOURCES :: 7

Consolidation_Refusal :: enum { None, Denied, Bad_Count, Invalid_Id, Duplicate, Overlap, Reserved, Full, Missing, Conflict }

// One selected source. expected is the origin witness named by the caller.
Consolidation_Source_State :: struct {
 expected: Snapshot,
 head: Head,
 exists: bool,
}

Consolidation_Check :: struct {
 authority: [16]u8,
 granted: bool,
 replacement_id: string,
 replacement_exists: bool,
 // Next free ordinal, retained history rows and retained identities.
 ordinal, history, identities: i64,
 sources: []Consolidation_Source_State,
}

// IDs borrow the check. retired keeps the submitted order.
Consolidation_Decision :: struct {
 refusal: Consolidation_Refusal,
 count: int,
 replacement: Head,
 retired: [CONSOLIDATE_MAX_SOURCES]Head,
}

decide_consolidation :: proc(check: Consolidation_Check) -> Consolidation_Decision {
 if !check.granted { return {refusal = .Denied} }
 count := len(check.sources)
 if count < CONSOLIDATE_MIN_SOURCES || count > CONSOLIDATE_MAX_SOURCES { return {refusal = .Bad_Count} }
 if !valid_id(check.replacement_id) { return {refusal = .Invalid_Id} }
 for source, i in check.sources {
  if !valid_id(source.expected.id) { return {refusal = .Invalid_Id} }
  for previous in check.sources[:i] { if previous.expected.id == source.expected.id { return {refusal = .Duplicate} } }
 }
 for source in check.sources { if source.expected.id == check.replacement_id { return {refusal = .Overlap} } }
 if check.replacement_exists { return {refusal = .Reserved} }
 added := i64(count) + 1
 if check.ordinal < 1 || check.ordinal > MAX_IDS { return {refusal = .Full} }
 if check.identities < 0 || check.identities >= MAX_IDS { return {refusal = .Full} }
 if check.history < 0 || check.history > MAX_HISTORY - added { return {refusal = .Full} }
 result := Consolidation_Decision{count = count}
 for source, i in check.sources {
  if !source.exists { return {refusal = .Missing} }
  if !source.head.user_owned || source.head.claimed { return {refusal = .Reserved} }
  if !source.head.live { return {refusal = .Missing} }
  if source.expected.authority != check.authority || source.head.key != source.expected { return {refusal = .Conflict} }
  if source.head.key.sequence <= 0 || source.head.key.sequence == max(i64) { return {refusal = .Full} }
  next := source.head
  next.key.sequence += 1
  result.retired[i] = next
 }
 result.replacement = Head{
  key = {authority = check.authority, id = check.replacement_id, sequence = 1},
  ordinal = check.ordinal, live = true, user_owned = true,
 }
 return result
}
