#+test
package catalog
import "core:testing"

@(test)
head_admission :: proc(t: ^testing.T) {
 key := Snapshot{id = "demo", sequence = 1}
 head := Head{key = key, ordinal = 1, live = true, user_owned = true}
 facts := Facts{exists = true, exclusive_fence = true, target_content_exists = true}
 testing.expect(t, decide(head, .Update, key, facts).next.key.sequence == 2)
 stale := key; stale.sequence = 2
 testing.expect(t, decide(head, .Update, stale, facts).error == .Conflict)
 facts.exclusive_fence = false
 testing.expect(t, decide(head, .Delete, key, facts).error == .Pinned)
 facts.target_content_exists = false
 testing.expect(t, decide(head, .Restore, key, facts).error == .Invalid_Target)
 testing.expect(t, decide({}, .Import, key, Facts{ordinal = 4097}).error == .Full)
}

@(test)
batch_admission :: proc(t: ^testing.T) {
 testing.expect(t, valid_id("A.b-9_"))
 testing.expect(t, !valid_id("a..b"))
 testing.expect(t, !valid_id("/bad"))
 items := [2]Change_Item{{id = "same"}, {id = "same"}}
 testing.expect(t, validate_change({intent = .Import, items = items[:]}) == .Invalid_Input)
 items[1].id = "other"
 testing.expect(t, validate_change({intent = .Import, items = items[:]}) == .None)
 testing.expect(t, validate_change({intent = .Update, items = items[:]}) == .Invalid_Input)
 testing.expect(t, validate_change({intent = Intent(99), items = items[:1]}) == .Invalid_Input)
}

@(test)
sequence_and_ordinal_boundaries :: proc(t: ^testing.T) {
 key := Snapshot{id = "demo", sequence = max(i64) - 1}
 head := Head{key = key, ordinal = 1, live = true, user_owned = true}
 facts := Facts{exists = true, exclusive_fence = true, target_content_exists = true}
 next := decide(head, .Update, key, facts)
 testing.expect(t, next.error == .None && next.next.key.sequence == max(i64))
 testing.expect(t, decide(next.next, .Update, next.next.key, facts).error == .Full)
 key.sequence = 0
 head.key = key
 testing.expect(t, decide(head, .Update, key, facts).error == .Full)
 testing.expect(t, decide({}, .Import, key, Facts{ordinal = 1}).error == .None)
 testing.expect(t, decide({}, .Import, key, Facts{ordinal = 4096}).error == .None)
 testing.expect(t, decide({}, .Import, key, Facts{ordinal = 4097}).error == .Full)
}

@(test)
winning_edit_rejects_stale_competitor :: proc(t: ^testing.T) {
 original := Snapshot{id = "demo", sequence = 1}
 head := Head{key = original, ordinal = 1, live = true, user_owned = true}
 facts := Facts{exists = true, exclusive_fence = true, target_content_exists = true}
 winner := decide(head, .Update, original, facts)
 testing.expect(t, winner.error == .None)
 loser := decide(winner.next, .Update, original, facts)
 testing.expect(t, loser.error == .Conflict)
 testing.expect(t, winner.next.key.sequence == 2)
}
