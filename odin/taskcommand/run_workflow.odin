package taskcommand

// The registered workflow schema `noko task run` executes and the typed task
// projection of `--dry-run`. Only the offline plugin nodes are admitted. Every
// other node kind, plugin, routing predicate or member is refused. Pure: no
// storage or host import.

import "core:mem"
import "core:slice"
import "core:strconv"
import "core:strings"

MAX_WORKFLOW_DEPTH :: 8
MAX_WORKFLOW_STEPS :: 256
MAX_LOOP_ITERATIONS :: 1000
// Bounds the steps of one run across loops and callees.
MAX_STEP_VISITS :: 8192
NO_STEP :: -1

COMPOSE_PLUGIN :: "noko/json-compose"
HANDOVER_PLUGIN :: "noko/handover-request"
PLUGIN_VERSION :: "1"
USER_INPUT_REASON :: "userInputRequired"
USER_PRESENCE_REASON :: "userPresenceRequired"

Scope :: enum u8 {
	Any,
	Project,
	User,
}

// An absent scope selects any active registration.
scope_of :: proc(workflow: Json) -> (Scope, bool) {
	value, given := json_get(workflow, "scope")
	if !given {return .Any, true}
	if value.kind != .String {return .Any, false}
	switch value.text {
	case "auto": return .Any, true
	case "project": return .Project, true
	case "user": return .User, true
	}
	return .Any, false
}

Node_Kind :: enum u8 {
	Compose,
	Handover,
	Select, // bounded in-process data, including batch and transform
}

// payload is the compose template, or the handover record written to the
// session header: kind, question or presence and the optional resumeStepId.
Node :: struct {
	id:      string,
	kind:    Node_Kind,
	payload: Json,
	data_op: Data_Op,
	config:  string, // validated frozen data configuration
}

// An empty workflow means the step calls nothing.
Call :: struct {
	workflow, entry, resume: string,
}

// A bounded back edge. A zero limit means the step has none.
Loop :: struct {
	to, limit:      int,
	has_until:      bool,
	until_variable: string,
	until_equals:   Json,
}

// next is the unguarded local successor. A call resumes at call.resume.
Step :: struct {
	id:   string,
	node: Node,
	next: int,
	call: Call,
	loop: Loop,
}

Workflow :: struct {
	id:    string,
	steps: []Step,
	has_select: bool, // any bounded data node, including unused registrations
}

step_index :: proc(workflow: Workflow, id: string) -> int {
	for step, i in workflow.steps {
		if step.id == id {return i}
	}
	return NO_STEP
}

@(private = "file")
members_within :: proc(value: Json, allowed: []string) -> bool {
	if value.kind != .Object {return false}
	for key in value.keys {
		if !slice.contains(allowed, key) {return false}
	}
	return true
}

@(private = "file")
name_of :: proc(value: Json, key: string) -> (string, bool) {
	text, ok := json_string(value, key)
	return text, ok && text != ""
}

// An absent member is an empty name. A present one must be a nonempty string.
@(private = "file")
optional_name :: proc(value: Json, key: string) -> (string, bool) {
	if _, given := json_get(value, key); !given {return "", true}
	return name_of(value, key)
}

@(private = "file")
iteration_limit :: proc(value: Json) -> (int, bool) {
	if value.kind != .Number {return 0, false}
	n, parsed := strconv.parse_int(value.text, 10)
	if !parsed || n < 1 || n > MAX_LOOP_ITERATIONS {return 0, false}
	return n, true
}

@(private = "file")
parse_node :: proc(body: Json, id, file: string, allocator: mem.Allocator) -> (result: Node, ok: bool) {
	if !members_within(body, {"id", "kind", "pluginId", "version", "config", "role", "description"}) {return {}, false}
	kind := name_of(body, "kind") or_return
	plugin := name_of(body, "pluginId") or_return
	version := name_of(body, "version") or_return
	config := json_get(body, "config") or_return
	if kind != "plugin" || version != PLUGIN_VERSION {return {}, false}
	node := Node{id = id}
	data_op := registered_data_op(plugin)
	switch {
	case data_op != .Invalid:
		body_id := name_of(body, "id") or_return
		if body_id != id || !data_payload_key(file) {return {}, false}
		config_bytes := data_config(data_op, config, allocator) or_return
		return {id = id, kind = .Select, data_op = data_op, config = config_bytes}, true
	case plugin == COMPOSE_PLUGIN:
		if !members_within(config, {"payload"}) {return {}, false}
		node.kind = .Compose
		node.payload = json_get(config, "payload") or_return
	case plugin == HANDOVER_PLUGIN:
		if !members_within(config, {"reason", "question", "presence", "resumeStepId"}) {return {}, false}
		node.kind = .Handover
		reason := name_of(config, "reason") or_return
		subject := ""
		switch reason {
		case USER_INPUT_REASON: subject = "question"
		case USER_PRESENCE_REASON: subject = "presence"
		case: return {}, false
		}
		detail := json_get(config, subject) or_return
		if detail.kind != .Object {return {}, false}
		if reason == USER_INPUT_REASON {_ = name_of(detail, "id") or_return}
		resume := optional_name(config, "resumeStepId") or_return
		count := 3 if resume != "" else 2
		keys, keys_err := make([]string, count, allocator)
		items, items_err := make([]Json, count, allocator)
		if keys_err != nil || items_err != nil {return {}, false}
		keys[0], items[0] = "kind", Json{kind = .String, text = reason}
		keys[1], items[1] = subject, detail
		if resume != "" {keys[2], items[2] = "resumeStepId", Json{kind = .String, text = resume}}
		node.payload = {kind = .Object, keys = keys, items = items}
	case:
		return {}, false
	}
	if node.payload.kind != .Object {return {}, false}
	return node, true
}

@(private = "file")
Edge :: struct {
	to, call, resume: string,
	limit, until:     Json,
	bounded, checked: bool,
}

// A local or cross-workflow transition, written directly or under target.
@(private = "file")
parse_edge :: proc(item: Json, top: bool) -> (edge: Edge, ok: bool) {
	direct := []string{"toStepId", "toWorkflowId", "resumeStepId", "label", "maxIterations", "until"}
	if top {direct = []string{"fromStepId", "target", "toStepId", "toWorkflowId", "resumeStepId", "label", "maxIterations", "until"}}
	if !members_within(item, direct) {return}
	source := item
	kind := ""
	if target, given := json_get(item, "target"); given {
		if !members_within(target, {"kind", "toStepId", "toWorkflowId", "workflowId", "entryStepId", "resumeStepId", "label"}) {return}
		// The destination is stated once.
		for key in ([]string{"toStepId", "toWorkflowId", "resumeStepId"}) {
			if _, twice := json_get(item, key); twice {return}
		}
		source = target
		kind = optional_name(target, "kind") or_return
	}
	to := optional_name(source, "toStepId") or_return
	entry := optional_name(source, "entryStepId") or_return
	call := optional_name(source, "toWorkflowId") or_return
	other := optional_name(source, "workflowId") or_return
	edge.resume = optional_name(source, "resumeStepId") or_return
	if (to != "" && entry != "") || (call != "" && other != "") {return}
	edge.to = to if to != "" else entry
	edge.call = call if call != "" else other
	switch kind {
	case "":
	case "local":
		if edge.call != "" {return}
	case "crossWorkflow":
		if edge.call == "" {return}
	case:
		return
	}
	for label_source in ([]Json{item, source}) {
		label := optional_name(label_source, "label") or_return
		if label != "" && label != "always" && label != "true" {return}
	}
	edge.limit, edge.bounded = json_get(item, "maxIterations")
	edge.until, edge.checked = json_get(item, "until")
	if edge.to == "" || (edge.call == "" && edge.resume != "") {return}
	return edge, true
}

@(private = "file")
set_loop :: proc(step: ^Step, to: int, edge: Edge, fallback: int) -> bool {
	if step.loop.limit != 0 || to == NO_STEP {return false}
	step.loop.to = to
	step.loop.limit = fallback
	if edge.bounded {step.loop.limit = iteration_limit(edge.limit) or_return}
	if edge.checked {
		if !members_within(edge.until, {"variable", "equals"}) {return false}
		step.loop.has_until = true
		step.loop.until_variable = name_of(edge.until, "variable") or_return
		step.loop.until_equals = json_get(edge.until, "equals") or_return
	}
	return step.loop.limit > 0
}

@(private = "file")
add_edge :: proc(workflow: Workflow, from: int, edge: Edge, fallback: int) -> bool {
	step := &workflow.steps[from]
	if edge.call != "" {
		if edge.bounded || edge.checked || step.call.workflow != "" || step.next != NO_STEP {return false}
		if edge.resume != "" && step_index(workflow, edge.resume) == NO_STEP {return false}
		step.call = {workflow = edge.call, entry = edge.to, resume = edge.resume}
		return true
	}
	to := step_index(workflow, edge.to)
	if to == NO_STEP {return false}
	if edge.bounded || edge.checked {return set_loop(step, to, edge, fallback)}
	if step.next != NO_STEP || step.call.workflow != "" {return false}
	step.next = to
	return true
}

// The successor taken once no back edge applies.
forward_step :: proc(workflow: Workflow, from: int) -> int {
	step := workflow.steps[from]
	if step.call.workflow == "" {return step.next}
	return step_index(workflow, step.call.resume) if step.call.resume != "" else NO_STEP
}

// Parses and checks one registered definition. Callees and their entry steps are
// checked by the caller. allocator and the temporary allocator should be arenas.
workflow_parse :: proc(name, definition, payloads: string, allocator := context.allocator) -> (result: Workflow, ok: bool) {
	root := json_parse_internal(definition, allocator, true) or_return
	bodies := json_parse_internal(payloads, allocator, true) or_return
	if !members_within(root, {"id", "description", "tags", "nodes", "steps", "transitions", "loops", "defaults", "maxLoopIterations"}) {return {}, false}
	id := name_of(root, "id") or_return
	if id != name || bodies.kind != .Object {return {}, false}

	fallback := 0
	if value, given := json_get(root, "maxLoopIterations"); given {fallback = iteration_limit(value) or_return}
	if defaults, given := json_get(root, "defaults"); given {
		if !members_within(defaults, {"maxLoopIterations", "nodeTimeoutMs"}) {return {}, false}
		if value, set := json_get(defaults, "maxLoopIterations"); set && fallback == 0 {fallback = iteration_limit(value) or_return}
	}

	node_list := json_get(root, "nodes") or_return
	if node_list.kind != .Array || len(node_list.items) == 0 || len(node_list.items) > MAX_WORKFLOW_STEPS {return {}, false}
	nodes, nodes_err := make([]Node, len(node_list.items), allocator)
	if nodes_err != nil {return {}, false}
	has_select := false
	for item, i in node_list.items {
		node_id := name_of(item, "id") or_return
		for earlier in nodes[:i] {
			if earlier.id == node_id {return {}, false}
		}
		body := item
		file := ""
		if _, referenced := json_get(item, "nodeFile"); referenced {
			if !members_within(item, {"id", "nodeFile", "role", "description"}) {return {}, false}
			// Node files are resolved from the registration only, never the host.
			file = name_of(item, "nodeFile") or_return
			body = json_get(bodies, file) or_return
		}
		nodes[i] = parse_node(body, node_id, file, allocator) or_return
		has_select = has_select || nodes[i].kind == .Select
	}

	step_list := json_get(root, "steps") or_return
	if step_list.kind != .Array || len(step_list.items) == 0 || len(step_list.items) > MAX_WORKFLOW_STEPS {return {}, false}
	steps, steps_err := make([]Step, len(step_list.items), allocator)
	if steps_err != nil {return {}, false}
	out := Workflow{id = id, steps = steps, has_select = has_select}
	for item, i in step_list.items {
		if !members_within(item, {"id", "nodeId", "transitions", "role", "description"}) {return {}, false}
		step_id := name_of(item, "id") or_return
		node_id := name_of(item, "nodeId") or_return
		for earlier in out.steps[:i] {
			if earlier.id == step_id {return {}, false}
		}
		out.steps[i] = {id = step_id, next = NO_STEP}
		found := false
		for node in nodes {
			if node.id == node_id {out.steps[i].node, found = node, true}
		}
		if !found {return {}, false}
	}
	for item, i in step_list.items {
		list, given := json_get(item, "transitions")
		if !given {continue}
		if list.kind != .Array {return {}, false}
		for entry in list.items {
			edge := parse_edge(entry, false) or_return
			add_edge(out, i, edge, fallback) or_return
		}
	}
	if list, given := json_get(root, "transitions"); given {
		if list.kind != .Array {return {}, false}
		for entry in list.items {
			from := name_of(entry, "fromStepId") or_return
			index := step_index(out, from)
			if index == NO_STEP {return {}, false}
			edge := parse_edge(entry, true) or_return
			add_edge(out, index, edge, fallback) or_return
		}
	}
	if list, given := json_get(root, "loops"); given {
		if list.kind != .Array {return {}, false}
		for entry in list.items {
			if !members_within(entry, {"fromStepId", "toStepId", "maxIterations", "until"}) {return {}, false}
			from := name_of(entry, "fromStepId") or_return
			to := optional_name(entry, "toStepId") or_return
			index := step_index(out, from)
			if index == NO_STEP {return {}, false}
			edge := Edge{}
			edge.limit, edge.bounded = json_get(entry, "maxIterations")
			edge.until, edge.checked = json_get(entry, "until")
			if !edge.bounded {return {}, false}
			set_loop(&out.steps[index], step_index(out, to) if to != "" else index, edge, fallback) or_return
		}
	}
	for step, start in out.steps {
		if step.node.kind == .Handover {
			resume, given := json_string(step.node.payload, "resumeStepId")
			if given && step_index(out, resume) == NO_STEP {return {}, false}
		}
		// Without a bound every cycle would never end.
		at := start
		for _ in 0 ..= len(out.steps) {
			if at == NO_STEP {break}
			at = forward_step(out, at)
		}
		if at != NO_STEP {return {}, false}
	}
	return out, true
}

// The session variables as an ordered object.
Variables :: struct {
	keys:  [dynamic]string,
	items: [dynamic]Json,
}

variables_set :: proc(v: ^Variables, key: string, value: Json) {
	for name, i in v.keys {
		if name == key {
			v.items[i] = value
			return
		}
	}
	append(&v.keys, key)
	append(&v.items, value)
}

variables_object :: proc(v: ^Variables) -> Json {
	return {kind = .Object, keys = v.keys[:], items = v.items[:]}
}

// A string that is exactly {{name}} takes that variable. An unknown name fails.
compose :: proc(template: Json, variables: ^Variables, allocator: mem.Allocator) -> (out: Json, ok: bool) {
	#partial switch template.kind {
	case .String:
		text := template.text
		if !strings.has_prefix(text, "{{") || !strings.has_suffix(text, "}}") || len(text) < 4 {return template, true}
		return json_get(variables_object(variables), text[2:len(text) - 2])
	case .Array, .Object:
		items, err := make([]Json, len(template.items), allocator)
		if err != nil {return {}, false}
		for item, i in template.items {
			items[i] = compose(item, variables, allocator) or_return
		}
		return {kind = template.kind, keys = template.keys, items = items}, true
	}
	return template, true
}

// A back edge without a convergence check never converges.
converged :: proc(loop: Loop, variables: ^Variables, allocator: mem.Allocator) -> bool {
	if !loop.has_until {return false}
	actual, found := json_get(variables_object(variables), loop.until_variable)
	return found && json_text(actual, true, allocator) == json_text(loop.until_equals, true, allocator)
}

// The members of each typed record in their canonical order. placement is kept
// because run admission reads it.
@(private = "file")
TASK_FIELDS := []string{"id", "intentId", "parentId", "dependsOn", "title", "instruction", "plan", "context", "placement", "completion", "guard", "director", "trigger", "owner", "state", "version", "fence"}
@(private = "file")
PLAN_FIELDS := []string{"kind", "workflow", "temporaryWorkflow"}
@(private = "file")
WORKFLOW_FIELDS := []string{"name", "scope", "workflowDefinitionDir", "input"}
@(private = "file")
TEMPORARY_FIELDS := []string{"name", "definition"}
@(private = "file")
CONTEXT_FIELDS := []string{"kind", "root", "base_revision", "isolation", "write_scopes"}
@(private = "file")
COMPLETION_FIELDS := []string{"gates", "verification", "acceptance", "requiresHumanAccept"}
@(private = "file")
GUARD_FIELDS := []string{"inactivity", "convergence", "budget", "onViolation", "lease", "handover"}
@(private = "file")
LEASE_FIELDS := []string{"ttlMs", "heartbeatMs"}
@(private = "file")
HANDOVER_FIELDS := []string{"onWaitSignal", "checkpoint", "sinks", "publish"}
@(private = "file")
CHECKPOINT_FIELDS := []string{"kind", "intervalMs"}
@(private = "file")
SINK_FIELDS := []string{"kind", "remote", "path", "command"}
@(private = "file")
PUBLISH_FIELDS := []string{"remote", "branchTemplate", "branchAllowlist", "allowCreateBranch"}
@(private = "file")
DIRECTOR_FIELDS := []string{"deterministic", "agentWorkflow", "humanEscalation"}
@(private = "file")
DETERMINISTIC_FIELDS := []string{"rerunOnAdapterFailure", "rerunOnNodeTimeout", "rerunOnInactivity", "recoverOnGateRejection", "handoverOnInactivity"}
@(private = "file")
ESCALATION_FIELDS := []string{"escalateOnGuardViolation", "escalateAfterFailedAttempts"}
@(private = "file")
TRIGGER_FIELDS := []string{"kind", "cron", "timezone", "bindingId"}
@(private = "file")
OWNER_FIELDS := []string{"identity", "lane"}

@(private = "file")
project :: proc(value: Json, fields: []string, allocator: mem.Allocator) -> Json {
	if value.kind != .Object {return value}
	keys := make([dynamic]string, allocator)
	items := make([dynamic]Json, allocator)
	for field in fields {
		item, found := json_get(value, field)
		if !found {continue}
		switch field {
		case "plan": item = project(item, PLAN_FIELDS, allocator)
		case "workflow", "agentWorkflow": item = project(item, WORKFLOW_FIELDS, allocator)
		case "temporaryWorkflow": item = project(item, TEMPORARY_FIELDS, allocator)
		case "context": item = project(item, CONTEXT_FIELDS, allocator)
		case "completion": item = project(item, COMPLETION_FIELDS, allocator)
		case "guard": item = project(item, GUARD_FIELDS, allocator)
		case "lease": item = project(item, LEASE_FIELDS, allocator)
		case "handover": item = project(item, HANDOVER_FIELDS, allocator)
		case "checkpoint": item = project(item, CHECKPOINT_FIELDS, allocator)
		case "publish": item = project(item, PUBLISH_FIELDS, allocator)
		case "sinks":
			if item.kind == .Array {
				sinks := make([]Json, len(item.items), allocator)
				for sink, i in item.items {sinks[i] = project(sink, SINK_FIELDS, allocator)}
				item = {kind = .Array, items = sinks}
			}
		case "director": item = project(item, DIRECTOR_FIELDS, allocator)
		case "deterministic": item = project(item, DETERMINISTIC_FIELDS, allocator)
		case "humanEscalation": item = project(item, ESCALATION_FIELDS, allocator)
		case "trigger": item = project(item, TRIGGER_FIELDS, allocator)
		case "owner": item = project(item, OWNER_FIELDS, allocator)
		case "definition": item, _ = json_parse(json_text(item, true, allocator), allocator)
		}
		append(&keys, field)
		append(&items, item)
	}
	return {kind = .Object, keys = keys[:], items = items[:]}
}

// Unknown stored members are dropped and temporary definitions are key sorted.
task_projection :: proc(task: Json, allocator := context.allocator) -> string {
	return json_text(project(task, TASK_FIELDS, allocator), false, allocator)
}
