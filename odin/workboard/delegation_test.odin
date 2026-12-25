#+test
package workboard

// Lease rules of delegated tasks, exercised through the public decision with
// real signatures and explicit trusted seconds.

import "core:crypto/ed25519"
import "core:testing"

@(private = "file")
OWNER :: 0
@(private = "file")
WORKER :: 1
@(private = "file")
REVIEWER :: 2

@(private = "file")
World :: struct {
	s:      State,
	topic:  Topic_ID,
	keys:   [3]ed25519.Private_Key,
	pubs:   [3]Key,
	policy: Policy_Facts,
	ids:    u8,
}

@(private = "file")
world_init :: proc(w: ^World, tasks: int) {
	w.s = state_init(context.allocator)
	w.topic, _ = topic_make("topic:a")
	w.s.handover.device, w.s.handover.inode = 11, 12
	w.policy = Policy_Facts{device = 21, inode = 22, bot = 42, revision = 1, active = true}
	for i in 0 ..< 3 {
		seed: [32]u8
		seed[0] = u8(i + 1)
		if !ed25519.private_key_set_bytes(&w.keys[i], seed[:]) {panic("synthetic private key rejected")}
		pub: ed25519.Public_Key
		ed25519.public_key_set_priv(&pub, &w.keys[i])
		ed25519.public_key_bytes(&pub, w.pubs[i][:])
	}
	for _ in 0 ..< tasks {
		r := apply(&w.s, w.s.version, Create{topic = w.topic, kind = .Task, title = "t"})
		apply(&w.s, w.s.version, Set_Status{id = r.task, status = .Todo, expected_revision = 0})
	}
}

// The topic anchor takes the first identifier.
@(private = "file")
FIRST :: Task_ID(2)

// A request that observes the current fences of one task.
@(private = "file")
build :: proc(w: ^World, task: Task_ID, route: Route, name: string, deadline: u64, payload := "") -> (req: Request) {
	t := &w.s.tasks[find_task(&w.s, task)]
	w.ids += 1
	actor := OWNER
	#partial switch route {
	case .Renew, .Run, .Handover, .Release, .Retry: actor = WORKER
	case .Accept, .Reject: actor = REVIEWER
	}
	req.action = route_action(route)
	req.topic, req.task = w.topic, task
	req.actor = w.pubs[actor]
	req.device, req.inode = 11, 12
	req.version, req.revision = w.s.version, t.revision
	req.content = task_content(t)
	if w.s.handover.bound {req.nonce = w.s.handover.nonce} else {req.nonce[0] = 7}
	req.payload = transmute([]u8)payload
	d := &req.delegation
	d.present, d.route = true, route
	d.id[0] = w.ids
	d.bot, d.topic_device, d.topic_inode, d.policy = 42, 21, 22, w.policy.revision
	d.edit_version = t.edit_version
	d.owner = w.pubs[OWNER]
	d.name, _ = name_make(name)
	d.deadline = deadline
	if i := managed_index(&w.s.handover, task); i >= 0 {
		m := w.s.handover.tasks[i]
		req.generation, req.attempt, req.prev = m.generation, m.attempt, m.head
		req.worker, req.reviewer = m.worker, m.reviewer
		d.epoch, d.prior_deadline, d.snapshot = m.epoch, m.deadline, m.snapshot
		if route == .Accept || route == .Reject {req.ref = m.delivery}
		if route == .Reject {req.finding = "redo"}
		if route == .Retry {req.ref_seq = m.finding}
		if route == .Answer {d.question_id = m.question_id}
	} else {
		req.worker, req.reviewer = w.pubs[WORKER], w.pubs[REVIEWER]
		pre, _ := predecessors(&w.s, task)
		d.snapshot = snapshot_digest(req.payload, pre)
	}
	if route == .Run {req.ref = sha256(req.payload)}
	return
}

@(private = "file")
commit :: proc(w: ^World, req: Request, at: u64) -> Result {
	req := req
	role := OWNER
	for p, i in w.pubs {
		if p == req.actor {role = i}
	}
	canon := request_canonical(&req, context.temp_allocator)
	sig: Signature
	ed25519.sign(&w.keys[role], canon, sig[:])
	return delegation_apply(&w.s, req.version, req, sig, at, w.policy)
}

@(private = "file")
managed :: proc(w: ^World, task: Task_ID) -> Managed {
	return w.s.handover.tasks[managed_index(&w.s.handover, task)]
}

@(test)
lease_expiry_is_exclusive_and_takeover_issues_a_new_epoch :: proc(t: ^testing.T) {
	w: World
	world_init(&w, 1)
	defer state_release(&w.s)
	testing.expect_value(t, commit(&w, build(&w, FIRST, .Delegate, "builder", 160, "ready"), 100).reason, Reason.None)
	stale := build(&w, FIRST, .Run, "builder", 0, "ready")
	// Strictly before the deadline the lease is live, at it the lease is not.
	testing.expect_value(t, commit(&w, build(&w, FIRST, .Resume, "builder", 200), 159).reason, Reason.Not_Interrupted)
	testing.expect_value(t, commit(&w, build(&w, FIRST, .Renew, "builder", 200), 160).reason, Reason.Lease_Expired)
	testing.expect_value(t, commit(&w, build(&w, FIRST, .Resume, "builder", 260), 160).reason, Reason.None)
	m := managed(&w, FIRST)
	testing.expect_value(t, m.epoch, u64(2))
	testing.expect_value(t, m.attempt, u64(2))
	// The old claim is fenced although its bytes and signature are intact.
	testing.expect(t, commit(&w, stale, 161).reason != .None)
}

@(test)
every_fence_alone_refuses_and_leaves_the_board_unchanged :: proc(t: ^testing.T) {
	w: World
	world_init(&w, 1)
	defer state_release(&w.s)
	commit(&w, build(&w, FIRST, .Delegate, "builder", 160, "ready"), 100)
	good := build(&w, FIRST, .Renew, "builder", 200)
	version := w.s.version
	for field in 0 ..< 8 {
		req := good
		d := &req.delegation
		switch field {
		case 0: d.name, _ = name_make("other")
		case 1: d.epoch += 1
		case 2: d.prior_deadline += 1
		case 3: d.snapshot[0] ~= 1
		case 4: d.owner[0] ~= 1
		case 5: req.attempt += 1
		case 6: d.edit_version += 1
		case 7: d.policy += 1
		}
		testing.expectf(t, commit(&w, req, 101).reason != .None, "fence %d", field)
		testing.expect_value(t, w.s.version, version)
	}
	testing.expect_value(t, commit(&w, good, 101).reason, Reason.None)
}

@(test)
one_name_holds_one_live_lease :: proc(t: ^testing.T) {
	w: World
	world_init(&w, 2)
	defer state_release(&w.s)
	commit(&w, build(&w, FIRST, .Delegate, "builder", 160, "one"), 100)
	testing.expect_value(t, commit(&w, build(&w, FIRST + 1, .Delegate, "builder", 160, "two"), 101).reason, Reason.Name_Busy)
	testing.expect_value(t, commit(&w, build(&w, FIRST + 1, .Delegate, "builder", 260, "two"), 160).reason, Reason.None)
	testing.expect_value(t, managed(&w, FIRST + 1).epoch, u64(2))
}

@(test)
repeats_return_the_receipt_and_changed_bytes_conflict :: proc(t: ^testing.T) {
	w: World
	world_init(&w, 1)
	defer state_release(&w.s)
	req := build(&w, FIRST, .Delegate, "builder", 160, "ready")
	first := commit(&w, req, 100)
	again := commit(&w, req, 500)
	testing.expect(t, again.replayed && !again.changed && again.reason == .None)
	testing.expect_value(t, again.version, first.version)
	testing.expect_value(t, len(w.s.handover.log), 1)
	changed := req
	changed.delegation.deadline += 1
	testing.expect_value(t, commit(&w, changed, 101).reason, Reason.Conflict)
}

@(test)
delivery_review_and_retry_keep_the_lease_rules :: proc(t: ^testing.T) {
	w: World
	world_init(&w, 1)
	defer state_release(&w.s)
	commit(&w, build(&w, FIRST, .Delegate, "builder", 160, "ready"), 100)
	testing.expect_value(t, commit(&w, build(&w, FIRST, .Run, "builder", 0, "ready"), 101).reason, Reason.None)
	testing.expect_value(t, managed(&w, FIRST).phase, Phase.Pending)
	testing.expect_value(t, managed(&w, FIRST).deadline, u64(0))
	testing.expect_value(t, commit(&w, build(&w, FIRST, .Reject, "builder", 0), 102).reason, Reason.None)
	testing.expect_value(t, commit(&w, build(&w, FIRST, .Retry, "builder", 200), 103).reason, Reason.None)
	commit(&w, build(&w, FIRST, .Run, "builder", 0, "ready"), 104)
	testing.expect_value(t, commit(&w, build(&w, FIRST, .Accept, "builder", 0), 105).reason, Reason.None)
	testing.expect_value(t, w.s.tasks[find_task(&w.s, FIRST)].status, Status.Done)
	testing.expect_value(t, commit(&w, build(&w, FIRST, .Cancel, "builder", 0), 106).reason, Reason.Illegal_Transition)
	testing.expect_value(t, handover_validate(&w.s), Reason.None)
}

@(test)
a_question_resolves_once_and_cancel_revokes_continuation :: proc(t: ^testing.T) {
	w: World
	world_init(&w, 1)
	defer state_release(&w.s)
	commit(&w, build(&w, FIRST, .Delegate, "builder", 160, "ready"), 100)
	ask := build(&w, FIRST, .Handover, "builder", 0, "continue?")
	ask.delegation.question_id = 5
	ask.delegation.choices = {.Continue, .Stop}
	testing.expect_value(t, commit(&w, ask, 101).reason, Reason.None)
	testing.expect_value(t, w.s.tasks[find_task(&w.s, FIRST)].status, Status.Waiting_User)
	answer := build(&w, FIRST, .Answer, "builder", 200, "yes")
	answer.delegation.choice = .Continue
	testing.expect_value(t, commit(&w, answer, 102).reason, Reason.None)
	testing.expect_value(t, managed(&w, FIRST).epoch, u64(2))
	second := build(&w, FIRST, .Answer, "builder", 0, "no")
	second.delegation.choice = .Stop
	testing.expect_value(t, commit(&w, second, 103).reason, Reason.Illegal_Transition)
	testing.expect_value(t, commit(&w, build(&w, FIRST, .Cancel, "builder", 0), 104).reason, Reason.None)
	testing.expect(t, commit(&w, build(&w, FIRST, .Run, "builder", 0, "ready"), 105).reason != .None)
	testing.expect_value(t, handover_validate(&w.s), Reason.None)
}

@(test)
inactive_or_changed_policy_blocks_work_but_not_revocation :: proc(t: ^testing.T) {
	w: World
	world_init(&w, 1)
	defer state_release(&w.s)
	commit(&w, build(&w, FIRST, .Delegate, "builder", 160, "ready"), 100)
	w.policy.active = false
	testing.expect_value(t, commit(&w, build(&w, FIRST, .Renew, "builder", 200), 101).reason, Reason.Inactive_Policy)
	w.policy.revision = 2
	testing.expect_value(t, commit(&w, build(&w, FIRST, .Release, "builder", 0), 102).reason, Reason.None)
	w.policy.active = true
	testing.expect_value(t, commit(&w, build(&w, FIRST, .Resume, "builder", 200), 103).reason, Reason.None)
	testing.expect_value(t, managed(&w, FIRST).policy, u64(2))
}

@(test)
broken_predecessors_and_clock_regression_refuse :: proc(t: ^testing.T) {
	w: World
	world_init(&w, 2)
	defer state_release(&w.s)
	apply(&w.s, w.s.version, Add_Link{topic = w.topic, from = FIRST + 1, to = FIRST})
	testing.expect_value(t, commit(&w, build(&w, FIRST, .Delegate, "builder", 160, "ready"), 100).reason, Reason.Bad_Predecessor)
	testing.expect_value(t, commit(&w, build(&w, FIRST + 1, .Delegate, "builder", 160, "ready"), 100).reason, Reason.None)
	testing.expect_value(t, commit(&w, build(&w, FIRST + 1, .Renew, "builder", 170), 99).reason, Reason.Clock_Regressed)
}

@(test)
bare_requests_cannot_touch_a_delegated_task :: proc(t: ^testing.T) {
	w: World
	world_init(&w, 1)
	defer state_release(&w.s)
	commit(&w, build(&w, FIRST, .Delegate, "builder", 160, "ready"), 100)
	bare := build(&w, FIRST, .Run, "builder", 0, "ready")
	bare.delegation = {}
	canon := request_canonical(&bare, context.temp_allocator)
	sig: Signature
	ed25519.sign(&w.keys[WORKER], canon, sig[:])
	testing.expect_value(t, handover_apply(&w.s, w.s.version, bare, sig).reason, Reason.Managed_Task)
}

// The concrete vectors of proofs/Delegation.lean against the public decision.
@(test)
lean_vectors_match_the_production_transition :: proc(t: ^testing.T) {
	w: World
	world_init(&w, 1)
	defer state_release(&w.s)
	commit(&w, build(&w, FIRST, .Delegate, "builder", 160, "ready"), 100)
	claim := build(&w, FIRST, .Run, "builder", 0, "ready")
	version := w.s.version
	testing.expect_value(t, commit(&w, claim, 160).reason, Reason.Lease_Expired)
	testing.expect_value(t, w.s.version, version)
	testing.expect_value(t, commit(&w, claim, 159).reason, Reason.None)
	testing.expect_value(t, commit(&w, build(&w, FIRST, .Run, "builder", 0, "ready"), 159).reason, Reason.Illegal_Transition)

	other: World
	world_init(&other, 1)
	defer state_release(&other.s)
	commit(&other, build(&other, FIRST, .Delegate, "builder", 160, "ready"), 100)
	old := build(&other, FIRST, .Run, "builder", 0, "ready")
	testing.expect_value(t, commit(&other, build(&other, FIRST, .Resume, "builder", 260), 160).reason, Reason.None)
	version = other.s.version
	testing.expect(t, commit(&other, old, 161).reason != .None)
	testing.expect_value(t, other.s.version, version)
}

@(test)
clock_and_ttl_limits_are_exact :: proc(t: ^testing.T) {
	w: World
	world_init(&w, 1)
	defer state_release(&w.s)
	version := w.s.version
	testing.expect_value(t, commit(&w, build(&w, FIRST, .Delegate, "builder", 160, "ready"), 0).reason, Reason.Invalid)
	testing.expect_value(t, commit(&w, build(&w, FIRST, .Delegate, "builder", 100, "ready"), 100).reason, Reason.Invalid)
	testing.expect_value(t, commit(&w, build(&w, FIRST, .Delegate, "builder", 101 + MAX_TTL, "ready"), 100).reason, Reason.Invalid)
	testing.expect_value(t, w.s.version, version)
	testing.expect_value(t, commit(&w, build(&w, FIRST, .Delegate, "builder", 100 + MAX_TTL, "ready"), 100).reason, Reason.None)
}

@(test)
committed_entries_do_not_borrow_request_bytes :: proc(t: ^testing.T) {
	w: World
	world_init(&w, 1)
	defer state_release(&w.s)
	buf: [5]u8
	copy(buf[:], "ready")
	req := build(&w, FIRST, .Delegate, "builder", 160, string(buf[:]))
	testing.expect_value(t, commit(&w, req, 100).reason, Reason.None)
	buf = {}
	input, ok := delegation_input(&w.s, FIRST)
	testing.expect(t, ok && string(input) == "ready")
	testing.expect_value(t, handover_validate(&w.s), Reason.None)
}

@(test)
a_full_history_refuses_without_a_change :: proc(t: ^testing.T) {
	w: World
	world_init(&w, 1)
	defer state_release(&w.s)
	commit(&w, build(&w, FIRST, .Delegate, "builder", 160, "ready"), 100)
	for i in 1 ..< MAX_HISTORY {
		at := u64(100 + i)
		req := build(&w, FIRST, .Renew, "builder", at + MAX_TTL)
		req.delegation.id = {}
		req.delegation.id[0], req.delegation.id[1], req.delegation.id[2] = u8(i), u8(i >> 8), 1
		r := commit(&w, req, at)
		free_all(context.temp_allocator)
		if r.reason != .None {
			testing.expectf(t, false, "renewal %d refused %v", i, r.reason)
			return
		}
	}
	testing.expect_value(t, len(w.s.handover.log), MAX_HISTORY)
	version := w.s.version
	at := u64(100 + MAX_HISTORY)
	over := build(&w, FIRST, .Renew, "builder", at + MAX_TTL)
	over.delegation.id[2] = 2
	testing.expect_value(t, commit(&w, over, at).reason, Reason.Table_Full)
	testing.expect_value(t, w.s.version, version)
}

@(test)
proposal_resolves_once_and_only_approval_continues :: proc(t: ^testing.T) {
	pending := Proposal_Record{status = .Pending, created_at = 1000}
	approved := proposal_decide(true, pending, .Approve, 1001)
	testing.expect_value(t, approved, Proposal_Outcome{next_status = .Approved, enqueue_continuation = true, issue_token = true, decided_at = 1001})
	rejected := proposal_decide(true, pending, .Reject, 1001)
	testing.expect_value(t, rejected, Proposal_Outcome{next_status = .Rejected, decided_at = 1001})
	for status in ([]Proposal_Status{.Approved, .Rejected, .Expired}) {
		for decision in Proposal_Decision {
			again := proposal_decide(true, Proposal_Record{status = status, created_at = 1000}, decision, 1001)
			testing.expect_value(t, again, Proposal_Outcome{err = .Already_Decided, next_status = status})
		}
	}
	testing.expect_value(t, proposal_decide(false, pending, .Approve, 1001), Proposal_Outcome{err = .Not_Found})
}

@(test)
proposal_expiry_is_inclusive_and_id_grammar_is_closed :: proc(t: ^testing.T) {
	pending := Proposal_Record{status = .Pending, created_at = 1000}
	testing.expect_value(t, proposal_decide(true, pending, .Approve, 1000 + PROPOSAL_EXPIRY_SECONDS - 1).err, Proposal_Error.None)
	late := proposal_decide(true, pending, .Approve, 1000 + PROPOSAL_EXPIRY_SECONDS)
	testing.expect_value(t, late, Proposal_Outcome{err = .Expired, next_status = .Expired, decided_at = 1000 + PROPOSAL_EXPIRY_SECONDS})
	// A clock behind the creation time never expires a proposal.
	testing.expect_value(t, proposal_decide(true, pending, .Approve, 1).err, Proposal_Error.None)
	for id in ([]string{"p", "prop-1_a.b:c", "-x"}) {testing.expectf(t, proposal_id_valid(id), "%q refused", id)}
	long: [MAX_PROPOSAL_ID + 1]u8
	for &c in long {c = 'a'}
	testing.expect(t, proposal_id_valid(string(long[:MAX_PROPOSAL_ID])))
	for id in ([]string{"", "--reject", "a b", "a/b", "a\x00b", "a\nb", "é", string(long[:])}) {
		testing.expectf(t, !proposal_id_valid(id), "%q admitted", id)
	}
	testing.expect_value(t, route_action(.Approve), Action.None)
	testing.expect_value(t, u8(Route.Approve), u8(Route.Reopen) + 1)
}
