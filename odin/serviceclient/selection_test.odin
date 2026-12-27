#+test
package serviceclient

import "core:testing"

@(test)
ticket_compares_revision_incarnation_and_binding :: proc(t: ^testing.T) {
	s: Snapshot
	a, b: Name
	a[0], b[0] = 'a', 'b'
	s.count, s.selected, s.revision = 2, a, 1
	s.incarnation[0] = 1
	s.bindings[0].name, s.bindings[1].name = a, b
	s.bindings[0].direct.run, s.bindings[1].direct.run = 7, 7
	s.bindings[0].nonce[0], s.bindings[1].nonce[0] = 1, 2
	r := Request{verb = .Status, selector = .Selected}
	ticket, err := resolve(&s, r)
	testing.expect(t, err == .None && current_ticket(&s, r, ticket))
	s.selected = b
	testing.expect(t, !current_ticket(&s, r, ticket))
	s.selected = a
	s.revision += 2
	testing.expect(t, !current_ticket(&s, r, ticket))
	s.revision = 1
	s.incarnation[0] = 2
	testing.expect(t, !current_ticket(&s, r, ticket))
	s.incarnation[0] = 1
	s.bindings[0].nonce[0] = 3
	testing.expect(t, !current_ticket(&s, r, ticket))
}
