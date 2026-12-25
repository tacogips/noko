#+test
package knowledge

import "core:testing"

@(test)
category_names_round_trip :: proc(t: ^testing.T) {
	for category in Category {
		parsed, ok := category_parse(category_name(category))
		testing.expect(t, ok && parsed == category)
	}
	_, ok := category_parse("notes")
	testing.expect(t, !ok)
}

@(test)
next_note_id_never_reuses_a_deleted_id :: proc(t: ^testing.T) {
	s := state_init(context.allocator)
	defer state_release(&s)
	scopes := [1]Scope{{library = "l", notebook = "b"}}
	grant := Grant{actor = .User, ops = {.Read, .Create, .Delete}, scopes = scopes[:]}
	first, ok := next_note_id(&s)
	testing.expect(t, ok && first == 1)
	created := apply(&s, s.version, grant, Create{id = first, library = "l", notebook = "b", markdown = "one"})
	testing.expect_value(t, created.reason, Reason.None)
	removed := apply(&s, s.version, grant, Delete{id = first, expected_revision = created.revision})
	testing.expect_value(t, removed.reason, Reason.None)
	next, next_ok := next_note_id(&s)
	testing.expect(t, next_ok && next == 2)
}
