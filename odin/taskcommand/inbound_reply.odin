package taskcommand

// The closed, effect-free definition used by the catalog's inbound selection.
// This package cannot acquire a grant, create a session or send a reply.

import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import ds "../datastep"

INBOUND_REPLY_PLUGIN :: "noko/chat-reply-worker"
INBOUND_MAX_NODES :: 128
INBOUND_MAX_STEPS :: 128
INBOUND_MAX_SOURCE_BYTES :: 1024 * 1024
INBOUND_MAX_ID_BYTES :: 128
INBOUND_MAX_REPLY_BYTES :: 4096

Inbound_Node_Kind :: enum u8 {Invalid, Compose, Data, Reply}

Inbound_Node :: struct {
	id: string,
	kind: Inbound_Node_Kind,
	data: Node, // the existing, validated compose or data configuration
	text_template: string,
}

Inbound_Step :: struct {id: string, node, next: int}

Inbound_Workflow :: struct {
	id: string,
	nodes: []Inbound_Node,
	steps: []Inbound_Step,
	reply_step, reachable: int,
}

Inbound_Parse :: enum u8 {Invalid, Malformed, Ordinary, Worker, Out_Of_Memory}

// The shared JSON and node parsers return bool. Preserve allocator failure
// separately from a syntax error, including allocations in data_config.
@(private = "file")
Inbound_Allocation :: struct {backing: mem.Allocator, failed: bool}

@(private = "file")
inbound_allocate :: proc(
	user: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old: rawptr, old_size: int, loc := #caller_location,
) -> ([]u8, mem.Allocator_Error) {
	state := (^Inbound_Allocation)(user)
	bytes, error := state.backing.procedure(state.backing.data, mode, size, alignment, old, old_size, loc)
	if error != nil {
		#partial switch mode {
		case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
			state.failed = true
		}
	}
	return bytes, error
}

// The result borrows source spans and arena storage. Both must stay alive.
// scratch backs temporary data validation and never owns result allocations.
inbound_parse :: proc(id, source: string, arena, scratch: mem.Allocator) -> (Inbound_Workflow, Inbound_Parse) {
	if len(source) == 0 || len(source) > INBOUND_MAX_SOURCE_BYTES {return {}, .Malformed}
	output := Inbound_Allocation{backing = arena}
	temporary := Inbound_Allocation{backing = scratch}
	a := mem.Allocator{inbound_allocate, &output}
	context.allocator = mem.Allocator{inbound_allocate, &temporary}
	root, parsed := json_parse_internal(source, a, true)
	if output.failed || temporary.failed {return {}, .Out_Of_Memory}
	if !parsed || root.kind != .Object {return {}, .Malformed}
	if _, formatted := json_get(root, "format"); formatted {return {}, .Ordinary}
	graph, ok := inbound_graph(root, id, a)
	if output.failed || temporary.failed {return {}, .Out_Of_Memory}
	if !ok {return {}, .Invalid}
	return graph, .Worker
}

@(private = "file")
inbound_id :: proc(id: string) -> bool {
	if len(id) == 0 || len(id) > INBOUND_MAX_ID_BYTES {return false}
	for c, i in transmute([]u8)id {
		alnum := (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')
		if !alnum && (i == 0 || (c != '.' && c != '_' && c != '-')) {return false}
		if c == '.' && i > 0 && id[i-1] == '.' {return false}
	}
	return true
}

@(private = "file")
inbound_node :: proc(item: Json, a: mem.Allocator) -> (result: Inbound_Node, ok: bool) {
	if !members_within(item, {"id", "kind", "pluginId", "version", "config"}) {return {}, false}
	id := name_of(item, "id") or_return
	kind := name_of(item, "kind") or_return
	plugin := name_of(item, "pluginId") or_return
	if !inbound_id(id) || kind != "plugin" {return {}, false}
	if plugin == INBOUND_REPLY_PLUGIN {
		if version, given := json_get(item, "version"); given &&
		   (version.kind != .String || version.text != PLUGIN_VERSION) {return {}, false}
		config := json_get(item, "config") or_return
		if !members_within(config, {"textTemplate"}) {return {}, false}
		text := json_string(config, "textTemplate") or_return
		if !inbound_template_valid(text) {return {}, false}
		return {id = id, kind = .Reply, text_template = text}, true
	}
	if plugin != COMPOSE_PLUGIN && registered_data_op(plugin) == .Invalid {return {}, false}
	data := parse_node(item, id, "", a) or_return
	return {id = id, kind = .Compose if data.kind == .Compose else .Data, data = data}, true
}

@(private = "file")
inbound_step_index :: proc(steps: []Inbound_Step, id: string) -> int {
	for step, i in steps {
		if step.id == id {return i}
	}
	return NO_STEP
}

@(private = "file")
inbound_edge :: proc(steps: []Inbound_Step, from: int, edge: Json) -> bool {
	to := name_of(edge, "toStepId") or_return
	target := inbound_step_index(steps, to)
	if steps[from].next != NO_STEP || target == NO_STEP {return false}
	steps[from].next = target
	return true
}

@(private = "file")
inbound_graph :: proc(root: Json, expected: string, a: mem.Allocator) -> (result: Inbound_Workflow, ok: bool) {
	if !members_within(root, {"id", "nodes", "steps", "transitions"}) {return {}, false}
	id := name_of(root, "id") or_return
	if id != expected || !inbound_id(id) {return {}, false}
	node_list := json_get(root, "nodes") or_return
	step_list := json_get(root, "steps") or_return
	if node_list.kind != .Array || len(node_list.items) == 0 || len(node_list.items) > INBOUND_MAX_NODES ||
	   step_list.kind != .Array || len(step_list.items) == 0 || len(step_list.items) > INBOUND_MAX_STEPS {return {}, false}
	nodes, ne := make([]Inbound_Node, len(node_list.items), a)
	if ne != nil {return {}, false}
	reply_node := NO_STEP
	for item, i in node_list.items {
		node := inbound_node(item, a) or_return
		for earlier in nodes[:i] {
			if earlier.id == node.id {return {}, false}
		}
		if node.kind == .Reply {
			if reply_node != NO_STEP {return {}, false}
			reply_node = i
		}
		nodes[i] = node
	}
	if reply_node == NO_STEP {return {}, false}

	steps, se := make([]Inbound_Step, len(step_list.items), a)
	if se != nil {return {}, false}
	reply_step := NO_STEP
	for item, i in step_list.items {
		if !members_within(item, {"id", "nodeId", "transitions"}) {return {}, false}
		step_id := name_of(item, "id") or_return
		node_id := name_of(item, "nodeId") or_return
		if !inbound_id(step_id) || inbound_step_index(steps[:i], step_id) != NO_STEP {return {}, false}
		node_index := NO_STEP
		for node, j in nodes {
			if node.id == node_id {node_index = j; break}
		}
		if node_index == NO_STEP {return {}, false}
		if node_index == reply_node {
			if reply_step != NO_STEP {return {}, false}
			reply_step = i
		}
		steps[i] = {id = step_id, node = node_index, next = NO_STEP}
	}
	if reply_step == NO_STEP {return {}, false}
	for item, i in step_list.items {
		list, given := json_get(item, "transitions")
		if !given {continue}
		if list.kind != .Array || len(list.items) > 1 {return {}, false}
		for edge in list.items {
			if !members_within(edge, {"toStepId"}) || !inbound_edge(steps, i, edge) {return {}, false}
		}
	}
	if list, given := json_get(root, "transitions"); given {
		if list.kind != .Array || len(list.items) > len(steps) {return {}, false}
		for edge in list.items {
			if !members_within(edge, {"fromStepId", "toStepId"}) {return {}, false}
			from := name_of(edge, "fromStepId") or_return
			index := inbound_step_index(steps, from)
			if index == NO_STEP || !inbound_edge(steps, index, edge) {return {}, false}
		}
	}
	if steps[reply_step].next != NO_STEP {return {}, false}
	reachable := 0
	for _, start in steps {
		at, visits, last := start, 0, NO_STEP
		for at != NO_STEP && visits < len(steps) {
			last = at
			at = steps[at].next
			visits += 1
		}
		if at != NO_STEP {return {}, false}
		if start == 0 {
			if last != reply_step {return {}, false}
			reachable = visits
		}
	}
	return {id = id, nodes = nodes, steps = steps, reply_step = reply_step, reachable = reachable}, true
}

@(private = "file")
inbound_template_part :: proc(rest: ^string) -> (literal, path: string, ok: bool) {
	open := strings.index(rest^, "{{")
	close := strings.index(rest^, "}}")
	if open < 0 {
		if close >= 0 {return "", "", false}
		literal, rest^ = rest^, ""
		return literal, "", true
	}
	if close < open + 2 {return "", "", false}
	path = strings.trim_space(rest^[open+2:close])
	prev: u8 = '.'
	for c in transmute([]u8)path {
		switch c {
		case 'A'..='Z', 'a'..='z', '0'..='9', '_', '-':
		case '.':
			if prev == '.' {return "", "", false}
		case: return "", "", false
		}
		prev = c
	}
	if prev == '.' {return "", "", false}
	for root in ([2]string{"input", "inbox.latest.output.payload"}) {
		if path == root || (strings.has_prefix(path, root) && path[len(root)] == '.') {
			literal, rest^ = rest^[:open], rest^[close+2:]
			return literal, path, true
		}
	}
	return "", "", false
}

@(private = "file")
inbound_template_valid :: proc(template: string) -> bool {
	if len(template) > INBOUND_MAX_SOURCE_BYTES || !utf8.valid_string(template) || strings.index_byte(template, 0) >= 0 {return false}
	rest := template
	for rest != "" {
		if _, _, ok := inbound_template_part(&rest); !ok {return false}
	}
	return true
}

// Render a terminal reply into caller storage. input is the terminal step's
// object. Paths insert strings directly and other values as compact JSON.
// A blank render uses the established fallback order. The limit counts UTF-8
// bytes. Effect authority is checked by
// the serve owner separately. The result borrows buffer.
inbound_reply_text :: proc(template: string, input: Json, buffer: []u8) -> (result: string, ok: bool) {
	budget: Inbound_Budget
	if input.kind != .Object || !inbound_value_budget(&budget, input, 0) ||
	   !inbound_template_valid(template) {return "", false}
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch)
	defer mem.dynamic_arena_destroy(&scratch)
	arena := mem.dynamic_arena_allocator(&scratch)
	dst := buffer[:min(len(buffer), INBOUND_MAX_REPLY_BYTES)]
	rest, used := template, 0
	for rest != "" {
		literal, path, valid := inbound_template_part(&rest)
		if !valid || len(literal) > len(dst)-used {return "", false}
		used += copy(dst[used:], literal)
		if path == "" {continue}
		root := "input" if path == "input" || strings.has_prefix(path, "input.") else "inbox.latest.output.payload"
		value := input
		if len(path) > len(root) {
			path = path[len(root)+1:]
			for part in strings.split_iterator(&path, ".") {
				value = json_get(value, part) or_return
			}
		}
		if value.kind == .String {
			if len(value.text) > len(dst)-used {return "", false}
			used += copy(dst[used:], value.text)
		} else {
			builder := strings.builder_from_bytes(dst[used:])
			if !json_write(&builder,value,false,arena) {return "", false}
			used += len(strings.to_string(builder))
		}
	}
	text := string(dst[:used])
	if strings.trim_space(text) == "" {
		payload, _ := json_get(input, "payload")
		for object in ([2]Json{input, payload}) {
			for key in ([2]string{"replyText", "text"}) {
				if value, found := json_string(object, key); found && strings.trim_space(value) != "" {
					text = value
					break
				}
			}
			if strings.trim_space(text) != "" {break}
		}
	}
	if strings.trim_space(text) == "" || len(text) > len(dst) ||
	   !utf8.valid_string(text) || strings.index_byte(text, 0) >= 0 {return "", false}
	copy(dst, text)
	return string(dst[:len(text)]), true
}

// Execute only the bounded pure prefix. A successor receives the preceding
// step's output object, never merged state. The returned step input borrows
// input and arena storage. The caller owns the effect and its session.
inbound_reply_input :: proc(graph: Inbound_Workflow, input: Json, stop: ds.Stop, scratch, arena: mem.Allocator) -> (result: Json, ok: bool) {
	if graph.reachable < 1 || graph.reachable > INBOUND_MAX_STEPS {return {}, false}
	current, at := input, 0
	for _ in 0 ..< graph.reachable {
		if at < 0 || at >= len(graph.steps) || current.kind != .Object ||
		   (stop.check != nil && stop.check(stop.ctx)) {return {}, false}
		budget := Inbound_Budget{stop = stop}
		if !inbound_value_budget(&budget, current, 0) {return {}, false}
		step := graph.steps[at]
		if step.node < 0 || step.node >= len(graph.nodes) {return {}, false}
		node := graph.nodes[step.node]
		if node.kind == .Reply {
			if at != graph.reply_step || step.next != NO_STEP {return {}, false}
			return current, true
		}
		keys, ke := make([dynamic]string, len(current.keys), arena)
		if ke != nil {return {}, false}
		values, ve := make([dynamic]Json, len(current.items), arena)
		if ve != nil {return {}, false}
		copy(keys[:], current.keys)
		copy(values[:], current.items)
		bindings := Variables{keys = keys, items = values}
		switch node.kind {
		case .Compose:
			current = compose(node.data.payload, &bindings, arena) or_return
		case .Data:
			data := evaluate_data(node.data, &bindings, stop, scratch, arena) or_return
			current = data.value
		case .Invalid, .Reply:
			return {}, false
		}
		at = step.next
	}
	return {}, false
}

@(private = "file")
Inbound_Budget :: struct {bytes, nodes: int, stop: ds.Stop}

@(private = "file")
inbound_charge :: proc(b: ^Inbound_Budget, bytes: int) -> bool {
	if bytes > ds.MAX_VALUE_BYTES - b.bytes {return false}
	b.bytes += bytes
	return true
}

@(private = "file")
inbound_string_budget :: proc(b: ^Inbound_Budget, text: string) -> bool {
	if !inbound_charge(b, 2) || !inbound_charge(b, len(text)) {return false}
	for c, i in transmute([]u8)text {
		if i % 65536 == 0 && b.stop.check != nil && b.stop.check(b.stop.ctx) {return false}
		if c < 32 && !inbound_charge(b, 5) {return false}
		if (c == '"' || c == '\\') && !inbound_charge(b, 1) {return false}
	}
	return true
}

@(private = "file")
inbound_value_budget :: proc(b: ^Inbound_Budget, value: Json, depth: int) -> bool {
	if depth > ds.MAX_PARSE_DEPTH || b.nodes >= ds.MAX_NODES {return false}
	if b.nodes % 1024 == 0 && b.stop.check != nil && b.stop.check(b.stop.ctx) {return false}
	b.nodes += 1
	switch value.kind {
	case .Null: return inbound_charge(b, 4)
	case .Bool: return inbound_charge(b, 4 if value.boolean else 5)
	case .Number: return inbound_charge(b, len(value.text))
	case .String: return inbound_string_budget(b, value.text)
	case .Array, .Object:
		object := value.kind == .Object
		if object && len(value.keys) != len(value.items) {return false}
		if !inbound_charge(b, 2) {return false}
		for item, i in value.items {
			if i > 0 && !inbound_charge(b, 1) {return false}
			if object && (!inbound_string_budget(b, value.keys[i]) || !inbound_charge(b, 1)) {return false}
			if !inbound_value_budget(b, item, depth+1) {return false}
		}
		return true
	}
	return false
}
