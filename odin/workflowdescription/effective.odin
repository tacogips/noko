package workflowdescription

import "core:mem"
import "core:slice"
import "../agentaccess"
import fp "../flowplan"

Origin :: enum u8 {Registered, File}

// The revision is always from the original compilation.
Snapshot_Key :: struct {
	origin: Origin,
	authority: [16]u8,
	id: string,
	sequence: i64,
	revision: [32]u8,
}

Effort :: enum u8 {Low, Medium, High, Xhigh}

Agent_Route :: struct {
	backend, default_model: string,
	access: bit_set[agentaccess.Level; u8],
	models: []string,
	efforts: bit_set[Effort; u8],
	sandboxes: []Sandbox_Selection,
}

Host_Names :: struct {
	available: bool,
	names: []string,
}

// All records are read-only borrows for the synchronous validation call.
Inventory :: struct {
	available: bool,
	key: Snapshot_Key,
	caps: fp.Capabilities,
	agent: Agent_Route,
	host: Host_Names,
}

// Only a checked observation reaches this adapter. required names borrow the
// plan and may be used during the call. Returned records must live through
// describe_with_source. The adapter does not receive the source or a plan handle.
Inventory_Source :: struct {
	ctx: rawptr,
	read: proc(ctx: rawptr, key: Snapshot_Key, executable, agents, local_host: bool, required: []string) -> (Inventory, Refusal),
}

describe_checked :: proc(request: Request, rights: Rights, subject: Subject, inventory: Inventory, a: mem.Allocator) -> (Report, Refusal) {
	return describe_impl(request, rights, subject, inventory, {}, false, a)
}

describe_with_source :: proc(request: Request, rights: Rights, subject: Subject, source: Inventory_Source, a: mem.Allocator) -> (Report, Refusal) {
	return describe_impl(request, rights, subject, {}, source, false, a)
}

@(private)
compile_overlay :: proc(source: []u8, original: ^fp.Plan, patch: Value, a: mem.Allocator) -> (fp.Plan, Refusal) {
	need_overlay := false
	for entry, i in patch.items {
		if len(entry.items) == 0 {continue}
		index, found := fp.find_node(original, patch.keys[i])
		if !found {return nil, .Unknown_Node}
		node, ok := fp.node(original, index)
		if !ok || node.kind != .Agent {return nil, .Unsupported_Executable}
		if member_index(entry, agentaccess.KEY) >= 0 {need_overlay = true}
		if backend := member_index(entry, "executionBackend"); backend >= 0 {
			route, _ := find_backend(entry.items[backend].text)
			if !route.cli {
				if member_index(entry, agentaccess.KEY) >= 0 {return nil, .Unsupported_Executable}
				need_overlay = true
			}
		}
	}
	if !need_overlay {return nil, .None}

	input, err := parse_document(string(source), a)
	if err != .None {return nil, .Out_Of_Memory if err == .Out_Of_Memory else .Invalid}
	defer destroy_document(&input)
	nodes := member_index(input.root, "nodes")
	if nodes < 0 {return nil, .Invalid}
	changed := false
	for &node in input.root.items[nodes].items {
		id := member_index(node, "id")
		i := member_index(patch, node.items[id].text)
		if i < 0 {continue}
		entry := patch.items[i]
		old := member_index(node, agentaccess.KEY)
		if field := member_index(entry, agentaccess.KEY); field >= 0 {
			if old >= 0 && node.items[old].text == entry.items[field].text {continue}
			if !set_member(&node, agentaccess.KEY, entry.items[field]) {return nil, .Out_Of_Memory}
			changed = true
		} else if backend := member_index(entry, "executionBackend"); backend >= 0 {
			route, _ := find_backend(entry.items[backend].text)
			if !route.cli && old >= 0 {
				remove_member(&node, agentaccess.KEY)
				changed = true
			}
		}
	}
	if !changed {return nil, .None}
	w: Writer
	w.bytes.allocator = a
	defer {
		mem.zero_slice(w.bytes[:])
		delete(w.bytes)
	}
	encode(&w, input.root, false, 0)
	if w.out_of_memory {return nil, .Out_Of_Memory}
	if w.too_large || len(w.bytes) > MAX_DOCUMENT {return nil, .Too_Large}
	plan, diagnostic := fp.compile_checked(w.bytes[:], nil, a)
	if diagnostic.code != .None {return nil, compile_refusal(diagnostic)}
	return plan, .None
}

@(private)
compile_refusal :: proc(d: fp.Diagnostic) -> Refusal {
	return .Out_Of_Memory if d.code == .Out_Of_Memory else .Invalid
}

@(private)
route_valid :: proc(route: Agent_Route) -> bool {
	backend, known := find_backend(route.backend)
	if !known || backend.canonical != route.backend || route.default_model == "" {return false}
	for name, i in route.models {
		if name == "" || slice.contains(route.models[:i], name) {return false}
	}
	for selection, i in route.sandboxes {
		if slice.contains(route.sandboxes[:i], selection) {return false}
	}
	return true
}

@(private)
effort_value :: proc(value: string) -> Effort {
	switch value {
	case "low": return .Low
	case "medium": return .Medium
	case "high": return .High
	case "xhigh": return .Xhigh
	}
	unreachable()
}

// The array index binds each typed requirement to its compiled node. Presence
// of a field remains significant even when it selects a route default.
@(private)
Agent_Requirement :: struct {
	present, remove_access: bool,
	backend, model: string,
	access: agentaccess.Level,
	effort: Maybe(Effort),
	sandbox: Maybe(Sandbox_Selection),
}

@(private)
agent_requirement :: proc(node: fp.Node_View, payload: Value) -> (requirement: Agent_Requirement, refusal: Refusal) {
	requirement.present = true
	requirement.access = node.access.level
	if i := member_index(payload, "executionBackend"); i >= 0 {
		requirement.backend = payload.items[i].text
		backend, known := find_backend(requirement.backend)
		if !known {return {}, .Unsupported_Executable}
		if !backend.cli {
			if member_index(payload, agentaccess.KEY) >= 0 {return {}, .Unsupported_Executable}
			requirement.remove_access = true
			requirement.access = .Locked
		}
	}
	if i := member_index(payload, "model"); i >= 0 {requirement.model = payload.items[i].text}
	if i := member_index(payload, "effort"); i >= 0 {requirement.effort = effort_value(payload.items[i].text)}
	if i := member_index(payload, "sandbox"); i >= 0 {
		selection, valid := sandbox_selection(payload.items[i])
		if !valid {return {}, .Unsupported_Sandbox}
		requirement.sandbox = selection
	}
	return requirement, .None
}

@(private)
check_agent :: proc(requirement: Agent_Requirement, route: Agent_Route) -> bool {
	if requirement.backend != "" && requirement.backend != route.backend {return false}
	backend, _ := find_backend(route.backend)
	if requirement.remove_access == backend.cli || requirement.access not_in route.access {return false}
	if requirement.model != "" && requirement.model != route.default_model &&
	   !slice.contains(route.models, requirement.model) {return false}
	if effort, stated := requirement.effort.?; stated && effort not_in route.efforts {return false}
	if sandbox, stated := requirement.sandbox.?; stated && !slice.contains(route.sandboxes, sandbox) {return false}
	return true
}

@(private)
execute_check :: proc(plan: ^fp.Plan, info: fp.Summary, payloads: Value, inventory: Inventory) -> Refusal {
	requirements: [128]Agent_Requirement
	if info.nodes > len(requirements) {return .Invalid}
	for i in 0 ..< info.nodes {
		index := fp.Node_Index(i)
		node, ok := fp.node(plan, index)
		if !ok {return .Invalid}
		if node.kind != .Agent {continue}
		at := member_index(payloads, node.id)
		payload := payloads.items[at] if at >= 0 else Value{}
		requirement, problem := agent_requirement(node, payload)
		if problem != .None {return problem}
		requirements[index] = requirement
	}
	if !inventory.available || fp.admit(plan, inventory.caps).code != .None {return .Not_Executable}
	if info.agents != 0 && !route_valid(inventory.agent) {return .Not_Executable}
	for requirement in requirements[:info.nodes] {
		if requirement.present && !check_agent(requirement, inventory.agent) {return .Not_Executable}
	}
	return .None
}

@(private)
check_host :: proc(required: []string, host: Host_Names, strict: bool, a: mem.Allocator) -> (Warning, [dynamic]u8, Refusal) {
	if !host.available {
		if strict {return .None, {}, .Host_Unavailable}
		return .Host_Unavailable, {}, .None
	}
	for name, i in host.names {
		if !fp.valid_environment_name(name) || slice.contains(host.names[:i], name) {
			return .None, {}, .Host_Unavailable
		}
	}
	w: Writer
	w.bytes.allocator = a
	separator := "warning: missing required environment: "
	for name in required {
		if slice.contains(host.names, name) {continue}
		put(&w, separator)
		put(&w, name)
		separator = ", "
	}
	if len(w.bytes) > 0 {put(&w, "\n")}
	if w.out_of_memory || w.too_large {
		delete(w.bytes)
		return .None, {}, .Out_Of_Memory if w.out_of_memory else .Too_Large
	}
	if len(w.bytes) == 0 {return .None, w.bytes, .None}
	return .Missing_Environment, w.bytes, .Host_Missing if strict else .None
}

@(private)
required_names :: proc(plan: ^fp.Plan, storage: []string) -> []string {
	count := 0
	for i in 0 ..< len(storage) {
		name, ok := fp.required_environment(plan, u32(i))
		if !ok {break}
		storage[i] = name
		count += 1
	}
	names := storage[:count]
	slice.sort(names)
	return names
}
