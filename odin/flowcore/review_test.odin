#+test
package flowcore

import "core:testing"

@(test)
review_bind_rejects_each_preloaded_state :: proc(t: ^testing.T) {
	states := [?]Review_Gate{
		{verified = true},
		{approved = true},
		{accepted = true},
		{live = true},
		{pending = .Review},
		{revision = 1},
	}
	for &g in states {
		testing.expect(t, !review_bind(&g, {0, 1, 2, 3}))
		testing.expect(t, !g.bound)
	}
}

@(test)
review_bind_rejects_preloaded_evidence :: proc(t: ^testing.T) {
	g := Review_Gate{verified = true, approved = true, pending = .Accept}
	testing.expect(t, !review_bind(&g, {0, 1, 2, 3}))
	testing.expect(t, !g.bound)
}

@(test)
review_gate_rejects_invalid_role_before_indexing :: proc(t: ^testing.T) {
	s := Sched{admitted = true, run_id = 1, limit = 1, has_ready = true}
	g := Review_Gate{}
	testing.expect(t, review_bind(&g, {0, 1, 2, 3}))
	g.pending = Review_Role(255)
	_, ok := review_issue(&g, &s, g.pending)
	testing.expect(t, !ok && s.used == 0 && !g.live)
}

@(test)
review_gate_rejection_exhausts_without_acceptance :: proc(t: ^testing.T) {
	for limit in u32(5)..=u32(7) {
		s := Sched{admitted = true, run_id = 1, limit = limit, has_ready = true}
		g := Review_Gate{}
		testing.expect(t, review_bind(&g, {0, 1, 2, 3}))
		for i in u32(0)..<limit {
			role := g.pending
			ticket, ok := review_issue(&g, &s, role)
			testing.expect(t, ok && ticket.serial == i+1 && s.used == i+1)
			verdict := Review_Verdict.Passed
			if role == .Review { verdict = .Rejected }
			if role == .Repair { verdict = .Repaired }
			testing.expect(t, review_settle(&g, &s, ticket, role, g.revision, verdict))
		}
		_, ok := review_issue(&g, &s, g.pending)
		testing.expect(t, !ok && s.cause == .Step_Limit && !g.accepted)
	}
}

@(test)
review_gate_rejects_skip_and_stale_review :: proc(t: ^testing.T) {
	s := Sched{admitted = true, run_id = 1, limit = 7, has_ready = true}
	g := Review_Gate{}
	testing.expect(t, review_bind(&g, {0, 1, 2, 3}))
	_, skipped := review_issue(&g, &s, .Accept)
	testing.expect(t, !skipped && s.used == 0)
	for role in ([?]Review_Role{.Verify, .Review, .Repair, .Verify}) {
		ticket, ok := review_issue(&g, &s, role)
		testing.expect(t, ok)
		verdict := Review_Verdict.Passed
		if role == .Review { verdict = .Rejected }
		if role == .Repair { verdict = .Repaired }
		testing.expect(t, review_settle(&g, &s, ticket, role, g.revision, verdict))
	}
	ticket, ok := review_issue(&g, &s, .Review)
	testing.expect(t, ok)
	testing.expect(t, !review_settle(&g, &s, ticket, .Review, 0, .Passed))
	testing.expect(t, !g.approved && !g.accepted)
	testing.expect(t, review_settle(&g, &s, ticket, .Review, 1, .Rejected))
	_, skipped = review_issue(&g, &s, .Accept)
	testing.expect(t, !skipped && !g.accepted)
}

@(test)
review_gate_last_ticket_accepts_only_current_evidence :: proc(t: ^testing.T) {
	s := Sched{admitted = true, run_id = 1, limit = 6, has_ready = true}
	g := Review_Gate{}
	testing.expect(t, review_bind(&g, {0, 1, 2, 3}))
	roles := [?]Review_Role{.Verify, .Review, .Repair, .Verify, .Review, .Accept}
	verdicts := [?]Review_Verdict{.Passed, .Rejected, .Repaired, .Passed, .Passed, .Accepted}
	for role, i in roles {
		ticket, ok := review_issue(&g, &s, role)
		testing.expect(t, ok)
		if role == .Verify && g.revision == 1 {
			testing.expect(t, !review_settle(&g, &s, ticket, role, 0, .Passed))
		}
		testing.expect(t, review_settle(&g, &s, ticket, role, g.revision, verdicts[i]))
	}
	testing.expect(t, g.accepted && s.used == 6 && s.cause == .Succeeded)
}

@(test)
review_gate_refuses_wrong_ticket_and_role :: proc(t: ^testing.T) {
 s := Sched{admitted = true, run_id = 1, limit = 3, has_ready = true}
 g := Review_Gate{}
 testing.expect(t, review_bind(&g, {0, 1, 2, 3}))
 ticket, ok := review_issue(&g, &s, .Verify)
 testing.expect(t, ok)
 wrong := ticket
 wrong.run_id += 1
 testing.expect(t, !review_settle(&g, &s, wrong, .Verify, 0, .Passed))
 testing.expect(t, !review_settle(&g, &s, ticket, .Review, 0, .Passed))
 testing.expect(t, g.live && !g.verified && !g.approved && !g.accepted)
 testing.expect(t, review_settle(&g, &s, ticket, .Verify, 0, .Passed))
 testing.expect(t, !review_settle(&g, &s, ticket, .Verify, 0, .Passed))
}

@(test)
review_fresh_attempt_discards_current_approval :: proc(t: ^testing.T) {
	for verdict in ([?]Review_Verdict{.Rejected, .Passed}) {
		g := Review_Gate{}
		testing.expect(t, review_bind(&g, {3, 2, 1, 0}))
		s := Sched{admitted = true, run_id = 41, limit = 2, has_ready = true, ready = 3}
		for role in ([?]Review_Role{.Verify, .Review}) {
			ticket, funded := review_issue(&g, &s, role)
			testing.expect(t, funded)
			_, live_retry := review_restart(&g)
			testing.expect(t, !live_retry)
			result := Review_Verdict.Passed if role == .Verify else verdict
			testing.expect(t, review_settle(&g, &s, ticket, role, 0, result))
		}
		_, charged := review_issue(&g, &s, g.pending)
		testing.expect(t, !charged && s.cause == .Step_Limit)
		testing.expect(t, g.verified == (verdict == .Passed) && g.approved == g.verified)
		fresh, ok := review_restart(&g)
		testing.expect(t, ok && fresh.bound && !fresh.verified && !fresh.approved && !fresh.accepted)
		testing.expect(t, fresh.pending == (.Repair if verdict == .Rejected else .Verify))
		testing.expect(t, fresh.steps == g.steps && fresh.ticket == Ticket{})
	}
}

@(test)
review_retirement_rejects_stale_and_revoked_results :: proc(t: ^testing.T) {
 for revoked in ([?]bool{false, true}) {
  s := Sched{admitted=true, run_id=1, limit=3, has_ready=true}
  g := Review_Gate{}
  testing.expect(t, review_bind(&g, {0,1,2,3}))
  for role in ([?]Review_Role{.Verify, .Review}) {
   ticket, ok := review_issue(&g, &s, role)
   testing.expect(t, ok && review_settle(&g, &s, ticket, role, 0, .Passed))
  }
  ticket, ok := review_issue(&g, &s, .Accept)
  testing.expect(t, ok && g.verified && g.approved)
  wrong := ticket
  wrong.serial += 1
  testing.expect(t, !review_fail(&g, &s, wrong, .Failed, true))
  testing.expect(t, !review_fail(&g, &s, ticket, .Succeeded, true))
  testing.expect(t, g.live && g.verified && g.approved && s.used == 3)
  if revoked { testing.expect(t, sched_settle_fail(&s, ticket, .Failed)) }
  testing.expect(t, review_fail(&g, &s, ticket, .Failed, true))
  testing.expect(t, !g.live && !g.verified && !g.approved && !g.accepted && s.used == 3)
  testing.expect(t, !review_fail(&g, &s, ticket, .Failed, true))
  testing.expect(t, !review_settle(&g, &s, ticket, .Accept, 0, .Accepted))
  _, issued_after_retirement := review_issue(&g, &s, .Accept)
  testing.expect(t, !issued_after_retirement && !g.live && s.used == 3)
  testing.expect_value(t, review_retry_allowed(&g, &s, false), !revoked)
  fresh, restarted := review_restart(&g)
  testing.expect(t, restarted && fresh.pending == .Verify && !fresh.verified && !fresh.approved)
 }
}
