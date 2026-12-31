package taskcommand

// Typed decoding of the historical records. A decoded record holds only the
// known fields in the historical Rust field order, so it can be printed,
// compared and read without trusting unknown or ill-typed members.

import "core:mem"

Record_Type :: enum u8 {
	// Scalars and lists.
	Text,
	Name, // a non-empty identifier
	Texts,
	Names,
	Unsigned,
	Flag,
	Sorted, // any value, object keys sorted
	Task_State,
	Violation,
	Isolation,
	Gate_Decision,
	Producer,
	Decision_Kind_Name,
	Sink_Kind,
	// Task records.
	Task,
	Plan,
	Workflow_Reference,
	Temporary_Workflow,
	Context_Binding,
	Completion,
	Gate_Declaration,
	Gate_Declarations,
	Verification,
	Verifications,
	Criterion,
	Criteria,
	Guard,
	Inactivity,
	Convergence,
	Budget,
	Lease,
	Handover_Policy,
	Checkpoint,
	Sink,
	Sinks,
	Publish,
	Director,
	Deterministic,
	Escalation,
	Trigger,
	Owner,
	// Attempt evidence and ledger records.
	Gate_Result,
	Gate_Results,
	Compact_Gate,
	Severity_Counts,
	Blocking_Finding,
	Blocking_Findings,
	Residual_Risk,
	Residual_Risks,
	Decision,
	Decision_Kind,
}

@(private = "file")
Presence :: enum u8 {
	Required,
	Optional, // absent or null is left out
	Nullable, // absent or null is written as null
	Defaulted, // may be absent but not null
}

@(private = "file")
Field :: struct {
	name:     string,
	type:     Record_Type,
	presence: Presence,
}

@(private = "file")
TASK_FIELDS := [?]Field{
	{"id", .Name, .Required}, {"intentId", .Name, .Required}, {"parentId", .Name, .Optional},
	{"dependsOn", .Names, .Required}, {"title", .Text, .Required}, {"instruction", .Text, .Required},
	{"plan", .Plan, .Optional}, {"context", .Context_Binding, .Optional}, {"completion", .Completion, .Required},
	{"guard", .Guard, .Required}, {"director", .Director, .Required}, {"trigger", .Trigger, .Required},
	{"owner", .Owner, .Optional}, {"state", .Task_State, .Required}, {"version", .Unsigned, .Required},
	{"fence", .Unsigned, .Required},
}
@(private = "file")
PLAN_WORKFLOW_FIELDS := [?]Field{{"kind", .Text, .Required}, {"workflow", .Workflow_Reference, .Required}}
@(private = "file")
PLAN_TEMPORARY_FIELDS := [?]Field{{"kind", .Text, .Required}, {"temporaryWorkflow", .Temporary_Workflow, .Required}}
@(private = "file")
WORKFLOW_FIELDS := [?]Field{{"name", .Text, .Required}, {"scope", .Text, .Optional}, {"workflowDefinitionDir", .Text, .Optional}}
@(private = "file")
TEMPORARY_FIELDS := [?]Field{{"name", .Text, .Required}, {"definition", .Sorted, .Required}}
// The historical enum renamed variants only, so these members are snake case.
@(private = "file")
REPOSITORY_FIELDS := [?]Field{
	{"kind", .Text, .Required}, {"root", .Text, .Required}, {"base_revision", .Text, .Nullable},
	{"isolation", .Isolation, .Required}, {"write_scopes", .Texts, .Required},
}
@(private = "file")
COMPLETION_FIELDS := [?]Field{
	{"gates", .Gate_Declarations, .Required}, {"verification", .Verifications, .Required},
	{"acceptance", .Criteria, .Required}, {"requiresHumanAccept", .Flag, .Required},
}
@(private = "file")
GATE_DECLARATION_FIELDS := [?]Field{{"id", .Text, .Required}, {"stepId", .Text, .Required}, {"required", .Flag, .Required}}
@(private = "file")
VERIFICATION_FIELDS := [?]Field{{"name", .Text, .Required}, {"command", .Text, .Optional}}
@(private = "file")
CRITERION_FIELDS := [?]Field{{"id", .Text, .Required}, {"statement", .Text, .Required}, {"gateIds", .Texts, .Required}}
@(private = "file")
GUARD_FIELDS := [?]Field{
	{"inactivity", .Inactivity, .Optional}, {"convergence", .Convergence, .Optional}, {"budget", .Budget, .Optional},
	{"onViolation", .Violation, .Required}, {"lease", .Lease, .Optional}, {"handover", .Handover_Policy, .Optional},
}
@(private = "file")
INACTIVITY_FIELDS := [?]Field{
	{"stallTimeoutMs", .Unsigned, .Required}, {"monitorIntervalMs", .Unsigned, .Required},
	{"heartbeatBackends", .Texts, .Required},
}
@(private = "file")
CONVERGENCE_FIELDS := [?]Field{{"maxGateVisits", .Unsigned, .Nullable}, {"maxRepeatedFindingRounds", .Unsigned, .Nullable}}
@(private = "file")
BUDGET_FIELDS := [?]Field{
	{"maxAttempts", .Unsigned, .Nullable}, {"maxTotalTokens", .Unsigned, .Nullable},
	{"maxWallClockMs", .Unsigned, .Nullable}, {"maxProposals", .Unsigned, .Nullable},
}
@(private = "file")
LEASE_FIELDS := [?]Field{{"ttlMs", .Unsigned, .Required}, {"heartbeatMs", .Unsigned, .Required}}
@(private = "file")
HANDOVER_FIELDS := [?]Field{
	{"onWaitSignal", .Flag, .Required}, {"checkpoint", .Checkpoint, .Required}, {"sinks", .Sinks, .Required},
	{"publish", .Publish, .Required},
}
@(private = "file")
KIND_FIELDS := [?]Field{{"kind", .Text, .Required}}
@(private = "file")
EVERY_FIELDS := [?]Field{{"kind", .Text, .Required}, {"intervalMs", .Unsigned, .Required}}
@(private = "file")
SINK_FIELDS := [?]Field{{"kind", .Sink_Kind, .Required}, {"remote", .Text, .Optional}, {"path", .Text, .Optional}, {"command", .Texts, .Optional}}
@(private = "file")
PUBLISH_FIELDS := [?]Field{
	{"remote", .Text, .Required}, {"branchTemplate", .Text, .Required}, {"branchAllowlist", .Text, .Required},
	{"allowCreateBranch", .Flag, .Required},
}
@(private = "file")
DIRECTOR_FIELDS := [?]Field{
	{"deterministic", .Deterministic, .Required}, {"agentWorkflow", .Workflow_Reference, .Optional},
	{"humanEscalation", .Escalation, .Required},
}
@(private = "file")
DETERMINISTIC_FIELDS := [?]Field{
	{"rerunOnAdapterFailure", .Flag, .Required}, {"rerunOnNodeTimeout", .Flag, .Required},
	{"rerunOnInactivity", .Flag, .Required}, {"recoverOnGateRejection", .Flag, .Required},
	{"handoverOnInactivity", .Flag, .Required},
}
@(private = "file")
ESCALATION_FIELDS := [?]Field{{"escalateOnGuardViolation", .Flag, .Required}, {"escalateAfterFailedAttempts", .Unsigned, .Optional}}
@(private = "file")
SCHEDULE_FIELDS := [?]Field{{"kind", .Text, .Required}, {"cron", .Text, .Required}, {"timezone", .Text, .Optional}}
@(private = "file")
EVENT_FIELDS := [?]Field{{"kind", .Text, .Required}, {"bindingId", .Text, .Required}}
@(private = "file")
OWNER_FIELDS := [?]Field{{"identity", .Text, .Required}, {"lane", .Text, .Optional}}
@(private = "file")
GATE_RESULT_FIELDS := [?]Field{
	{"gateId", .Text, .Defaulted}, {"stepId", .Text, .Defaulted}, {"stepExecutionId", .Text, .Defaulted},
	{"decision", .Gate_Decision, .Required}, {"severityCounts", .Severity_Counts, .Required},
	{"blockingFindings", .Blocking_Findings, .Required}, {"evidenceRefs", .Texts, .Defaulted},
	{"rerunPolicy", .Text, .Optional}, {"residualRisks", .Residual_Risks, .Required},
	{"acceptedAt", .Text, .Optional}, {"diagnostics", .Texts, .Required},
}
@(private = "file")
COMPACT_GATE_FIELDS := [?]Field{
	{"gateId", .Text, .Required}, {"stepId", .Text, .Required}, {"stepExecutionId", .Text, .Required},
	{"decision", .Gate_Decision, .Required}, {"blockingFindingCount", .Unsigned, .Required},
}
@(private = "file")
SEVERITY_FIELDS := [?]Field{
	{"high", .Unsigned, .Required}, {"medium", .Unsigned, .Required}, {"low", .Unsigned, .Required},
	{"informational", .Unsigned, .Defaulted},
}
@(private = "file")
BLOCKING_FIELDS := [?]Field{
	{"id", .Text, .Required}, {"severity", .Text, .Required}, {"filePath", .Text, .Optional},
	{"line", .Unsigned, .Optional}, {"message", .Text, .Required}, {"evidenceRefs", .Texts, .Defaulted},
}
@(private = "file")
RISK_FIELDS := [?]Field{
	{"severity", .Text, .Required}, {"message", .Text, .Required}, {"evidenceRefs", .Texts, .Defaulted},
	{"owner", .Text, .Optional}, {"accepted", .Flag, .Defaulted},
}
@(private = "file")
DECISION_FIELDS := [?]Field{
	{"id", .Name, .Required}, {"task_id", .Name, .Required}, {"attempt_id", .Name, .Optional},
	{"producer", .Producer, .Required}, {"kind", .Decision_Kind, .Required}, {"reason", .Text, .Required},
	{"caused_by", .Texts, .Required}, {"created_at", .Text, .Required},
}
@(private = "file")
DECISION_KIND_FIELDS := [?]Field{{"kind", .Decision_Kind_Name, .Required}}

@(private = "file")
record :: proc(value: Json, fields: []Field, allocator: mem.Allocator) -> (out: Json, ok: bool) {
	if value.kind != .Object || len(value.keys) != len(value.items) {return}
	keys, key_error := make([]string, len(fields), allocator)
	items, item_error := make([]Json, len(fields), allocator)
	if key_error != nil || item_error != nil {return}
	used := 0
	for field in fields {
		item, found := json_get(value, field.name)
		absent := !found || item.kind == .Null
		switch field.presence {
		case .Required:
			if !found {return}
		case .Optional:
			if absent {continue}
		case .Nullable:
			if absent {
				keys[used] = field.name
				used += 1
				continue
			}
		case .Defaulted:
			if !found {continue}
		}
		items[used] = decode_record(item, field.type, allocator) or_return
		keys[used] = field.name
		used += 1
	}
	return {kind = .Object, keys = keys[:used], items = items[:used]}, true
}

@(private = "file")
list :: proc(value: Json, type: Record_Type, allocator: mem.Allocator) -> (out: Json, ok: bool) {
	if value.kind != .Array {return}
	items, err := make([]Json, len(value.items), allocator)
	if err != nil {return}
	for item, i in value.items {
		items[i] = decode_record(item, type, allocator) or_return
	}
	return {kind = .Array, items = items}, true
}

@(private = "file")
one_of :: proc(value: Json, names: ..string) -> (Json, bool) {
	if value.kind != .String {return {}, false}
	for name in names {
		if value.text == name {return value, true}
	}
	return {}, false
}

@(private = "file")
decision_payload_valid :: proc(value: Json, name: string) -> bool {
	switch name {
	case "rerun", "recover":
		keys := [2]string{"from_step_id", "fromStepId"} if name == "rerun" else [2]string{"from_gate_id", "fromGateId"}
		for key in keys {
			if item, found := json_get(value, key); found && item.kind != .Null && item.kind != .String {return false}
		}
	case "replan":
		_, valid := json_string(value, "instruction")
		return valid
	case "wait":
		wait, _ := json_get(value, "wait")
		kind, _ := json_string(wait, "kind")
		if kind == "human" {return true}
		_, reason := json_string(wait, "reason")
		return kind == "other" && reason
	case "proposeWorkflowChange":
		_, present := json_get(value, "proposal")
		return present
	case "reject":
		_, valid := json_string(value, "reason")
		return valid
	case "stop":
		_, valid := json_string(value, "violation")
		return valid
	case "handover":
		_, valid := json_string(value, "handover_reason")
		return valid
	case "answer":
		handover, _ := json_string(value, "handover_id")
		_, question := json_string(value, "question_id")
		_, answer := json_get(value, "answer")
		return handover != "" && question && answer
	case "takeover":
		handover, _ := json_string(value, "handover_id")
		placement, _ := json_get(value, "placement")
		kind, _ := json_string(placement, "kind")
		_, host := json_string(placement, "host_id")
		return handover != "" && (kind == "local" || (kind == "worker" && host))
	}
	return true
}

@(private = "file")
unsigned :: proc(value: Json) -> (Json, bool) {
	if value.kind != .Number {return {}, false}
	_, ok := version_of(value.text)
	// The historical integer type takes neither a sign nor a fraction.
	return value, ok && len(value.text) != 0 && value.text[0] != '+' && value.text[0] != '-'
}

// allocator should be an arena. ok is false for a missing required field, a
// wrong type or an unknown enum value.
decode_record :: proc(value: Json, type: Record_Type, allocator := context.allocator) -> (out: Json, ok: bool) {
	switch type {
	case .Text: return value, value.kind == .String
	case .Name: return value, value.kind == .String && value.text != ""
	case .Texts: return list(value, .Text, allocator)
	case .Names: return list(value, .Name, allocator)
	case .Unsigned: return unsigned(value)
	case .Flag: return value, value.kind == .Bool
	case .Sorted: return json_parse(json_text(value, true, allocator), allocator)
	case .Task_State:
		return one_of(value, "draft", "ready", "scheduled", "waiting", "running", "verifying", "needsDecision", "succeeded", "failed", "cancelled", "superseded")
	case .Violation: return one_of(value, "fail", "warn", "askDirector")
	case .Isolation: return one_of(value, "shared", "worktree")
	case .Gate_Decision:
		out = one_of(value, "accepted", "rejected", "needs_work", "needsWork", "skipped") or_return
		if out.text == "needsWork" {out.text = "needs_work"}
		return out, true
	case .Producer: return one_of(value, "system", "deterministicDirector", "agentDirector", "human")
	case .Decision_Kind_Name:
		return one_of(value, "start", "resume", "rerun", "recover", "replan", "wait", "proposeWorkflowChange", "accept", "reject", "cancel", "stop", "handover", "answer", "takeover")
	case .Sink_Kind: return one_of(value, "store", "gitRef", "file", "command")
	case .Task: return record(value, TASK_FIELDS[:], allocator)
	case .Plan:
		kind, _ := json_string(value, "kind")
		switch kind {
		case "workflow": return record(value, PLAN_WORKFLOW_FIELDS[:], allocator)
		case "temporaryWorkflow": return record(value, PLAN_TEMPORARY_FIELDS[:], allocator)
		}
	case .Workflow_Reference: return record(value, WORKFLOW_FIELDS[:], allocator)
	case .Temporary_Workflow: return record(value, TEMPORARY_FIELDS[:], allocator)
	case .Context_Binding:
		if kind, _ := json_string(value, "kind"); kind == "repository" {return record(value, REPOSITORY_FIELDS[:], allocator)}
	case .Completion: return record(value, COMPLETION_FIELDS[:], allocator)
	case .Gate_Declaration: return record(value, GATE_DECLARATION_FIELDS[:], allocator)
	case .Gate_Declarations: return list(value, .Gate_Declaration, allocator)
	case .Verification: return record(value, VERIFICATION_FIELDS[:], allocator)
	case .Verifications: return list(value, .Verification, allocator)
	case .Criterion: return record(value, CRITERION_FIELDS[:], allocator)
	case .Criteria: return list(value, .Criterion, allocator)
	case .Guard: return record(value, GUARD_FIELDS[:], allocator)
	case .Inactivity: return record(value, INACTIVITY_FIELDS[:], allocator)
	case .Convergence: return record(value, CONVERGENCE_FIELDS[:], allocator)
	case .Budget: return record(value, BUDGET_FIELDS[:], allocator)
	case .Lease: return record(value, LEASE_FIELDS[:], allocator)
	case .Handover_Policy: return record(value, HANDOVER_FIELDS[:], allocator)
	case .Checkpoint:
		kind, _ := json_string(value, "kind")
		switch kind {
		case "none", "stepBoundary": return record(value, KIND_FIELDS[:], allocator)
		case "everyMs": return record(value, EVERY_FIELDS[:], allocator)
		}
	case .Sink: return record(value, SINK_FIELDS[:], allocator)
	case .Sinks: return list(value, .Sink, allocator)
	case .Publish: return record(value, PUBLISH_FIELDS[:], allocator)
	case .Director: return record(value, DIRECTOR_FIELDS[:], allocator)
	case .Deterministic: return record(value, DETERMINISTIC_FIELDS[:], allocator)
	case .Escalation: return record(value, ESCALATION_FIELDS[:], allocator)
	case .Trigger:
		kind, _ := json_string(value, "kind")
		switch kind {
		case "manual", "dependency": return record(value, KIND_FIELDS[:], allocator)
		case "schedule": return record(value, SCHEDULE_FIELDS[:], allocator)
		case "event": return record(value, EVENT_FIELDS[:], allocator)
		}
	case .Owner: return record(value, OWNER_FIELDS[:], allocator)
	case .Gate_Result: return record(value, GATE_RESULT_FIELDS[:], allocator)
	case .Gate_Results: return list(value, .Gate_Result, allocator)
	case .Compact_Gate: return record(value, COMPACT_GATE_FIELDS[:], allocator)
	case .Severity_Counts: return record(value, SEVERITY_FIELDS[:], allocator)
	case .Blocking_Finding: return record(value, BLOCKING_FIELDS[:], allocator)
	case .Blocking_Findings: return list(value, .Blocking_Finding, allocator)
	case .Residual_Risk: return record(value, RISK_FIELDS[:], allocator)
	case .Residual_Risks: return list(value, .Residual_Risk, allocator)
	case .Decision: return record(value, DECISION_FIELDS[:], allocator)
	case .Decision_Kind:
		typed := record(value, DECISION_KIND_FIELDS[:], allocator) or_return
		name, _ := json_string(typed, "kind")
		if !decision_payload_valid(value, name) {return {}, false}
		return typed, true
	}
	return
}
