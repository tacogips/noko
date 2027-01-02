#+test
package eventvalidation

import "core:testing"

@(test)
explicit_scope_needs_exactly_its_own_binding :: proc(t: ^testing.T) {
	testing.expect(t, scope_admitted(.Auto, false, false))
	testing.expect(t, scope_admitted(.Project, true, false))
	testing.expect(t, scope_admitted(.User, false, true))
	testing.expect(t, !scope_admitted(.Project, false, true))
	testing.expect(t, !scope_admitted(.Project, true, true))
	testing.expect(t, !scope_admitted(.Project, false, false))
	testing.expect(t, !scope_admitted(.User, true, false))
	testing.expect(t, !scope_admitted(.User, true, true))
}
