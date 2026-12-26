package workflowconvert

// One table per authored object. Every member that does not reach the result is
// a note or a refusal, except the Silent ones.

import cli "../workflowcli"

@(private)
Action :: enum u8 {Use, Silent, Note, Refuse}

@(private)
Kinds :: bit_set[cli.Kind]

// kinds is checked for Use and Note rows. Empty means any JSON type.
@(private)
Rule :: struct {
	key:    string,
	action: Action,
	code:   Code,
	kinds:  Kinds,
}

@(private, rodata)
WORKFLOW_RULES := [?]Rule{
	{"id", .Use, .None, {.String}},
	{"workflowId", .Use, .None, {.String}},
	{"extends", .Use, .None, {}},
	{"nodes", .Use, .None, {.Array}},
	{"nodeRegistry", .Use, .None, {.Array}},
	{"steps", .Use, .None, {.Array}},
	{"transitions", .Use, .None, {.Array}},
	{"entryStepId", .Use, .None, {.String}},
	{"managerStepId", .Use, .None, {.String}},
	{"prompts", .Use, .None, {.Object}},
	{"defaults", .Use, .None, {.Object}},
	{"metadata", .Silent, .None, {}},
	{"attributes", .Silent, .None, {}},
	{"description", .Note, .Description_Not_Kept, {.String}},
	{"tags", .Note, .Description_Not_Kept, {}},
	{"maxLoopIterations", .Note, .Limit_Not_Kept, {}},
	{"requiredEnvironment", .Refuse, .Environment, {}},
	{"memories", .Refuse, .Memory, {}},
	{"loop", .Refuse, .Loop, {}},
	{"handover", .Refuse, .Handover, {}},
	{"triggerDefaults", .Refuse, .Trigger_Defaults, {}},
	{"admission", .Refuse, .Admission, {}},
}

@(private, rodata)
PROMPTS_RULES := [?]Rule{
	{"workerSystemPromptTemplate", .Use, .None, {.String}},
	{"rielaPromptTemplate", .Note, .Prompt_Not_Used, {}},
	{"chatFailureMessageTemplate", .Note, .Prompt_Not_Used, {}},
}

@(private, rodata)
DEFAULTS_RULES := [?]Rule{
	{"sessionPolicy", .Use, .None, {.Object}},
	{"placement", .Use, .None, {}},
	{"maxAttempts", .Use, .None, {}},
	{"containerRuntime", .Silent, .None, {}},
	{"maxLoopIterations", .Note, .Limit_Not_Kept, {}},
	{"nodeTimeoutMs", .Note, .Limit_Not_Kept, {}},
	{"timeoutMs", .Note, .Limit_Not_Kept, {}},
	{"fanoutConcurrency", .Note, .Limit_Not_Kept, {}},
	{"agentPromptMaxBytes", .Note, .Limit_Not_Kept, {}},
	{"backend", .Note, .Model_Not_Kept, {}},
	{"stallRecovery", .Note, .Supervision_Not_Kept, {}},
	{"monitorInstance", .Note, .Supervision_Not_Kept, {}},
	{"supervision", .Note, .Supervision_Not_Kept, {}},
	{"autonomousPool", .Refuse, .Autonomous_Task, {}},
	{"conflictZones", .Refuse, .Autonomous_Task, {}},
	{"maxMergeFailures", .Refuse, .Autonomous_Task, {}},
	{"retry", .Refuse, .Retry, {}},
	{"handover", .Refuse, .Handover, {}},
	{"inputFilters", .Refuse, .Input_Filter, {}},
	{"memories", .Refuse, .Memory, {}},
}

@(private, rodata)
STEP_RULES := [?]Rule{
	{"id", .Use, .None, {.String}},
	{"nodeId", .Use, .None, {.String}},
	{"transitions", .Use, .None, {.Array}},
	{"sessionPolicy", .Use, .None, {.Object}},
	{"placement", .Use, .None, {}},
	{"maxAttempts", .Use, .None, {}},
	{"failurePolicy", .Use, .None, {}},
	{"role", .Silent, .None, {}},
	{"description", .Note, .Description_Not_Kept, {.String}},
	{"timeoutMs", .Note, .Limit_Not_Kept, {}},
	{"deadlineMs", .Note, .Limit_Not_Kept, {}},
	{"stallTimeoutMs", .Note, .Limit_Not_Kept, {}},
	{"backend", .Note, .Model_Not_Kept, {}},
	{"stallRecovery", .Note, .Supervision_Not_Kept, {}},
	{"monitorInstance", .Note, .Supervision_Not_Kept, {}},
	{"stepFile", .Refuse, .Prompt_Variant, {}},
	{"promptVariant", .Refuse, .Prompt_Variant, {}},
	{"loop", .Refuse, .Loop, {}},
	{"conflictZones", .Refuse, .Autonomous_Task, {}},
	{"maxMergeFailures", .Refuse, .Autonomous_Task, {}},
	{"retry", .Refuse, .Retry, {}},
	{"handover", .Refuse, .Handover, {}},
	{"inputFilters", .Refuse, .Input_Filter, {}},
	{"memories", .Refuse, .Memory, {}},
}

@(private, rodata)
FILE_NODE_RULES := [?]Rule{
	{"id", .Use, .None, {.String}},
	{"kind", .Use, .None, {.String}},
	{"nodeFile", .Use, .None, {.String}},
	{"placement", .Use, .None, {}},
	{"sessionPolicy", .Use, .None, {.Object}},
	{"role", .Silent, .None, {}},
	{"description", .Silent, .None, {}},
	{"metadata", .Silent, .None, {}},
	{"timeoutMs", .Note, .Limit_Not_Kept, {}},
	{"backend", .Note, .Model_Not_Kept, {}},
	{"nodeRef", .Refuse, .Shared_Node, {}},
	{"plugin", .Refuse, .Step_Kind, {}},
	{"addon", .Refuse, .Step_Kind, {}},
	{"execution", .Refuse, .Step_Kind, {}},
	{"repeat", .Refuse, .Loop, {}},
	{"requiredEnvironment", .Refuse, .Environment, {}},
	{"retry", .Refuse, .Retry, {}},
	{"handover", .Refuse, .Handover, {}},
	{"inputFilters", .Refuse, .Input_Filter, {}},
	{"memories", .Refuse, .Memory, {}},
}

@(private, rodata)
INLINE_NODE_RULES := [?]Rule{
	{"id", .Use, .None, {.String}},
	{"kind", .Use, .None, {.String}},
	{"prompt", .Use, .None, {.String}},
	{"agentSandbox", .Use, .None, {}},
	{"placement", .Use, .None, {}},
	{"sessionPolicy", .Use, .None, {.Object}},
	{"role", .Silent, .None, {}},
	{"description", .Silent, .None, {}},
	{"metadata", .Silent, .None, {}},
	{"timeoutMs", .Note, .Limit_Not_Kept, {}},
	{"backend", .Note, .Model_Not_Kept, {}},
	{"jsonSchema", .Note, .Output_Check_Not_Kept, {}},
	{"outputSchema", .Note, .Output_Check_Not_Kept, {}},
	{"nativeStructuredOutput", .Note, .Output_Check_Not_Kept, {}},
	{"jsonSchemaFrom", .Refuse, .Output_Contract, {}},
	{"agentToolPolicy", .Refuse, .Tool_Policy, {}},
	{"toolPolicy", .Refuse, .Tool_Policy, {}},
	{"sandbox", .Refuse, .Sandbox, {}},
	{"container", .Refuse, .Sandbox, {}},
	{"nodeRef", .Refuse, .Shared_Node, {}},
	{"plugin", .Refuse, .Step_Kind, {}},
	{"addon", .Refuse, .Step_Kind, {}},
	{"execution", .Refuse, .Step_Kind, {}},
	{"repeat", .Refuse, .Loop, {}},
	{"requiredEnvironment", .Refuse, .Environment, {}},
	{"retry", .Refuse, .Retry, {}},
	{"handover", .Refuse, .Handover, {}},
	{"inputFilters", .Refuse, .Input_Filter, {}},
	{"memories", .Refuse, .Memory, {}},
}

@(private, rodata)
PAYLOAD_RULES := [?]Rule{
	{"id", .Use, .None, {.String}},
	{"nodeType", .Use, .None, {.String}},
	{"prompt", .Use, .None, {.String}},
	{"promptTemplate", .Use, .None, {.String}},
	{"systemPrompt", .Use, .None, {.String}},
	{"systemPromptTemplate", .Use, .None, {.String}},
	{"sessionStartPromptTemplate", .Use, .None, {.String}},
	{"promptTemplateFile", .Use, .None, {.String}},
	{"systemPromptTemplateFile", .Use, .None, {.String}},
	{"sessionStartPromptTemplateFile", .Use, .None, {.String}},
	{"includeRuntimeVariablesInPrompt", .Use, .None, {.Scalar}},
	{"sessionPolicy", .Use, .None, {.Object}},
	{"agentSandbox", .Use, .None, {}},
	{"variables", .Use, .None, {.Object}},
	{"output", .Use, .None, {.Object}},
	{"description", .Silent, .None, {}},
	{"executionBackend", .Note, .Model_Not_Kept, {}},
	{"model", .Note, .Model_Not_Kept, {}},
	{"modelFreeze", .Note, .Model_Not_Kept, {}},
	{"effort", .Note, .Model_Not_Kept, {}},
	{"backendPolicy", .Note, .Model_Not_Kept, {}},
	{"baseURL", .Note, .Model_Not_Kept, {}},
	{"apiKeyEnvironment", .Note, .Model_Not_Kept, {}},
	{"timeoutMs", .Note, .Limit_Not_Kept, {}},
	{"promptMaxBytes", .Note, .Limit_Not_Kept, {}},
	{"input", .Use, .None, {.Object}},
	{"command", .Refuse, .Step_Kind, {}},
	{"container", .Refuse, .Step_Kind, {}},
	{"sleep", .Refuse, .Step_Kind, {}},
	{"requiredEnvironment", .Refuse, .Environment, {}},
	{"agentEnvironment", .Refuse, .Environment, {}},
	{"agentToolPolicy", .Refuse, .Tool_Policy, {}},
	{"sandbox", .Refuse, .Sandbox, {}},
	{"memories", .Refuse, .Memory, {}},
	{"promptVariants", .Refuse, .Prompt_Variant, {}},
}

@(private, rodata)
OUTPUT_RULES := [?]Rule{
	{"jsonSchema", .Use, .None, {}},
	{"description", .Silent, .None, {}},
	{"maxValidationAttempts", .Note, .Output_Check_Not_Kept, {}},
	{"nativeStructuredOutput", .Note, .Output_Check_Not_Kept, {}},
	{"jsonSchemaFrom", .Refuse, .Output_Contract, {}},
	{"projection", .Refuse, .Output_Contract, {}},
	{"deliverables", .Refuse, .Output_Contract, {}},
}

@(private)
Judge :: struct {
	s: ^State,
	r: ^Report,
}

@(private)
refuse :: proc(j: Judge, code: Code, where_, field: string, detail := "") {
	report_add(j.r, code, where_, field, detail)
}

@(private)
key_name :: proc(j: Judge, prefix, key: string) -> string {
	if prefix == "" {
		return key
	}
	return join(j.s.a, prefix, key)
}

// true when the member is used and the caller goes on to check its value.
@(private)
judge_member :: proc(j: Judge, table: []Rule, child: Node, where_, prefix: string, quiet_unknown := false) -> bool {
	if is_absent(child) {
		return false
	}
	for rule in table {
		if rule.key != child.key {
			continue
		}
		field := key_name(j, prefix, child.key)
		#partial switch rule.action {
		case .Silent:
			return false
		case .Refuse:
			refuse(j, rule.code, where_, field)
			return false
		}
		if rule.kinds != {} && child.kind not_in rule.kinds {
			refuse(j, .Invalid_Field, where_, field)
			return false
		}
		if rule.action == .Note {
			report_add(j.r, rule.code, where_, field)
			return false
		}
		return true
	}
	if !quiet_unknown {
		refuse(j, .Unknown_Field, where_, key_name(j, prefix, child.key))
	}
	return false
}

@(private)
is_string :: proc(node: Node, text: string) -> bool {
	return node.kind == .String && node.text == text
}

// Value checks shared by defaults, steps, nodes and payloads.
@(private)
check_value :: proc(j: Judge, child: Node, where_, prefix: string) {
	field := key_name(j, prefix, child.key)
	switch child.key {
	case "placement":
		if !is_string(child, "local") {
			refuse(j, .Placement, where_, field)
		}
	case "maxAttempts":
		if child.kind != .Scalar || child.text != "1" {
			refuse(j, .Retry, where_, field)
		}
	case "failurePolicy":
		if !is_string(child, "fail") {
			refuse(j, .Advisory_Failure, where_, field)
		}
	case "agentSandbox":
		if !is_string(child, "read-only") && !is_string(child, "workspace-write") && !is_string(child, "danger-full-access") {
			refuse(j, .Sandbox, where_, field)
		}
	case "sessionPolicy":
		for part in child.children {
			if is_absent(part) {
				continue
			}
			inner := join(j.s.a, field, ".", part.key)
			switch part.key {
			case "mode":
				if !is_string(part, "new") {
					refuse(j, .Session_Reuse, where_, inner)
				}
			case "inheritFromStepId":
				refuse(j, .Session_Reuse, where_, inner)
			case:
				refuse(j, .Unknown_Field, where_, inner)
			}
		}
	}
}

@(private)
Step :: struct {
	id, node:  string,
	object:    Node, // .Object when authored, else a zero scalar
	authored:  bool,
	reachable: bool,
	out:       [dynamic]int, // edge indices in author order
}

@(private)
Edge :: struct {
	from:      int, // -1 when fromStepId names no step
	from_name: string,
	value:     Node,
	step_form: bool,
	next:      int, // local destination, -1 otherwise
}

@(private)
Node_Ref :: struct {
	id:      string,
	entry:   Node,
	payload: int, // -1 without one
	used:    bool,
}

@(private)
Graph :: struct {
	steps:          [dynamic]Step,
	edges:          [dynamic]Edge,
	nodes:          [dynamic]Node_Ref,
	step_of:        map[string]int,
	node_of:        map[string]int,
	entry:          int,
	own_id:         string,
	reachable:      int,
}

@(private)
judge_workflow_keys :: proc(j: Judge, root: Node) {
	for child in root.children {
		if !judge_member(j, WORKFLOW_RULES[:], child, "workflow", "") {
			continue
		}
		switch child.key {
		case "prompts":
			for inner in child.children {
				if judge_member(j, PROMPTS_RULES[:], inner, "workflow", "prompts.") {
					report_add(j.r, .System_Prompt_Joined, "workflow", "prompts.workerSystemPromptTemplate")
				}
			}
		case "defaults":
			for inner in child.children {
				if judge_member(j, DEFAULTS_RULES[:], inner, "workflow", "defaults.") {
					check_value(j, inner, "workflow", "defaults.")
				}
			}
		}
	}
}

@(private)
array_of :: proc(object: Node, key: string) -> []Node {
	found := present(object, key)
	if found == nil || found.kind != .Array {
		return nil
	}
	return found.children[:]
}

@(private)
within_limits :: proc(j: Judge, root: Node) -> bool {
	nodes := len(array_of(root, "nodes")) + len(array_of(root, "nodeRegistry"))
	if nodes > MAX_NODES {
		refuse(j, .Too_Large, "workflow", "nodes")
		return false
	}
	steps := array_of(root, "steps")
	if len(steps) > MAX_NODES {
		refuse(j, .Too_Large, "workflow", "steps")
		return false
	}
	edges := len(array_of(root, "transitions"))
	for step in steps {
		edges += len(array_of(step, "transitions"))
	}
	if edges > MAX_TRANSITIONS {
		refuse(j, .Too_Large, "workflow", "transitions")
		return false
	}
	return true
}

@(private)
collect_nodes :: proc(j: Judge, g: ^Graph, w: Workflow) {
	payload_of := make(map[string]int, 8, j.s.a)
	for payload, i in w.payloads {
		payload_of[payload.node] = i
	}
	for section in ([2]string{"nodes", "nodeRegistry"}) {
		for entry in array_of(w.root, section) {
			id := string_of(entry, "id")
			if entry.kind != .Object || id == "" {
				refuse(j, .Invalid_Field, "workflow", section)
				continue
			}
			if id in g.node_of {
				refuse(j, .Duplicate_Id, location(j.s.a, "node ", id), "id")
				continue
			}
			at, found := payload_of[id]
			if _, err := append(&g.nodes, Node_Ref{id = id, entry = entry, payload = at if found else -1}); err == nil {
				g.node_of[id] = len(g.nodes) - 1
			}
		}
	}
}

@(private)
add_step :: proc(j: Judge, g: ^Graph, step: Step) {
	if !valid_id(step.id) {
		refuse(j, .Invalid_Field, "workflow", "steps.id")
		return
	}
	if step.id in g.step_of {
		refuse(j, .Duplicate_Id, location(j.s.a, "step ", step.id), "id")
		return
	}
	// The index is recorded only for a step that is in the list.
	if _, err := append(&g.steps, step); err == nil {
		g.step_of[step.id] = len(g.steps) - 1
	}
}

// Without steps, each entry of nodes is a step with the same id.
@(private)
collect_steps :: proc(j: Judge, g: ^Graph, root: Node) {
	authored := array_of(root, "steps")
	if present(root, "steps") == nil {
		for entry in array_of(root, "nodes") {
			id := string_of(entry, "id")
			if id != "" {
				add_step(j, g, {id = id, node = id, out = make([dynamic]int, j.s.a)})
			}
		}
		return
	}
	for entry in authored {
		if entry.kind != .Object {
			refuse(j, .Invalid_Field, "workflow", "steps")
			continue
		}
		add_step(j, g, {
			id       = string_of(entry, "id"),
			node     = string_of(entry, "nodeId"),
			object   = entry,
			authored = true,
			out      = make([dynamic]int, j.s.a),
		})
	}
}

@(private)
find_entry :: proc(j: Judge, g: ^Graph, root: Node) {
	g.entry = -1
	for key in ([2]string{"entryStepId", "managerStepId"}) {
		name := string_of(root, key)
		if name == "" {
			continue
		}
		if at, found := g.step_of[name]; found {
			g.entry = at
		} else {
			refuse(j, .Missing_Reference, "workflow", key)
		}
		return
	}
	if len(g.steps) == 0 {
		refuse(j, .Missing_Reference, "workflow", "steps")
		return
	}
	g.entry = 0
}

@(private)
add_edge :: proc(g: ^Graph, edge: Edge) {
	if _, err := append(&g.edges, edge); err != nil {
		return
	}
	if edge.from >= 0 {
		append(&g.steps[edge.from].out, len(g.edges) - 1)
	}
}

@(private)
collect_edges :: proc(j: Judge, g: ^Graph, root: Node) {
	for value in array_of(root, "transitions") {
		name := string_of(value, "fromStepId")
		from, found := g.step_of[name]
		add_edge(g, {from = from if found else -1, from_name = name, value = value, next = -1})
	}
	// add_edge appends to step.out, never to the step list.
	for i in 0 ..< len(g.steps) {
		if !g.steps[i].authored {
			continue
		}
		for value in array_of(g.steps[i].object, "transitions") {
			add_edge(g, {from = i, from_name = g.steps[i].id, value = value, step_form = true, next = -1})
		}
	}
}

// Every step name a transition follows, also of refused kinds. A step of
// another workflow is not followed.
@(private)
followed :: proc(g: ^Graph, edge: Edge) -> (names: [5]string) {
	if edge.step_form {
		other := string_of(edge.value, "toWorkflowId")
		if other == "" || other == g.own_id {
			names[0] = string_of(edge.value, "toStepId")
		}
		names[1] = string_of(edge.value, "resumeStepId")
		if fanout := present(edge.value, "fanout"); fanout != nil {
			names[2] = string_of(fanout^, "joinStepId")
		}
		return
	}
	target := present(edge.value, "target")
	if target == nil {
		return
	}
	names[0] = string_of(target^, "toStepId")
	names[1] = string_of(target^, "targetStepId")
	names[2] = string_of(target^, "joinStepId")
	names[3] = string_of(target^, "resumeStepId")
	if string_of(target^, "workflowId") == g.own_id {
		names[4] = string_of(target^, "entryStepId")
	}
	return
}

@(private)
mark_reachable :: proc(j: Judge, g: ^Graph) {
	if g.entry < 0 {
		return
	}
	work := make([dynamic]int, 0, len(g.steps), j.s.a)
	g.steps[g.entry].reachable = true
	append(&work, g.entry)
	for head := 0; head < len(work); head += 1 {
		for e in g.steps[work[head]].out {
			names := followed(g, g.edges[e])
			for name in names {
				at, found := g.step_of[name]
				if name == "" || !found || g.steps[at].reachable {
					continue
				}
				g.steps[at].reachable = true
				append(&work, at)
			}
		}
	}
	g.reachable = len(work)
}

@(private)
judge_payload :: proc(j: Judge, tree: Node, where_: string) {
	stated_access := false
	for child in tree.children {
		if !judge_member(j, PAYLOAD_RULES[:], child, where_, "") {
			continue
		}
		switch child.key {
		case "nodeType":
			if child.text != "agent" {
				refuse(j, .Step_Kind, where_, "nodeType")
			}
		case "includeRuntimeVariablesInPrompt":
			// false counts as absent and never reaches this line.
			if child.text != "true" {
				refuse(j, .Invalid_Field, where_, child.key)
			}
		case "agentSandbox":
			stated_access = true
			check_value(j, child, where_, "")
		case "sessionPolicy":
			check_value(j, child, where_, "")
		case "input":
			for inner in child.children {
				if inner.key != "description" && !is_absent(inner) {
					report_add(j.r, .Input_Check_Not_Kept, where_, join(j.s.a, "input.", inner.key))
				}
			}
		case "output":
			for inner in child.children {
				if judge_member(j, OUTPUT_RULES[:], inner, where_, "output.") {
					report_add(j.r, .Output_Check_Not_Kept, where_, "output.jsonSchema")
				}
			}
		}
	}
	if !stated_access {
		report_add(j.r, .Full_Access, where_, "agentSandbox")
	}
}

@(private)
judge_node :: proc(j: Judge, w: Workflow, node: Node_Ref) {
	where_ := location(j.s.a, "node ", node.id)
	if !valid_id(node.id) {
		refuse(j, .Invalid_Field, where_, "id")
	}
	file_backed := present(node.entry, "nodeFile") != nil
	kind := present(node.entry, "kind")
	kind_ok := false
	if kind == nil {
		kind_ok = file_backed
	} else if kind.kind == .String {
		switch kind.text {
		case "agent":
			kind_ok = true
		case "task", "branch-judge", "loop-judge", "input", "output":
			kind_ok = file_backed
		}
	}
	// A shared node is refused by its own name.
	shared := kind == nil && present(node.entry, "nodeRef") != nil
	if !kind_ok && !shared {
		refuse(j, .Step_Kind, where_, "kind")
	}
	table := FILE_NODE_RULES[:] if file_backed else INLINE_NODE_RULES[:]
	stated_access := false
	for child in node.entry.children {
		if !judge_member(j, table, child, where_, "", !kind_ok) {
			continue
		}
		stated_access = stated_access || child.key == "agentSandbox"
		check_value(j, child, where_, "")
	}
	if !file_backed {
		if kind_ok && !stated_access {
			report_add(j.r, .Full_Access, where_, "agentSandbox")
		}
		return
	}
	if node.payload < 0 {
		refuse(j, .File_Unreadable, where_, "nodeFile")
		return
	}
	payload := w.payloads[node.payload]
	if payload.code != .None {
		refuse(j, payload.code, where_, payload.field, payload.detail)
	}
	if payload.has_tree {
		judge_payload(j, payload.tree, where_)
	}
}

@(private)
judge_step :: proc(j: Judge, g: ^Graph, step: Step) {
	where_ := location(j.s.a, "step ", step.id)
	if step.authored {
		for child in step.object.children {
			if judge_member(j, STEP_RULES[:], child, where_, "") {
				check_value(j, child, where_, "")
			}
		}
	}
	if step.node not_in g.node_of {
		refuse(j, .Missing_Reference, where_, "nodeId")
	}
}

@(private)
judge_label :: proc(j: Judge, value: Node, where_: string) {
	for child in value.children {
		if is_absent(child) || child.key != "label" && child.key != "condition" {
			continue
		}
		if child.kind != .String {
			refuse(j, .Invalid_Field, where_, child.key)
		} else if child.key == "condition" || child.text != "always" && child.text != "true" {
			refuse(j, .Branch, where_, child.key)
		}
	}
}

// The destination of a plain local transition, or a finding.
@(private)
local_destination :: proc(j: Judge, g: ^Graph, value: Node, where_, prefix: string) -> int {
	name := string_of(value, "toStepId")
	if at, found := g.step_of[name]; found {
		return at
	}
	refuse(j, .Missing_Reference, where_, key_name(j, prefix, "toStepId"))
	return -1
}

@(private)
judge_step_edge :: proc(j: Judge, g: ^Graph, edge: ^Edge, where_: string) {
	refused := false
	for child in edge.value.children {
		if is_absent(child) {
			continue
		}
		switch child.key {
		case "toStepId", "label", "condition", "resumeStepId":
		case "toWorkflowId":
			refuse(j, .Other_Workflow, where_, child.key)
			refused = true
		case "fanout":
			refuse(j, .Fan_Out, where_, child.key)
			refused = true
		case "dynamicWorkflow":
			refuse(j, .Dynamic_Workflow, where_, child.key)
			refused = true
		case:
			refuse(j, .Unknown_Field, where_, child.key)
		}
	}
	judge_label(j, edge.value, where_)
	if refused {
		return
	}
	if present(edge.value, "resumeStepId") != nil {
		refuse(j, .Invalid_Field, where_, "resumeStepId")
	}
	edge.next = local_destination(j, g, edge.value, where_, "")
}

@(private)
judge_root_edge :: proc(j: Judge, g: ^Graph, edge: ^Edge, where_: string) {
	for child in edge.value.children {
		if !is_absent(child) && child.key != "fromStepId" && child.key != "target" {
			refuse(j, .Unknown_Field, where_, child.key)
		}
	}
	target := present(edge.value, "target")
	if target == nil || target.kind != .Object {
		refuse(j, .Invalid_Field, where_, "target")
		return
	}
	judge_label(j, target^, where_)
	switch string_of(target^, "kind") {
	case "local":
		for child in target.children {
			switch child.key {
			case "kind", "toStepId", "label", "condition":
			case:
				if !is_absent(child) {
					refuse(j, .Unknown_Field, where_, join(j.s.a, "target.", child.key))
				}
			}
		}
		edge.next = local_destination(j, g, target^, where_, "target.")
	case "crossWorkflow":
		refuse(j, .Other_Workflow, where_, "target.kind")
	case "dynamicWorkflow":
		refuse(j, .Dynamic_Workflow, where_, "target.kind")
	case "fanout":
		refuse(j, .Fan_Out, where_, "target.kind")
	case:
		refuse(j, .Invalid_Field, where_, "target.kind")
	}
}

@(private)
judge_edges :: proc(j: Judge, g: ^Graph) {
	outgoing := make([]int, len(g.steps), j.s.a)
	if len(outgoing) != len(g.steps) {
		return
	}
	for &edge in g.edges {
		if edge.from >= 0 && !g.steps[edge.from].reachable {
			continue
		}
		where_ := location(j.s.a, "step ", edge.from_name)
		if edge.from < 0 {
			refuse(j, .Missing_Reference, where_, "fromStepId")
		} else {
			outgoing[edge.from] += 1
			if outgoing[edge.from] > 1 {
				refuse(j, .Branch, where_, "transitions")
			}
		}
		if edge.value.kind != .Object {
			refuse(j, .Invalid_Field, where_, "transitions")
		} else if edge.step_form {
			judge_step_edge(j, g, &edge, where_)
		} else {
			judge_root_edge(j, g, &edge, where_)
		}
	}
}

// Depth first over the local transitions of reachable steps.
@(private)
find_loop :: proc(j: Judge, g: ^Graph) {
	Frame :: struct {
		step, at: int,
	}
	color := make([]u8, len(g.steps), j.s.a)
	if len(color) != len(g.steps) {
		return
	}
	stack := make([dynamic]Frame, j.s.a)
	for start in 0 ..< len(g.steps) {
		if color[start] != 0 || !g.steps[start].reachable {
			continue
		}
		color[start] = 1
		append(&stack, Frame{start, 0})
		for len(stack) > 0 {
			top := &stack[len(stack) - 1]
			step := top.step
			if top.at >= len(g.steps[step].out) {
				color[step] = 2
				pop(&stack)
				continue
			}
			next := g.edges[g.steps[step].out[top.at]].next
			top.at += 1
			// top is not read after the append below, which may move it.
			if next < 0 {
				continue
			}
			switch color[next] {
			case 0:
				color[next] = 1
				append(&stack, Frame{next, 0})
			case 1:
				refuse(j, .Loop, location(j.s.a, "step ", g.steps[next].id), "transitions")
				return
			}
		}
	}
}

// ok is false when the graph is too large to judge further.
@(private)
judge_workflow :: proc(j: Judge, w: Workflow) -> (g: Graph, ok: bool) {
	judge_workflow_keys(j, w.root)
	if !within_limits(j, w.root) {
		return
	}
	g.steps = make([dynamic]Step, j.s.a)
	g.edges = make([dynamic]Edge, j.s.a)
	g.nodes = make([dynamic]Node_Ref, j.s.a)
	g.step_of = make(map[string]int, 8, j.s.a)
	g.node_of = make(map[string]int, 8, j.s.a)
	g.own_id = string_of(w.root, "id")
	if g.own_id == "" {
		g.own_id = string_of(w.root, "workflowId")
	}
	collect_nodes(j, &g, w)
	collect_steps(j, &g, w.root)
	find_entry(j, &g, w.root)
	collect_edges(j, &g, w.root)
	// A failed allocation can leave the lists and maps out of step.
	if j.s.watched.failed {
		return
	}
	mark_reachable(j, &g)
	for step in g.steps {
		if !step.reachable {
			continue
		}
		if at, found := g.node_of[step.node]; found {
			g.nodes[at].used = true
		}
	}
	for node in g.nodes {
		if node.used {
			judge_node(j, w, node)
		} else {
			report_add(j.r, .Node_Not_Used, location(j.s.a, "node ", node.id), "")
		}
	}
	for step in g.steps {
		if step.reachable {
			judge_step(j, &g, step)
		} else {
			report_add(j.r, .Step_Not_Reached, location(j.s.a, "step ", step.id), "")
		}
	}
	judge_edges(j, &g)
	find_loop(j, &g)
	if g.reachable > MAX_STEPS {
		refuse(j, .Too_Many_Steps, "workflow", "steps", "more than 127 reachable steps")
		return g, false
	}
	return g, true
}
