package taskcommand

// Verification of a claimed continuation packet against the historical closed
// envelope, the stored task guard and the admitted workflow graph. The caller
// has already verified the canonical packet digest.

import "core:mem"
import "core:strings"

@(private = "file")
TIMEOUT_MARKER :: "_nokoWorkDefaultTimeout"
@(private = "file")
TIMEOUT_VALUE :: `{"version":1,"mode":"none"}`
@(private = "file")
TIMEOUT_CLASS :: `{"source":"claimedWorkHost","class":"workDefaultTimeout"}`

@(private = "file")
keys_within :: proc(value: Json, allowed: ..string) -> bool {
	if value.kind != .Object {return false}
	outer: for key in value.keys {
		for name in allowed {
			if key == name {continue outer}
		}
		return false
	}
	return true
}

@(private = "file")
literal :: proc(value: Json, text: string, allocator: mem.Allocator) -> bool {
	want, ok := json_parse(text, allocator)
	return ok && json_text(value, true, allocator) == json_text(want, true, allocator)
}

// Only an empty state with the host's own default timeout marker is supported.
@(private = "file")
classified :: proc(contract: Json, allocator: mem.Allocator) -> bool {
	if variables, found := json_get(contract, "variables"); found && (variables.kind != .Object || len(variables.keys) != 0) {
		return false
	}
	metadata, found := json_get(contract, "metadata")
	if found && metadata.kind != .Object {return false}
	classes := strings.builder_make(allocator)
	strings.write_string(&classes, `{"schema":1,"metadata":{`)
	for key, i in metadata.keys {
		if key != TIMEOUT_MARKER || !literal(metadata.items[i], TIMEOUT_VALUE, allocator) {return false}
		json_write_string(&classes, key)
		strings.write_byte(&classes, ':')
		strings.write_string(&classes, TIMEOUT_CLASS)
	}
	strings.write_string(&classes, "}}")
	stored := json_get(contract, "continuation") or_return
	return literal(stored, strings.to_string(classes), allocator)
}

@(private = "file")
blank :: proc(value: Json, key: string) -> bool {
	text, found := json_string(value, key)
	return !found || strings.trim_space(text) == ""
}

// The restricted workflow-authored handover envelope.
@(private = "file")
authored_reason_ok :: proc(kind: string, reason: Json) -> bool {
	switch kind {
	case "userInputRequired":
		question := json_get(reason, "question") or_return
		if question.kind != .Object || blank(question, "id") || blank(question, "text") {return false}
		if options, found := json_get(question, "options"); found {
			if options.kind != .Array {return false}
			for option in options.items {
				_ = json_string(option, "id") or_return
				_ = json_string(option, "label") or_return
				if description, given := json_get(option, "description"); given && description.kind != .String {return false}
			}
		}
		for key in ([]string{"answerSchema", "defaultAnswer"}) {
			if item, found := json_get(question, key); found && item.kind != .Object {return false}
		}
		if impact, found := json_get(question, "impact"); found && impact.kind != .String {return false}
		return true
	case "userPresenceRequired":
		presence := json_get(reason, "presence") or_return
		_ = json_string(presence, "instructions") or_return
		traits := json_get(presence, "traits") or_return
		if traits.kind != .Array || len(traits.items) == 0 {return false}
		for trait in traits.items {
			if trait.kind != .String {return false}
			switch trait.text {
			case "userReachable", "interactive", "tccApproved", "hardwareKey", "gui":
			case: return false
			}
		}
		return true
	}
	return false
}

@(private = "file")
reason_ok :: proc(root: Json, resume: string, allocator: mem.Allocator) -> bool {
	reason := json_get(root, "reason") or_return
	note, noted := json_get(root, "progressNote")
	fixed := literal(reason, `{"kind":"operatorMove","message":"Work continuation requested"}`, allocator) ||
		literal(reason, `{"kind":"operatorMove"}`, allocator) || literal(reason, `{"kind":"inactivity"}`, allocator)
	if fixed {return !noted}
	kind := json_string(reason, "kind") or_return
	if len(reason.keys) != 2 || strings.trim_space(resume) == "" {return false}
	if noted && (note.kind != .String || len(note.text) > 8192) {return false}
	return authored_reason_ok(kind, reason)
}

// The closed envelope of a staged continuation packet.
continuation_packet_ok :: proc(root: Json, allocator := context.allocator) -> bool {
	contract := json_get(root, "contract") or_return
	if !classified(contract, allocator) {return false}
	policy := json_get(contract, "guardPolicy") or_return
	guard := decode_record(policy, .Guard, allocator) or_return
	if _, handover := json_get(guard, "handover"); handover {return false}
	if inactivity, watched := json_get(guard, "inactivity"); watched {
		backends, _ := json_get(inactivity, "heartbeatBackends")
		if len(backends.items) != 0 {return false}
	}
	if json_text(guard, true, allocator) != json_text(policy, true, allocator) {return false}
	if !keys_within(contract, "guardPolicy", "resumeStepId", "variables", "metadata", "remainingSteps", "continuation") {return false}
	if !keys_within(root, "version", "contract", "sinks", "digest", "id", "taskId", "intentId", "fromAttemptId", "fromSessionId", "generation", "createdAt", "reason", "workflow", "progressNote") {
		return false
	}
	sinks := json_get(root, "sinks") or_return
	if sinks.kind != .Array || len(sinks.items) != 0 {return false}
	workflow := json_get(root, "workflow") or_return
	if workflow.kind != .Object || len(workflow.keys) != 1 {return false}
	_ = json_string(workflow, "workflowId") or_return
	resume, _ := json_string(contract, "resumeStepId")
	return reason_ok(root, resume, allocator)
}

// The stored task still has exactly the guard the packet was sealed under.
continuation_guard_matches :: proc(task, root: Json, allocator := context.allocator) -> bool {
	contract := json_get(root, "contract") or_return
	policy := json_get(contract, "guardPolicy") or_return
	guard := json_get(task, "guard") or_return
	return json_text(guard, true, allocator) == json_text(policy, true, allocator)
}

@(private = "file")
Edge :: struct {
	from, to: string,
}

@(private = "file")
step_name :: proc(value: Json, key: string) -> (string, bool) {
	name, found := json_string(value, key)
	return name, found && name != ""
}

// The local and in-workflow fanout successors of every step, in declaration order.
@(private = "file")
materialize :: proc(authored: Json, allocator: mem.Allocator) -> (steps: []string, edges: []Edge, ok: bool) {
	names := make([dynamic]string, allocator)
	links := make([dynamic]Edge, allocator)
	if declared, found := json_get(authored, "transitions"); found {
		if declared.kind != .Array {return}
		for transition in declared.items {
			from := step_name(transition, "fromStepId") or_return
			target := json_get(transition, "target") or_return
			switch kind := json_string(target, "kind") or_return; kind {
			case "local":
				to := step_name(target, "toStepId") or_return
				append(&links, Edge{from, to})
			case "fanout":
				if external, given := json_get(target, "externalWorkflowId"); given && external.kind != .Null {continue}
				to := step_name(target, "targetStepId") or_return
				join := step_name(target, "joinStepId") or_return
				append(&links, Edge{from, to}, Edge{from, join})
			case "crossWorkflow", "dynamicWorkflow":
			case: return
			}
		}
	}
	rows, stepped := json_get(authored, "steps")
	if !stepped || rows.kind == .Null {
		nodes := json_get(authored, "nodes") or_return
		for node in nodes.items {
			id := step_name(node, "id") or_return
			append(&names, id)
		}
		return names[:], links[:], true
	}
	if rows.kind != .Array {return}
	for row in rows.items {
		id := step_name(row, "id") or_return
		_ = step_name(row, "nodeId") or_return
		append(&names, id)
		local := json_get(row, "transitions") or_continue
		if local.kind != .Array {return}
		for transition in local.items {
			if !keys_within(transition, "toStepId", "toWorkflowId", "resumeStepId", "label", "condition", "fanout", "dynamicWorkflow") {return}
			to := step_name(transition, "toStepId") or_return
			given :: proc(value: Json, key: string) -> (Json, bool) {
				item, found := json_get(value, key)
				return item, found && item.kind != .Null
			}
			_, external := given(transition, "toWorkflowId")
			_, resumed := given(transition, "resumeStepId")
			fanout, fanned := given(transition, "fanout")
			_, dynamic_target := given(transition, "dynamicWorkflow")
			if dynamic_target {
				if fanned || external {return}
			} else if fanned {
				join := step_name(fanout, "joinStepId") or_return
				if !external {append(&links, Edge{id, to}, Edge{id, join})}
			} else if !external {
				if resumed {return}
				append(&links, Edge{id, to})
			}
		}
	}
	return names[:], links[:], true
}

@(private = "file")
listed :: proc(names: []string, name: string) -> bool {
	for other in names {
		if other == name {return true}
	}
	return false
}

// remainingSteps must be the exact reachable suffix, breadth first, of the
// admitted workflow from the resume step.
continuation_graph_ok :: proc(authored, root: Json, allocator := context.allocator) -> bool {
	contract := json_get(root, "contract") or_return
	resume := step_name(contract, "resumeStepId") or_return
	workflow := json_get(root, "workflow") or_return
	name := json_string(workflow, "workflowId") or_return
	id, found := json_string(authored, "id")
	if !found {id, found = json_string(authored, "workflowId")}
	if !found || id != name {return false}
	steps, edges := materialize(authored, allocator) or_return
	if !listed(steps, resume) {return false}
	queue := make([dynamic]string, allocator)
	append(&queue, resume)
	for at := 0; at < len(queue); at += 1 {
		for edge in edges {
			if edge.from == queue[at] && listed(steps, edge.to) && !listed(queue[:], edge.to) {append(&queue, edge.to)}
		}
	}
	remaining := json_get(contract, "remainingSteps") or_return
	if remaining.kind != .Array || len(remaining.items) != len(queue) {return false}
	for step, i in remaining.items {
		if step.kind != .String || step.text != queue[i] {return false}
	}
	return true
}

// The suspended source session still waits at the resume step.
continuation_step_ok :: proc(header, root: Json) -> bool {
	contract := json_get(root, "contract") or_return
	resume := step_name(contract, "resumeStepId") or_return
	current := json_string(header, "currentStepId") or_return
	workflow := json_get(root, "workflow") or_return
	name := json_string(workflow, "workflowId") or_return
	status, _ := json_string(header, "status")
	id, _ := json_string(header, "workflowId")
	return status == "suspended" && id == name && current == resume
}

// The starting variables: the plan input, then the task's own identity.
run_initial_variables :: proc(task, workflow: Json, id: string, arena: mem.Allocator) -> (result: Variables, ok: bool) {
	input, _ := json_get(workflow, "input")
	if len(input.keys) > max(int) - 2 {return}
	count := len(input.keys) + 2
	keys, keys_error := make([dynamic]string, 0, count, arena)
	items, items_error := make([dynamic]Json, 0, count, arena)
	if keys_error != nil || items_error != nil {return}
	out := Variables{keys = keys, items = items}
	if input.kind == .Object && !run_merge_variables(&out, input) {return}
	variables_set(&out, "taskId", {kind = .String, text = id})
	if instruction, found := json_get(task, "instruction"); found {
		variables_set(&out, "instruction", instruction)
	}
	return out, true
}

run_merge_variables :: proc(variables: ^Variables, output: Json) -> bool {
	if len(variables.keys) != len(variables.items) || len(output.keys) != len(output.items) ||
	   len(output.keys) > max(int) - len(variables.keys) {return false}
	count := len(variables.keys) + len(output.keys)
	if reserve(&variables.keys, count) != nil || reserve(&variables.items, count) != nil {return false}
	// Both arrays have capacity for the entire merge before either is changed.
	for key, i in output.keys {variables_set(variables, key, output.items[i])}
	return true
}


LOCAL_CONTINUATION_SCHEMA :: "2"
LOCAL_CONTINUATION_SOURCE :: "localWorkStart"
LOCAL_REPORT_DOMAIN :: "noko.local-work-start.report.v1\x00"

Local_Continuation_Kind :: enum u8 { Invalid, Legacy, Supported }

// On a first local root, an explicit linear handover must name its own
// normalized immediate successor. Complex and nested legacy paths are handled
// by their original executor.
local_start_handover_edges_valid :: proc(flow: Workflow) -> bool {
	for step in flow.steps {
		if step.node.kind != .Handover || step.call.workflow != "" || step.loop.limit != 0 {continue}
		resume, explicit := json_string(step.node.payload, "resumeStepId")
		if !explicit {continue}
		reason, _ := json_string(step.node.payload, "kind")
		if step.next == NO_STEP || step.next != step_index(flow, resume) ||
		   !authored_reason_ok(reason, step.node.payload) {return false}
	}
	return true
}

// A prefix may only contain completed compose steps. The suffix follows the
// same normalized in-process edges that the executor would use, but confers
// no right to execute them.
local_continuation_path :: proc(flow: Workflow, ask: int, allocator := context.allocator) -> (kind: Local_Continuation_Kind, prefix, suffix: []string) {
	if ask < 0 || ask >= len(flow.steps) || flow.steps[ask].node.kind != .Handover {return}
	step := flow.steps[ask]
	resume, explicit := json_string(step.node.payload, "resumeStepId")
	if !explicit {return .Legacy, nil, nil}
	next := step_index(flow, resume)
	if step.call.workflow != "" || step.loop.limit != 0 {return .Legacy, nil, nil}
	if next == NO_STEP || step.next != next {return}
	reason, _ := json_string(step.node.payload, "kind")
	if !authored_reason_ok(reason, step.node.payload) {return}

	visited, allocation := make([]string, len(flow.steps), allocator)
	if allocation != nil {return}
	count := 0
	for at := 0; at != ask; at = flow.steps[at].next {
		if at < 0 || at >= len(flow.steps) || count >= len(flow.steps) {return}
		before := flow.steps[at]
		if before.node.kind != .Compose || before.call.workflow != "" || before.loop.limit != 0 {
			return .Legacy, nil, nil
		}
		visited[count] = before.id
		count += 1
	}
	if count == 0 {return .Legacy, nil, nil}
	if count >= len(flow.steps) {return}
	before_ask := count
	visited[count] = step.id
	count += 1
	for at := next; at != NO_STEP; at = flow.steps[at].next {
		if at < 0 || at >= len(flow.steps) || count >= len(flow.steps) {return}
		after := flow.steps[at]
		if after.call.workflow != "" || after.loop.limit != 0 || after.node.kind == .Select {
			return .Legacy, nil, nil
		}
		if after.node.kind == .Handover {
			if target, authored := json_string(after.node.payload, "resumeStepId"); authored &&
			   (after.next == NO_STEP || flow.steps[after.next].id != target) {return}
		}
		visited[count] = after.id
		count += 1
	}
	return .Supported, visited[:before_ask], visited[before_ask + 1:count]
}

local_continuation_packet_ok :: proc(root: Json) -> bool {
	contract := json_get(root, "contract") or_return
	continuation := json_get(contract, "continuation") or_return
	if !keys_within(contract, "guardPolicy", "resumeStepId", "variables", "remainingSteps", "continuation") ||
	   len(contract.keys) != 5 ||
	   !keys_within(continuation, "schema", "source", "priorResults", "treeDigest", "snapshotWitness") ||
	   len(continuation.keys) != 5 ||
	   !keys_within(root, "version", "contract", "sinks", "digest", "id", "taskId", "intentId",
		 "fromAttemptId", "fromSessionId", "generation", "createdAt", "reason", "workflow") ||
	   len(root.keys) != 13 {return false}
	schema := json_get(continuation, "schema") or_return
	source := json_string(continuation, "source") or_return
	variables := json_get(contract, "variables") or_return
	steps := json_get(contract, "remainingSteps") or_return
	resume := json_string(contract, "resumeStepId") or_return
	reason := json_get(root, "reason") or_return
	kind := json_string(reason, "kind") or_return
	return schema.kind == .Number && schema.text == LOCAL_CONTINUATION_SCHEMA && source == LOCAL_CONTINUATION_SOURCE &&
		variables.kind == .Object && steps.kind == .Array && len(steps.items) > 0 &&
		steps.items[0].kind == .String && steps.items[0].text == resume &&
		len(reason.keys) == 2 && authored_reason_ok(kind, reason)
}
