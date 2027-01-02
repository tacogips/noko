#+test
package modelquery

import "core:testing"

@(test)
admit_requires_principal_query_field_and_no_args :: proc(t: ^testing.T) {
	ok := Query_Ctx{true, true, true, true}
	testing.expect(t, admit(ok))
	for i in 0 ..< 4 {
		q := ok
		switch i {
		case 0: q.principal_ok = false
		case 1: q.is_query = false
		case 2: q.field_ok = false
		case 3: q.no_args = false
		}
		testing.expect(t, !admit(q))
	}
}

@(test)
read_is_bounded_to_one :: proc(t: ^testing.T) {
	testing.expect(t, may_read(true, 0))
	testing.expect(t, !may_read(true, 1))
	testing.expect(t, !may_read(false, 0))
}

@(test)
publication_needs_grant_read_and_projection :: proc(t: ^testing.T) {
	testing.expect(t, may_publish(true, true, true, 1))
	testing.expect(t, !may_publish(false, true, true, 1))
	testing.expect(t, !may_publish(true, false, true, 1))
	testing.expect(t, !may_publish(true, true, false, 1))
	testing.expect(t, !may_publish(true, true, true, 0))
	testing.expect(t, !may_publish(true, true, true, 2))
}

@(test)
last_choice_and_membership_boundaries :: proc(t: ^testing.T) {
	testing.expect(t, !has_last(0))
	testing.expect(t, has_last(1))
	testing.expect(t, member_ok(0, 2))
	testing.expect(t, member_ok(1, 2))
	testing.expect(t, !member_ok(2, 2))
	testing.expect(t, !member_ok(-1, 2))
	testing.expect(t, !member_ok(0, 0))
}
