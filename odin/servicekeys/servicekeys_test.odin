#+test
package servicekeys

import "core:testing"

@(private = "file")
INSTANCE :: [2]u64{1, 2}

@(private = "file")
fixture :: proc(scopes: Scopes) -> (Ledger, Grant, Mount) {
	l := Ledger{floor = 100}
	g, _ := issue(l, INSTANCE, 5, scopes, 10)
	g, _ = activate(l, g)
	host, _ := scopes_host(scopes)
	l, _ = claim(l, 5, host)
	return l, g, Mount{instance = INSTANCE, generation = 5, host = host, ceiling = scopes}
}

@(test)
scope_names_round_trip_and_families_are_closed :: proc(t: ^testing.T) {
	for s in Scope {
		back, ok := scope_parse(scope_name(s))
		testing.expect(t, ok && back == s)
	}
	_, unknown := scope_parse("catalog.admin")
	testing.expect(t, !unknown)
	for bad in ([]Scopes{{}, {.Catalog_Source}, {.Session_Status, .Catalog_Read}}) {
		_, ok := scopes_host(bad)
		testing.expect(t, !ok)
	}
	host, ok := scopes_host({.Catalog_Read, .Catalog_Source})
	testing.expect(t, ok && host == .Catalog)
}

@(test)
floor_never_falls_and_rollback_is_untrusted :: proc(t: ^testing.T) {
	next, ok := observe(100, 99, 0)
	testing.expect(t, next == 100 && !ok)
	next, ok = observe(100, 99, 130)
	testing.expect(t, next == 130 && !ok)
	next, ok = observe(100, 100, 0)
	testing.expect(t, next == 100 && ok)
	next, ok = observe(100, 500, 0)
	testing.expect(t, next == 500 && ok)
	next, ok = observe(100, 0, 0)
	testing.expect(t, next == 100 && !ok)
	next, ok = observe(100, TIME_MAX + 1, 0)
	testing.expect(t, next == 100 && !ok)
	next, ok = observe(100, TIME_MAX, 0)
	testing.expect(t, next == TIME_MAX && ok)
}

@(test)
expiry_instant_is_excluded :: proc(t: ^testing.T) {
	l, g, m := fixture({.Catalog_Read})
	testing.expect_value(t, g.expires, u64(110))
	l.floor = 109
	testing.expect_value(t, admit(l, g, m, true, {.Catalog_Read}), Decision.Admit)
	l.floor = 110
	testing.expect_value(t, admit(l, g, m, true, {.Catalog_Read}), Decision.Expired)
	l.floor = 111
	testing.expect_value(t, admit(l, g, m, true, {.Catalog_Read}), Decision.Expired)
	l.floor = 99
	testing.expect_value(t, admit(l, g, m, true, {.Catalog_Read}), Decision.Not_Yet)
}

@(test)
issue_checks_lifetime_overflow_and_generation :: proc(t: ^testing.T) {
	l := Ledger{floor = 100, highest = 5, host = .Catalog}
	_, zero := issue(l, INSTANCE, 6, {.Catalog_Read}, 0)
	_, long := issue(l, INSTANCE, 6, {.Catalog_Read}, TTL_MAX + 1)
	_, old := issue(l, INSTANCE, 4, {.Catalog_Read}, 10)
	_, other_host := issue(l, INSTANCE, 5, {.Session_Status}, 10)
	testing.expect(t, !zero && !long && !old && !other_host)
	_, same := issue(l, INSTANCE, 5, {.Catalog_Read}, TTL_MAX)
	_, future := issue(l, INSTANCE, max(u64), {.Session_Status}, 1)
	testing.expect(t, same && future)
	full := Ledger{floor = TIME_MAX}
	_, overflow := issue(full, INSTANCE, 1, {.Catalog_Read}, 1)
	testing.expect(t, !overflow)
}

@(test)
revocation_is_sticky_and_repeats_fail :: proc(t: ^testing.T) {
	l, g, m := fixture({.Catalog_Read})
	revoked, ok := revoke(g)
	testing.expect(t, ok && revoked.revoked)
	again, repeat := revoke(revoked)
	testing.expect(t, !repeat && again.revoked)
	_, reactivated := activate(l, revoked)
	testing.expect(t, !reactivated)
	testing.expect_value(t, admit(l, revoked, m, true, {.Catalog_Read}), Decision.Revoked)
}

@(test)
identity_generation_host_and_scope_are_all_required :: proc(t: ^testing.T) {
	l, g, m := fixture({.Catalog_Read, .Catalog_Author})
	testing.expect_value(t, admit(l, g, m, true, {.Catalog_Author}), Decision.Admit)
	testing.expect_value(t, admit(l, g, m, true, {}), Decision.Scope)
	testing.expect_value(t, admit(l, g, m, true, {.Catalog_Delete}), Decision.Scope)
	testing.expect_value(t, admit(l, g, m, false, {.Catalog_Read}), Decision.Clock)
	narrow := m
	narrow.ceiling = {.Catalog_Read}
	testing.expect_value(t, admit(l, g, narrow, true, {.Catalog_Author}), Decision.Scope)
	wide := m
	wide.ceiling = CATALOG_SCOPES
	testing.expect_value(t, admit(l, g, wide, true, {.Catalog_Delete}), Decision.Scope)
	other := m
	other.instance = {9, 9}
	testing.expect_value(t, admit(l, g, other, true, {.Catalog_Read}), Decision.Wrong_Instance)
	newer, claimed := claim(l, 6, .Catalog)
	testing.expect(t, claimed)
	testing.expect_value(t, admit(newer, g, m, true, {.Catalog_Read}), Decision.Fenced)
	later := m
	later.generation = 6
	testing.expect_value(t, admit(newer, g, later, true, {.Catalog_Read}), Decision.Wrong_Generation)
	_, repeat := claim(newer, 6, .Catalog)
	testing.expect(t, !repeat)
	pending := g
	pending.active = false
	testing.expect_value(t, admit(l, pending, m, true, {.Catalog_Read}), Decision.Pending)
}
