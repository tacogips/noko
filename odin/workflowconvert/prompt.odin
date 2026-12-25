package workflowconvert

// Placeholders and the one authored text of an agent step.

import "core:fmt"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"
import cli "../workflowcli"

@(private)
SCHEMA_LEAD :: "Return only a JSON value matching this schema: "
@(private)
INPUT_SUFFIX :: "\n\nInput:\n"
@(private)
MAX_NAME :: 128

// What a placeholder of one step may name.
@(private)
Values :: struct {
	workflow_id, description, step_id, role: string,
	variables:                               map[string]Node,
	// Variables already reported, so a repeated placeholder costs nothing.
	// lifetime: the map lives in the frame that made these Values.
	noted:                                   ^map[string]bool,
}

@(private)
Composed :: struct {
	text:     string,
	constant: bool, // constant input, else prefix with the Input suffix
}

@(private)
name_byte :: proc "contextless" (c: u8) -> bool {
	return c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '_' || c == '.' || c == '-'
}

@(private)
skip_white :: proc(text: string, at: int) -> int {
	i := at
	for i < len(text) {
		r, size := utf8.decode_rune_in_string(text[i:])
		if !unicode.is_space(r) {
			break
		}
		i += size
	}
	return i
}

// The name and the end of a `{{ name }}` that starts at `at`.
@(private)
placeholder_at :: proc(text: string, at: int) -> (name: string, end: int, ok: bool) {
	if at + 1 >= len(text) || text[at] != '{' || text[at + 1] != '{' {
		return
	}
	start := skip_white(text, at + 2)
	stop := start
	for stop < len(text) && name_byte(text[stop]) {
		stop += 1
	}
	if stop == start {
		return
	}
	close := skip_white(text, stop)
	if close + 1 >= len(text) || text[close] != '}' || text[close + 1] != '}' {
		return
	}
	return text[start:stop], close + 2, true
}

@(private)
plain_integer :: proc(text: string) -> bool {
	digits := strings.trim_prefix(text, "-")
	if digits == "" {
		return false
	}
	for c in transmute([]u8)digits {
		if c < '0' || c > '9' {
			return false
		}
	}
	return true
}

// found is false for a name that has no fixed value.
@(private)
lookup :: proc(j: Judge, v: Values, name, where_: string) -> (value: string, found: bool) {
	switch name {
	case "workflowId":
		return v.workflow_id, true
	case "workflowDescription":
		return v.description, true
	case "nodeId", "_rielaInput.stepId":
		return v.step_id, true
	case "nodeKind":
		return v.role, true
	case "availableMemories":
		return `{"node":[],"workflow":[]}`, true
	case "memoryCommandHelp":
		return "", true
	}
	variable, known := v.variables[name]
	if !known {
		return "", false
	}
	#partial switch variable.kind {
	case .String:
	case .Scalar:
		if variable.text != "true" && variable.text != "false" && !plain_integer(variable.text) {
			return "", false
		}
	case:
		return "", false
	}
	if name not_in v.noted^ {
		v.noted[name] = true
		field := join(j.s.a, "variables.", name)
		if strings.index_byte(variable.text, 0) >= 0 {
			refuse(j, .Prompt_Not_Text, where_, field)
		} else {
			report_add(j.r, .Variable_Fixed, where_, field)
		}
	}
	return variable.text, true
}

// Inserted values are not scanned again. An unknown name is refused, not
// rendered empty. too_long stops output above the file limit.
@(private)
render :: proc(j: Judge, v: Values, text, where_, field: string) -> (result: string, too_long: bool) {
	out := strings.builder_make(j.s.a)
	i := 0
	for i < len(text) {
		piece := text[i:i + 1]
		next := i + 1
		if name, end, ok := placeholder_at(text, i); ok {
			value, found := lookup(j, v, name, where_)
			if !found {
				refuse(j, .Prompt_Placeholder, where_, field, name[:min(len(name), MAX_NAME)])
			}
			piece, next = value, end
		}
		if len(piece) > MAX_FILE_BYTES - strings.builder_len(out) {
			return "", true
		}
		strings.write_string(&out, piece)
		i = next
	}
	// lifetime: the builder's buffer belongs to the arena.
	return strings.to_string(out), false
}

@(private)
Part :: struct {
	text, where_, field: string,
}

@(private)
first_string :: proc(object: Node, keys: ..string) -> (text, key: string) {
	for name in keys {
		if value := string_of(object, name); value != "" {
			return value, name
		}
	}
	return "", ""
}

@(private)
schema_of :: proc(entry, payload: Node) -> ^Node {
	if output := present(payload, "output"); output != nil {
		if schema := present(output^, "jsonSchema"); schema != nil {
			return schema
		}
	}
	if schema := present(entry, "jsonSchema"); schema != nil {
		return schema
	}
	return present(entry, "outputSchema")
}

// entry is the node entry, payload its node file or a zero scalar.
@(private)
compose :: proc(j: Judge, root: Node, step: Step, entry, payload: Node, node_id: string) -> (result: Composed, ok: bool) {
	node_where := location(j.s.a, "node ", node_id)
	step_where := location(j.s.a, "step ", step.id)
	role := "task"
	if step.authored {
		if authored := string_of(step.object, "role"); authored != "" {
			role = authored
		}
	}
	description := string_of(root, "description")
	workflow_id := string_of(root, "id")
	if workflow_id == "" {
		workflow_id = string_of(root, "workflowId")
	}
	noted := make(map[string]bool, 8, j.s.a)
	values := Values{
		workflow_id = workflow_id,
		description = description,
		step_id     = step.id,
		role        = role,
		variables   = make(map[string]Node, 8, j.s.a),
		noted       = &noted,
	}
	if variables := present(payload, "variables"); variables != nil && variables.kind == .Object {
		for variable in variables.children {
			values.variables[variable.key] = variable
		}
	}
	// A node file replaces the inline prompt keys of its entry.
	source := payload if payload.kind == .Object else entry

	parts: [5]Part
	if prompts := present(root, "prompts"); prompts != nil {
		parts[0] = {string_of(prompts^, "workerSystemPromptTemplate"), "workflow", "prompts.workerSystemPromptTemplate"}
	}
	system, system_key := first_string(source, "systemPrompt", "systemPromptTemplate")
	if system != "" {
		parts[1] = {system, node_where, system_key}
		report_add(j.r, .System_Prompt_Joined, node_where, system_key)
	}
	parts[3] = {string_of(source, "sessionStartPromptTemplate"), node_where, "sessionStartPromptTemplate"}
	main, main_key := first_string(source, "prompt", "promptTemplate")
	main_where := node_where
	if main == "" && step.authored {
		main, main_key, main_where = string_of(step.object, "description"), "description", step_where
	}
	if main == "" {
		main, main_key, main_where = description, "description", "workflow"
	}
	parts[4] = {main, main_where, main_key}

	out := strings.builder_make(j.s.a)
	include := true
	if flag := member(payload, "includeRuntimeVariablesInPrompt"); flag != nil {
		include = flag.kind != .Scalar || flag.text != "false"
	}
	limit := MAX_TEXT - len(INPUT_SUFFIX) if include else MAX_TEXT
	complete, main_present := true, false
	for part, i in parts {
		piece := ""
		if i == 2 {
			// The schema is appended without placeholder rendering.
			schema := schema_of(entry, payload)
			if schema == nil {
				continue
			}
			compact := strings.builder_make(j.s.a)
			strings.write_string(&compact, SCHEMA_LEAD)
			// write_value sorts in place, so it gets a copy.
			cli.write_value(&compact, copy_tree(schema^, j.s.a), false, 0)
			piece = strings.to_string(compact)
		} else {
			if part.text == "" {
				continue
			}
			if strings.index_byte(part.text, 0) >= 0 {
				refuse(j, .Prompt_Not_Text, part.where_, part.field)
				complete = false
				continue
			}
			rendered, too_long := render(j, values, part.text, part.where_, part.field)
			if too_long {
				refuse(j, .Prompt_Too_Long, step_where, "prompt",
					fmt.aprintf("over %d bytes, limit %d", MAX_FILE_BYTES, limit, allocator = j.s.a))
				return {}, false
			}
			piece = strings.trim_space(rendered)
		}
		if piece == "" {
			continue
		}
		main_present = main_present || i == 4
		if strings.builder_len(out) > 0 {
			strings.write_string(&out, "\n\n")
		}
		strings.write_string(&out, piece)
	}
	if !main_present {
		refuse(j, .Prompt_Missing, step_where, "prompt")
		return {}, false
	}
	text := strings.to_string(out)
	if len(text) > limit {
		refuse(j, .Prompt_Too_Long, step_where, "prompt",
			fmt.aprintf("%d bytes, limit %d", len(text), limit, allocator = j.s.a))
		return {}, false
	}
	return {text, !include}, complete
}
