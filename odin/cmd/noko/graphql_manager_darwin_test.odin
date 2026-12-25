#+test
#+build darwin
package main

import "core:testing"
import gmc "../../graphmanagercli"
import mp "../../managerpolicy"

@(private = "file")
Graphql_Manager_Fake :: struct {
	calls: int,
}

@(private = "file")
graphql_manager_fake_perform :: proc(ctx: rawptr, root: string, call: ^Manager_Call) {
	(^Graphql_Manager_Fake)(ctx).calls += 1
}

@(test)
graphql_manager_guard_admits_one_confirmed_owner_call :: proc(t: ^testing.T) {
	fake: Graphql_Manager_Fake
	guard := Graphql_Manager_Guard{asked = .Send, confirmed = {7, 3}, inner = graphql_manager_fake_perform, inner_ctx = &fake}
	stale := Manager_Call{allow = .Send, run_id = 7, req = {revision = 2}}
	graphql_manager_perform(&guard, "/s", &stale)
	testing.expect_value(t, stale.reply.code, mp.Code.Unavailable)
	other := Manager_Call{allow = .Retry, run_id = 7, req = {revision = 3}}
	graphql_manager_perform(&guard, "/s", &other)
	testing.expect_value(t, other.reply.code, mp.Code.Unavailable)
	testing.expect_value(t, fake.calls, 0)
	good := Manager_Call{allow = .Send, run_id = 7, req = {revision = 3}}
	graphql_manager_perform(&guard, "/s", &good)
	graphql_manager_perform(&guard, "/s", &good)
	testing.expect_value(t, fake.calls, 1)
	testing.expect_value(t, good.reply.code, mp.Code.Unavailable)
	testing.expect_value(t, guard.gate, gmc.Gate{spent = true})
}

@(test)
graphql_manager_words_leave_document_grammar_unchanged :: proc(t: ^testing.T) {
	for word in ([]string{"execute", "document", "schema", "session", "inspect-session", "workflow-session", "session-health", "session-progress"}) {
		_, manager := gmc.action_of(word)
		testing.expect(t, !manager, word)
	}
	for word in ([]string{"manager-session", "send-manager-message", "replay-communication", "retry-communication", "retry-communication-delivery"}) {
		_, manager := gmc.action_of(word)
		testing.expect(t, manager, word)
	}
}
