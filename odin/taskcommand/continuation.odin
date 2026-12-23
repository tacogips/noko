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
