#+test
package taskcommand

import "core:testing"

@(test)
native_convergence_compares_saturated_counts :: proc(t: ^testing.T) {
	ceiling :: max(u64)
	at_max := Run_Policy{max_visits = {true, ceiling}, max_rounds = {true, ceiling}}
	below_max := Run_Policy{max_visits = {true, ceiling - 1}, max_rounds = {true, ceiling - 1}}
	zero := Run_Policy{max_visits = {true, 0}, max_rounds = {true, 0}}
	rounds_only := Run_Policy{max_rounds = {true, 0}}
	visits_only := Run_Policy{max_visits = {true, 0}}
	for example, i in ([?]struct {
		policy: Run_Policy,
		count: Convergence_Counts,
		expected: Convergence_Decision,
	}{
		{at_max, {ceiling, ceiling, true, false}, {false, true, false}},
		{at_max, {ceiling - 1, ceiling - 1, true, false}, {}},
		{below_max, {ceiling, ceiling, true, true}, {true, true, true}},
		{below_max, {ceiling - 1, ceiling - 1, true, false}, {false, true, false}},
		{{}, {ceiling, ceiling, true, true}, {}},
		{zero, {}, {}},
		{zero, {1, 0, false, false}, {true, true, false}},
		{zero, {1, 0, false, true}, {true, false, true}},
		{rounds_only, {1, 0, false, false}, {false, true, false}},
		{visits_only, {1, 0, false, true}, {true, false, false}},
	}) {
		actual := compare_convergence(example.policy, example.count)
		testing.expectf(t, actual == example.expected,
			"case %d: policy %v counts %v expected %v actual %v", i, example.policy, example.count,
			example.expected, actual)
	}
}
