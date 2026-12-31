#+build darwin
package authority

import "core:fmt"
import "core:crypto"
import "core:mem"

import tc "../../../../odin/taskcommand"
import local "../../../../odin/taskreconcile/local"

@(private)
Approval :: struct {
	frozen: local.Run_Successor_Proposal,
	commitment, token: [32]u8,
	ttl, expires: i64,
}

@(private)
WRITER_SOURCE_UNVERIFIED :: "task successor source could not be verified"
@(private)
WRITER_GRANT_UNVERIFIED :: "task successor grant could not be verified"

@(private)
wipe :: proc(slot: ^Approval) {
	mem.zero_explicit(&slot.token, size_of(slot.token))
	slot^ = {}
}

@(private)
clear_approvals :: proc(run: ^Replay) {
	for &slot in run.slots {wipe(&slot)}
}

// The replay embeds the public writer gate. This clock is the gate's supplied
// clock, with all times relative to the fixture's fixed issue instant.
@(private)
approval_time :: proc(i: Input) -> bool {
	return i.wall >= ISSUED && i.wall < i.expiry && i.elapsed >= 0 &&
		i.elapsed < min(i.ttl, 30*SECOND) && i.expiry <= ISSUED + min(i.ttl, 30*SECOND)
}

@(private)
prompt :: proc(run: ^Replay, i: Input) -> (Reply, string) {
	slot := &run.slots[i.actor]
	s := &run.store
	signature := ""
	if !i.signature {
		read: bool
		signature, read = read_report_signature(s)
		if !read || len(signature) != 128 || !corrupt_report_signature(s) {return {}, "present invalid proposal signature"}
	}
	frozen, failure := make_proposal(s, i.actor, DEFAULT_TTL, i.expiry)
	if signature != "" && !set_report_signature(s, signature) {return {}, "restore proposal signature"}
	if failure != "" && failure != WRITER_SOURCE_UNVERIFIED {return {}, failure}
	if !i.signature && failure == "" {return {}, "proposal reader accepted invalid signature"}
	if failure != "" || !tc.custody_can_commit(&run.custody, run.tickets[i.actor]) || !tc.successor_may_reissue(false, run.uncertain) ||
	   !approval_time(i) || !tc.successor_explicit_approval(i.approved, i.binding == "current") {
		return refusal("Approval"), ""
	}
	// A fixture capability belongs to this gate and is never used by the host.
	// The real host's separate native tests exercise issuance and wiping.
	frozen_hash := local.run_successor_commitment(&frozen)
	token: [32]u8
	crypto.rand_bytes(token[:])
	if token == {} {return {}, "generate synthetic approval token"}
	slot^ = {frozen, frozen_hash, token, i.ttl, i.expiry}
	return result("Approved"), ""
}

@(private)
Writer_Gate :: struct {
	run: ^Replay,
	input: Input,
	called, consumed, allowed, final_called, cut_reached: bool,
	presented: [32]u8,
}

@(private)
enter_writer :: proc(data: rawptr, commitment, grant: [32]u8) -> bool {
	gate := cast(^Writer_Gate)data
	gate.called = true
	run, i := gate.run, gate.input
	slot := &run.slots[i.actor]
	if !tc.custody_can_commit(&run.custody, run.tickets[i.actor]) {return false}
	gate.consumed = slot.token != {}
	gate.allowed = gate.consumed && grant == slot.token && commitment == slot.commitment &&
		gate.presented == slot.commitment && i.ttl == slot.ttl && i.expiry == slot.expires && approval_time(i)
	wipe(slot)
	return gate.allowed
}

@(private)
live_writer :: proc(data: rawptr) -> bool {
	gate := cast(^Writer_Gate)data
	gate.final_called = true
	wall = at(gate.input.final_wall)
	i := gate.input
	// Let the native writer reject regressing and expired final clocks.
	live := i.wall <= i.final_wall && i.final_wall < i.expiry
	gate.cut_reached = live && (i.cut == "rollback" || i.cut == "unknown_empty")
	return gate.allowed && !gate.cut_reached
}

@(private)
transfer :: proc(run: ^Replay, i: Input) -> (Reply, string) {
	s, actor := &run.store, i.actor
	if !tc.successor_may_reissue(false, run.uncertain) {return refusal("Inspection_Required"), ""}
	defer wipe(&run.slots[actor])
	wall = at(i.wall)
	slot := &run.slots[actor]
	p := slot.frozen
	if p.ticket == 0 {
		failure: string
		p, failure = make_proposal(s, actor, DEFAULT_TTL, i.expiry)
		if failure == WRITER_SOURCE_UNVERIFIED && run.active != 0 {
			// Reuse the actual verified predecessor of the committed transfer.
			p = run.owners[run.active].successor^
			p.destination, p.attempt, p.claim = SESSIONS[actor], ATTEMPTS[actor], CLAIMS[actor]
			p.ticket, p.slot, p.nonce = u64(actor), actor-1, SESSIONS[actor]
			p.lease_digest = local.run_successor_lease_digest(transmute([]u8)LEASES[actor])
		} else if failure != "" {
			return {}, failure
		}
	}
	p.expires = at(i.expiry)
	request, built := make_request(s, actor)
	if !built {return {}, "prepare writer request"}
	request.launch_token, request.mode = "", .Composed
	request.expected_version, request.ticket, request.slot = p.source.version, p.ticket, p.slot
	request.prepared_task, built = tc.json_parse(p.source.task_payload, s.allocator)
	if !built {return {}, "parse pinned task"}
	request.store, built = local.work_store_identity(s.path, s.allocator)
	if !built {return {}, "read store identity"}
	request.expected_fence = p.source.fence
	presentation := p
	switch i.binding {
	case "current":
	case "store": request.store.file ~= 1
	case "host": p.source.host_pin = "substitute"
	case "source": p.source.session = "substitute"
	case "answer": p.source.decision_payload = "{}"
	case "manifest": p.source.manifest = "[]"
	case "destination":
		p.destination, request.session = "substitute", "substitute"
	case "issuer": p.issuer = "substitute"
	case "instance": p.instance = "substitute"
	case "ticket": p.ticket, request.ticket = 3, 3
	case "slot":
		// Use the other physical slot for the model's distinct slot identity.
		p.slot = run.tickets[3 - actor].slot
		request.slot = p.slot
	case "generation":
		// Native admission derives the generation. The gate can present a
		// different source revision, and delivery checks generation itself.
		presentation.source.version += 1
	case "commitment": presentation.claim = "different commitment"
	case "nonce": p.nonce = "substitute"
	case "lease": request.credential = LEASES[(actor+1)%len(LEASES)]
	case "suffix": presentation.source.remaining = `["last","next"]`
	case "prefixVisits": presentation.source.prefix_visits += 1
	case "suffixVisits": presentation.source.suffix_visits += 1
	case: return {}, "unknown transfer binding"
	}
	gate := Writer_Gate{run = run, input = i, presented = local.run_successor_commitment(&presentation)}
	// Even an unapproved offer reaches the writer with a nonzero unrelated
	// capability. The gate must decide whether the slot owns it.
	grant := slot.token
	if grant == {} {grant[0] = 1}
	// The published owner borrows a stable proposal through settlement.
	proposal, allocation := new(local.Run_Successor_Proposal, s.allocator)
	if allocation != nil {return {}, "allocate stable writer proposal"}
	proposal^ = p
	if !i.signature && !corrupt_report_signature(s) {return {}, "present invalid writer signature"}
	owner, message, disposition := local.run_admit_successor(s.path, request, proposal, grant,
		{&gate, enter_writer, live_writer}, s.allocator)
	if !i.signature && !set_report_signature(s, p.source.report_signature) {return {}, "restore writer signature"}
	if i.wall < ISSUED || i.wall >= i.expiry {
		if disposition != .Rolled_Back || gate.called || message != WRITER_GRANT_UNVERIFIED {
			return {}, "writer did not refuse invalid issue or expiry before the gate"
		}
		return refusal("Writer_Deadline"), ""
	}
	if disposition == .Committed {
		run.owners[actor], run.active = owner, actor
	}
	if !gate.called {
		if disposition != .Rolled_Back || (message != WRITER_SOURCE_UNVERIFIED && message != WRITER_GRANT_UNVERIFIED) {
			return {}, fmt.tprintf("writer pre-gate %v %s", disposition, message)
		}
		if message == WRITER_SOURCE_UNVERIFIED && i.signature && i.binding == "current" {
			spent, ok := read_sql(s, SOURCE_SPENT)
			if !ok {return {}, "read independent source spend"}
			if spent == "1" {return refusal("Writer_Spent"), ""}
		}
		return refusal("Writer_Unverified"), ""
	}
	if !gate.allowed {
		if disposition != .Rolled_Back || message != WRITER_GRANT_UNVERIFIED {
			return {}, fmt.tprintf("writer gate %v %s", disposition, message)
		}
		return {disposition = "Refused", refusal = "Commit_Gate", consumed = gate.consumed}, ""
	}
	if !gate.final_called {return {}, message if message != "" else "writer skipped final gate"}
	if disposition == .Rolled_Back && message != WRITER_GRANT_UNVERIFIED {
		return {}, fmt.tprintf("writer final gate: %s", message)
	}
	if (i.cut == "unknown" && disposition == .Committed) ||
	   (i.cut == "unknown_empty" && gate.cut_reached && disposition == .Rolled_Back) {
		// A caller who loses the writer reply keeps neither a live grant nor
		// execution authority. The durable outcome is read separately.
		if !tc.custody_finish_admission(&run.custody, run.tickets[actor], .Unknown) {
			return {}, "register unknown admission"
		}
		run.uncertain = true
		clear_approvals(run)
		return {disposition = "Unknown", decision = "None", consumed = gate.consumed}, ""
	}
	if disposition == .Rolled_Back {
		if i.cut == "rollback" && gate.cut_reached {
			return {disposition = "Rolled_Back", decision = "None", consumed = gate.consumed}, ""
		}
		return {disposition = "Refused", refusal = "Final_Deadline", decision = "None", consumed = gate.consumed}, ""
	}
	if disposition != .Committed {return {}, fmt.tprintf("unconfirmed writer: %s", message)}
	if !tc.custody_finish_admission(&run.custody, run.tickets[actor], .Committed) {
		return {}, "register confirmed admission"
	}
	return {disposition = "Committed", decision = "None", consumed = gate.consumed}, ""
}
