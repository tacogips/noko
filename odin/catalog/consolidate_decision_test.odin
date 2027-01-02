#+test
package catalog

import "core:testing"

@(private="file")
source_state :: proc(id: string, authority: [16]u8, ordinal: i64) -> Consolidation_Source_State {
 key := Snapshot{authority = authority, id = id, sequence = 3}
 return {expected = key, head = {key = key, ordinal = ordinal, live = true, user_owned = true}, exists = true}
}

@(test)
consolidation_decision_accepts_and_refuses :: proc(t: ^testing.T) {
 authority: [16]u8; authority[0] = 7
 base: [8]Consolidation_Source_State
 names := [8]string{"a", "b", "c", "d", "e", "f", "g", "h"}
 for name, i in names { base[i] = source_state(name, authority, i64(i+1)) }
 states := base
 check := Consolidation_Check{authority = authority, granted = true, replacement_id = "z", ordinal = 9, history = 8, identities = 8, sources = states[:2]}
 ok := decide_consolidation(check)
 testing.expect(t, ok.refusal == .None && ok.count == 2)
 testing.expect(t, ok.retired[0].key.id == "a" && ok.retired[0].key.sequence == 4 && ok.retired[0].live && ok.retired[0].ordinal == 1)
 testing.expect(t, ok.replacement.key.id == "z" && ok.replacement.key.sequence == 1 && ok.replacement.ordinal == 9)

 expect :: proc(t: ^testing.T, check: Consolidation_Check, want: Consolidation_Refusal, loc := #caller_location) {
  got := decide_consolidation(check)
  testing.expect_value(t, got.refusal, want, loc = loc)
  testing.expect(t, got.count == 0 && got.replacement == (Head{}), loc = loc)
 }
 c := check; c.granted = false; expect(t, c, .Denied)
 c = check; c.sources = states[:1]; expect(t, c, .Bad_Count)
 c = check; c.sources = states[:8]; expect(t, c, .Bad_Count)
 c = check; c.sources = states[:7]; testing.expect_value(t, decide_consolidation(c).refusal, Consolidation_Refusal.None)
 c = check; c.replacement_id = "bad id"; expect(t, c, .Invalid_Id)
 c = check; c.replacement_id = "b"; c.replacement_exists = true; expect(t, c, .Overlap)
 c = check; c.replacement_exists = true; expect(t, c, .Reserved)
 states[1] = states[0]; expect(t, check, .Duplicate); states = base
 states[1].exists = false; expect(t, check, .Missing); states = base
 states[1].head.live = false; expect(t, check, .Missing); states = base
 states[1].head.claimed = true; expect(t, check, .Reserved); states = base
 states[1].head.user_owned = false; expect(t, check, .Reserved); states = base
 states[1].head.key.sequence = 4; expect(t, check, .Conflict); states = base
 states[1].expected.authority[0] = 8; states[1].head.key.authority[0] = 8; expect(t, check, .Conflict); states = base
 states[1].head.key.sequence = max(i64); states[1].expected.sequence = max(i64); expect(t, check, .Full); states = base
 states[1].head.key.sequence = max(i64)-1; states[1].expected.sequence = max(i64)-1
 testing.expect_value(t, decide_consolidation(check).retired[1].key.sequence, max(i64))
 states = base
 c = check; c.ordinal = 4096; testing.expect_value(t, decide_consolidation(c).refusal, Consolidation_Refusal.None)
 c.ordinal = 4097; expect(t, c, .Full)
 c = check; c.identities = 4095; testing.expect_value(t, decide_consolidation(c).refusal, Consolidation_Refusal.None)
 c.identities = 4096; expect(t, c, .Full)
 c = check; c.history = 65533; testing.expect_value(t, decide_consolidation(c).refusal, Consolidation_Refusal.None)
 c.history = 65534; expect(t, c, .Full)
}
