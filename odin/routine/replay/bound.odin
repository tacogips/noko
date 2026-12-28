package main

import "core:fmt"
import q "../../../vendor/raven/quint-odin"
import routine ".."

BOUND_OPS := [?]string{"none", "create", "issue", "revoke", "cancel", "crash", "advance", "reactivate", "complete", "toggle"}
BOUND_INPUTS := [?]string{"operation", "project", "actor", "revision", "desire", "stored"}
BOUND_FIELDS := [?]string{
	"desire", "project", "grantProject", "grantActor", "grantRevision", "live", "serial",
	"approvedSerial", "phase", "receipt", "attempts", "active", "head", "diagnostic",
}

Bound_Input :: struct {
	operation, actor: string,
	project, revision: i64,
	desire, stored: bool,
}

Bound_Observable :: struct {
	grant_actor, phase, diagnostic: string,
	project, grant_project, grant_revision, serial, approved_serial, attempts, head: i64,
	desire, live, receipt, active: bool,
}

Bound_State :: struct {
	ob: Bound_Observable,
	row: routine.Record,
	// Grant scopes borrow this replay state's fixed buffers, never the trace.
	grant_id, approved_id: [routine.ID_BYTES]u8,
	approved: routine.Completion_Scope,
}

decode_bound_input :: proc(row: q.Record) -> (input: Bound_Input, err: q.Decode_Error) {
	q.require_exact_fields(row, BOUND_INPUTS[:]) or_return
	op := get_str(row, "operation") or_return
	actor := get_str(row, "actor") or_return
	operation, _, known := canonical(BOUND_OPS[:], op)
	principal, _, actor_known := canonical(ACTORS[:2], actor)
	if !known || !actor_known { return input, fault("unknown bound operation or actor") }
	input.operation, input.actor = operation, principal
	input.project = get_int(row, "project") or_return
	input.revision = get_int(row, "revision") or_return
	input.desire = get_bool(row, "desire") or_return
	input.stored = get_bool(row, "stored") or_return
	if input.project < 1 || input.project > 2 || input.revision < 1 || input.revision > 2 {
		return input, fault("bound input out of range")
	}
	return
}

decode_bound_expected :: proc(row: q.Record) -> (out: Bound_Observable, err: q.Decode_Error) {
	q.require_exact_fields(row, BOUND_FIELDS[:]) or_return
	out.desire = get_bool(row, "desire") or_return
	out.project = get_int(row, "project") or_return
	out.grant_project = get_int(row, "grantProject") or_return
	out.grant_actor = get_str(row, "grantActor") or_return
	out.grant_revision = get_int(row, "grantRevision") or_return
	out.live = get_bool(row, "live") or_return
	out.serial = get_int(row, "serial") or_return
	out.approved_serial = get_int(row, "approvedSerial") or_return
	out.phase = get_str(row, "phase") or_return
	out.receipt = get_bool(row, "receipt") or_return
	out.attempts = get_int(row, "attempts") or_return
	out.active = get_bool(row, "active") or_return
	out.head = get_int(row, "head") or_return
	out.diagnostic = get_str(row, "diagnostic") or_return
	return
}

compare_bound :: proc(s, e: Bound_Observable, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "bound.diagnostic", e.diagnostic, s.diagnostic)
	ok = q.check_field(diffs, "bound.desire", e.desire, s.desire) && ok
	ok = q.check_field(diffs, "bound.project", e.project, s.project) && ok
	ok = q.check_field(diffs, "bound.grantProject", e.grant_project, s.grant_project) && ok
	ok = q.check_field(diffs, "bound.grantActor", e.grant_actor, s.grant_actor) && ok
	ok = q.check_field(diffs, "bound.grantRevision", e.grant_revision, s.grant_revision) && ok
	ok = q.check_field(diffs, "bound.live", e.live, s.live) && ok
	ok = q.check_field(diffs, "bound.serial", e.serial, s.serial) && ok
	ok = q.check_field(diffs, "bound.approvedSerial", e.approved_serial, s.approved_serial) && ok
	ok = q.check_field(diffs, "bound.phase", e.phase, s.phase) && ok
	ok = q.check_field(diffs, "bound.receipt", e.receipt, s.receipt) && ok
	ok = q.check_field(diffs, "bound.attempts", e.attempts, s.attempts) && ok
	ok = q.check_field(diffs, "bound.active", e.active, s.active) && ok
	ok = q.check_field(diffs, "bound.head", e.head, s.head) && ok
	return ok
}

BOUND_AUTH := [16]u8{0 = 1}
BOUND_LINK := routine.Link{authority = {0 = 1}, sequence = 1, revision = {0 = 1}, instance = {0 = 1}}
BOUND_DB := routine.File_Identity{1, 50}
BOUND_STORE := routine.Store_Binding{{1, 60}, {1, 61}}
BOUND_REQ :: "00000000000000000000000000000002"

bound_project :: proc "contextless" (number: i64) -> routine.Project_Binding {
	base := 3 * u64(number)
	return {{1, base}, {1, base + 1}, {1, base + 2}}
}

bound_live :: proc(s: ^Bound_State) -> routine.Completion_Scope {
	ob := &s.ob
	if !ob.live { return {} }
	return {
		project = bound_project(ob.grant_project), catalog_db = BOUND_DB, registry = BOUND_STORE,
		owner = ob.grant_actor, target = ID, request = BOUND_REQ, workflow = "example",
		grant_id = string(s.grant_id[:]), expected = ob.grant_revision, authority = BOUND_AUTH, sequence = 1,
	}
}

bound_complete :: proc(s: ^Bound_State, i: Bound_Input) {
	ob := &s.ob
	if ob.receipt && routine.receipt_verdict(true, i.project == ob.project && i.actor == routine.LOCAL_OWNER && i.revision == 1) == .Replay {
		ob.diagnostic = "unknown"
		if routine.completion_can_issue(.Replay) { ob.phase = "fresh" }
		return
	}
	grant := bound_live(s)
	selector := ID
	if ob.serial > 0 { selector = string(s.grant_id[:]) }
	command := routine.Command{
		action = .Complete, mode = .Bound, grant_id = selector,
		target = ID, expected = i.revision, authority = BOUND_AUTH, workflow = "example", sequence = 1,
	}
	project := bound_project(i.project)
	if !routine.authorize_completion(grant, s.row, command, i.actor, BOUND_REQ, project, BOUND_DB, BOUND_STORE) {
		ob.diagnostic = "denied"
		return
	}
	row, err := routine.decide(s.row, true, command, i.actor, ID, 2, nil)
	if err != .None { ob.diagnostic = "denied"; return }
	if !routine.commit_allowed(1, i.stored) { ob.diagnostic = "rollback"; return }
	s.row = row
	ob.receipt, ob.diagnostic, ob.approved_serial = true, "committed", ob.serial
	s.approved_id = s.grant_id
	s.approved = grant
	s.approved.grant_id = string(s.approved_id[:])
	if routine.completion_can_issue(.FreshCommitted) { ob.phase = "fresh" }
}

bound_step :: proc(s: ^Bound_State, i: Bound_Input) {
	ob := &s.ob
	switch i.operation {
	case "create":
		if ob.phase != "empty" { return }
		command := routine.Command{
			action = .Create, name = "routine", task = "fixture", workflow = "example",
			authority = BOUND_AUTH, sequence = 1, step_minutes = 30,
		}
		if i.desire { command.mode, command.binding = .Intent, bound_project(i.project) }
		row, err := routine.decide({}, false, command, routine.LOCAL_OWNER, ID, 1, &BOUND_LINK)
		if err != .None { return }
		s.row = row
		ob.desire, ob.project, ob.phase, ob.diagnostic = row.deactivate, i.project, "pending", "created"
	case "issue":
		ob.live, ob.grant_project, ob.grant_actor, ob.grant_revision = true, i.project, i.actor, i.revision
		ob.serial += 1
		_ = fmt.bprintf(s.grant_id[:], "%032x", ob.serial)
	case "cancel", "crash":
		if i.operation == "cancel" { ob.live = false }
		if ob.phase == "fresh" { ob.phase = "settled" }
	case "revoke":
		ob.live = false
	case "advance":
		ob.head = 2
	case "reactivate":
		ob.active = true
	case "complete":
		bound_complete(s, i)
	case "toggle":
		if ob.phase != "fresh" { return }
		ob.phase, ob.diagnostic = "settled", "failed"
		admission := BOUND_LINK
		admission.sequence = ob.head
		if !ob.active || !routine.may_issue(s.row, s.row, s.approved, bound_live(s),
			bound_project(i.project), BOUND_DB, BOUND_STORE, admission) { return }
		ob.live = false
		ob.attempts += 1
		if i.stored { ob.active, ob.diagnostic = false, "deactivated" }
	}
}
