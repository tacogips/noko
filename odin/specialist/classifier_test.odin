#+test
package specialist

import "core:testing"

@(test)
classifier_settlement :: proc(t: ^testing.T) {
	eligible := []Classifier_Candidate{{"invoice", "w1"}, {"help", "w2"}, {"audit", "w3"}}
	checks := []struct{
		route: Matrix_Route,
		priority: []string,
		votes: []Classifier_Vote,
		want: Classifier_Decision,
	} {
		{.Work, {}, {}, {outcome = .Unclaimed}},
		{.Work, {}, {{"outside", .Claim}}, {outcome = .Unclaimed}},
		{.Work, {}, {{"help", .Clarify}}, {outcome = .Needs_Clarification}},
		{.Work, {}, {{"help", .Status}, {"outside", .Claim}}, {outcome = .Status}},
		{.Work, {}, {{"help", .Status}, {"audit", .Claim}}, {outcome = .Routing_Clarification}},
		{.Work, {}, {{"invoice", .Claim}, {"audit", .Claim}, {"help", .Clarify}}, {.Selected, 2}},
		{.Work, {"invoice", "audit"}, {{"audit", .Claim}, {"invoice", .Claim}}, {.Selected, 0}},
		{.Work, {"help"}, {{"audit", .Claim}, {"invoice", .Claim}}, {.Selected, 2}},
		{.Status, {}, {{"help", .Claim}}, {outcome = .Status}},
		{.Cancel, {}, {{"help", .Claim}}, {outcome = .Status}},
	}
	for test in checks {
		testing.expect_value(t, classifier_decide(test.route, eligible, test.priority, test.votes), test.want)
	}
}
