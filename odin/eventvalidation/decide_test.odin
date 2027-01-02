#+test
package eventvalidation

import "core:testing"

@(private = "file")
reading :: proc(rules: int) -> Machine {
	m: Machine
	parse(&m, true)
	load(&m, .Clean, rules)
	_ = authorize(&m, true)
	open(&m, true)
	return m
}

@(test)
success_needs_every_ordinal_live_and_a_clean_close :: proc(t: ^testing.T) {
	m := reading(2)
	testing.expect_value(t, resolve(&m, 0, .Live), Miss.None)
	testing.expect_value(t, resolve(&m, 1, .Live), Miss.None)
	close(&m, true)
	testing.expect_value(t, m.verdict, Verdict.Success)
	testing.expect_value(t, publish(&m, true), 0)
}

@(test)
empty_rules_succeed_without_authority_or_lookup :: proc(t: ^testing.T) {
	m: Machine
	parse(&m, true)
	load(&m, .Clean, 0)
	testing.expect_value(t, m.verdict, Verdict.Success)
	testing.expect(t, !authorize(&m, true))
	testing.expect_value(t, m.verdict, Verdict.Failure)
}

@(test)
misses_are_named_and_exit_one :: proc(t: ^testing.T) {
	m := reading(3)
	testing.expect_value(t, resolve(&m, 0, .Absent), Miss.Unknown_Workflow)
	testing.expect_value(t, resolve(&m, 1, .Deactivated), Miss.Deactivated)
	testing.expect_value(t, resolve(&m, 2, .Refused), Miss.Not_Admitted)
	close(&m, true)
	testing.expect_value(t, m.verdict, Verdict.Diagnostics)
	testing.expect_value(t, publish(&m, true), 1)
}

@(test)
wrong_surplus_and_missing_outcomes_fail :: proc(t: ^testing.T) {
	m := reading(2)
	_ = resolve(&m, 1, .Live)
	testing.expect_value(t, m.verdict, Verdict.Failure)

	m = reading(1)
	_ = resolve(&m, 0, .Live)
	_ = resolve(&m, 1, .Live)
	testing.expect_value(t, m.verdict, Verdict.Failure)

	m = reading(2)
	_ = resolve(&m, 0, .Live)
	close(&m, true)
	testing.expect_value(t, m.verdict, Verdict.Failure)

	m = reading(1)
	_ = resolve(&m, 0, .Unresolved)
	testing.expect_value(t, m.verdict, Verdict.Failure)
}

@(test)
terminal_failure_never_becomes_success :: proc(t: ^testing.T) {
	m := reading(1)
	_ = resolve(&m, 0, .Live)
	close(&m, false)
	testing.expect_value(t, m.verdict, Verdict.Failure)
	close(&m, true)
	_ = resolve(&m, 1, .Live)
	load(&m, .Clean, 0)
	testing.expect_value(t, m.verdict, Verdict.Failure)
	testing.expect_value(t, publish(&m, true), 1)
}

@(test)
refusals_before_lookup_and_short_writes :: proc(t: ^testing.T) {
	m: Machine
	parse(&m, false)
	testing.expect_value(t, publish(&m, true), 2)

	reset(&m)
	parse(&m, true)
	load(&m, .Failed, 0)
	testing.expect_value(t, m.verdict, Verdict.Failure)

	reset(&m)
	parse(&m, true)
	load(&m, .Clean, 1)
	testing.expect(t, !authorize(&m, false))
	testing.expect_value(t, m.verdict, Verdict.Failure)

	reset(&m)
	parse(&m, true)
	load(&m, .Rejected, 0)
	testing.expect_value(t, publish(&m, false), 1)
	testing.expect_value(t, m.verdict, Verdict.Failure)
}
