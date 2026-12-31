#+build darwin
package workhost

import "core:crypto"
import "core:crypto/sha2"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"
import tc "../taskcommand"
import tr "../taskreconcile"
import trl "../taskreconcile/local"

Task_Run_Start_Request :: struct {
	database, task: string,
	supplied: tc.Json,
}

Task_Run_Successor_Request :: struct {
	database, task, source, handover: string,
}

Task_Run_Local_Request :: union {
	Task_Run_Start_Request,
	Task_Run_Successor_Request,
}

// Installed by the trusted composition owner, separately from the request.
// The issuer string and callback context live through host join.
Task_Run_Successor_Decider :: struct {
	data: rawptr,
	issuer: string,
	decide: proc(rawptr, trl.Run_Successor_Proposal, [32]u8) -> Task_Run_Successor_Decision,
}

// The native rendezvous shares the host's original monotonic deadline.
Task_Run_Successor_Rendezvous :: proc(rawptr, trl.Run_Successor_Proposal, [32]u8,
                                     time.Tick, time.Duration) -> Task_Run_Successor_Decision

Task_Run_Successor_Decision :: struct {
	approved: bool,
	commitment: [32]u8,
}

@(private)
Task_Run_Successor_Approval :: struct {
	job: ^Task_Run_Job, // lifetime: the submitter clears the slot before releasing its job
	expected: [32]u8,
}

TASK_SUCCESSOR_DENIED :: "task successor approval refused"

@(private)
task_run_successor_wipe :: proc(approval: ^Task_Run_Successor_Approval) {
	if approval.job != nil {mem.zero_explicit(&approval.job.launch_token, size_of(approval.job.launch_token))}
	approval^ = {}
}

@(private = "file")
task_run_capability_commitment :: proc(capability: []u8, proposal: [32]u8) -> (digest: [32]u8) {
	h: sha2.Context_256
	defer mem.zero_explicit(&h, size_of(h))
	sha2.init_256(&h)
	domain := "noko.work.successor.capability.v1"
	sha2.update(&h, transmute([]u8)domain)
	frozen := proposal
	sha2.update(&h, frozen[:])
	sha2.update(&h, capability)
	sha2.final(&h, digest[:])
	return
}

@(private)
task_run_successor_expired :: proc(job: ^Task_Run_Job) -> bool {
	now := task_run_now()
	p := &job.proposal
	elapsed := time.tick_since(job.approval_started)
	return elapsed < 0 || elapsed >= job.approval_window ||
		tr.before(now, p.issued) || !tr.before(now, p.expires)
}

task_run_prepare_successor :: proc(host: ^Task_Run_Host, request: Task_Run_Successor_Request,
                                    ticket: tc.Custody_Ticket, job: ^Task_Run_Job, arena: mem.Allocator) -> string {
	owner := host.decider
	if host.mode != .Composed || (owner.decide == nil && host.rendezvous == nil) || owner.issuer == "" {return TASK_SUCCESSOR_DENIED}
	task, task_error := strings.clone(request.task, arena)
	session, session_error := strings.clone(request.source, arena)
	handover, handover_error := strings.clone(request.handover, arena)
	if task_error != nil || session_error != nil || handover_error != nil {return TASK_SUCCESSOR_DENIED}
	source, failure := trl.run_successor_source(request.database, task, session, handover, arena)
	if failure != "" {return failure}
	if job.admission.store != {} &&
	   (source.version != job.admission.version || source.fence != job.admission.fence) {return TASK_SUCCESSOR_DENIED}
	if !task_run_admission_live(job) {return TASK_SUCCESSOR_DENIED}
	supplied, parsed := tc.json_parse(source.task_payload, arena)
	if !parsed {return TASK_SUCCESSOR_DENIED}
	if failed := task_run_host_prepare(host, request.database, task, supplied, ticket, job, arena, successor = true); failed != "" {
		return failed
	}

	if failed := trl.run_successor_validate_plan(job.run.database, job.request, source, arena); failed != "" {
		return failed
	}
	flow := job.run.plan[source.workflow].workflow
	entry := tc.step_index(flow, source.resume)
	steps, steps_valid := tc.json_parse(source.remaining, arena)
	variables, variables_valid := tc.json_parse(source.variables, arena)
	if entry <= 0 || !steps_valid || steps.kind != .Array || len(steps.items) != source.suffix_visits ||
	   !variables_valid || variables.kind != .Object {return TASK_SUCCESSOR_DENIED}
	// Restored variables are owned by the job. The answer is approval evidence
	// for this cursor, and does not participate in variable reconstruction.
	restored_keys, key_error := make([dynamic]string, len(variables.keys), arena)
	restored_items, value_error := make([dynamic]tc.Json, len(variables.items), arena)
	if key_error != nil || value_error != nil {return TASK_SUCCESSOR_DENIED}
	copy(restored_keys[:], variables.keys)
	copy(restored_items[:], variables.items)
	job.variables = {keys = restored_keys, items = restored_items}
	job.run.entry, job.run.visits, job.run.suffix = entry, source.prefix_visits, steps.items
	nonce, generated := task_run_fresh_id("nonce-", arena)
	instance, instance_error := strings.clone(string(host.instance[:]), arena)
	if !generated || instance_error != nil {return TASK_SUCCESSOR_DENIED}
	job.approval_started = time.tick_now()
	job.approval_window = min(30 * time.Second, time.Duration(job.run.policy.ttl_nanos))
	now := task_run_now()
	nanos := now.seconds * 1_000_000_000 + i64(now.nanos)
	if nanos < 0 || nanos > max(i64) - i64(job.approval_window) {return TASK_SUCCESSOR_DENIED}
	job.proposal = {
		source = source, destination = job.request.session, attempt = job.request.attempt, claim = job.request.claim,
		issuer = owner.issuer, instance = instance, nonce = nonce, pid = i64(posix.getpid()),
		ttl_nanos = job.request.ttl_nanos, heartbeat_nanos = job.request.heartbeat_nanos,
		ticket = ticket.id, slot = ticket.slot, issued = now,
		expires = tr.from_unix_nanos(nanos + i64(job.approval_window)),
		lease_digest = trl.run_successor_lease_digest(job.credential[:]),
	}
	job.commitment = trl.run_successor_commitment(&job.proposal)
	decision: Task_Run_Successor_Decision
	if host.rendezvous != nil {
		decision = host.rendezvous(owner.data, job.proposal, job.commitment, job.approval_started, job.approval_window)
	} else {
		decision = owner.decide(owner.data, job.proposal, job.commitment)
	}
	if !tc.successor_explicit_approval(decision.approved, decision.commitment == job.commitment) {return TASK_SUCCESSOR_DENIED}

	sync.mutex_lock(&host.state)
	defer sync.mutex_unlock(&host.state)
	if host.closing || !tc.custody_can_commit(&host.custody, ticket) || task_run_successor_expired(job) {
		return TASK_SUCCESSOR_DENIED
	}
	crypto.rand_bytes(job.launch_token[:])
	if crypto.is_zero_constant_time(job.launch_token[:]) == 1 {return TASK_SUCCESSOR_DENIED}
	job.grant = task_run_capability_commitment(job.launch_token[:], job.commitment)
	host.slots[ticket.slot].approval = {job, job.grant}
	sync.cond_broadcast(&host.changed)
	return ""
}

@(private)
task_run_enter_successor_commit :: proc(data: rawptr, proposal, grant: [32]u8) -> bool {
	gate := cast(^Task_Run_Commit)data
	host := gate.host
	sync.mutex_lock(&host.admission)
	if !task_run_admission_live(gate.job) {
		sync.mutex_unlock(&host.admission)
		return false
	}
	sync.mutex_lock(&host.state)
	allowed := false
	if !host.closing && tc.custody_can_commit(&host.custody, gate.ticket) {
		approval := &host.slots[gate.ticket.slot].approval
		job := approval.job
		if job != nil && !task_run_successor_expired(job) && job.commitment == proposal &&
		   job.proposal.issuer == host.decider.issuer && job.proposal.instance == string(host.instance[:]) &&
		   job.proposal.ticket == gate.ticket.id && job.proposal.slot == gate.ticket.slot {
			actual := task_run_capability_commitment(job.launch_token[:], proposal)
			given := grant
			allowed = crypto.compare_constant_time(approval.expected[:], given[:]) == 1 &&
				crypto.compare_constant_time(approval.expected[:], actual[:]) == 1
		}
		task_run_successor_wipe(approval)
	}
	sync.mutex_unlock(&host.state)
	if !allowed {sync.mutex_unlock(&host.admission)}
	gate.held = allowed
	return allowed
}

@(private)
task_run_successor_commit_live :: proc(data: rawptr) -> bool {
	gate := cast(^Task_Run_Commit)data
	return gate.held && task_run_admission_live(gate.job) && !task_run_successor_expired(gate.job)
}
