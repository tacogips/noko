package workflowconvert

// Placeholders and the one authored text of an agent step.

import "core:fmt"
import "core:mem"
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

@(private)
Variable :: struct {
	text:    string,
	has_nul: bool,
}

// The variables of one resolved payload that have a fixed value.
@(private)
Variables :: struct {
	built: bool,
	index: map[string]Variable,
}

// What a placeholder of one step may name.
@(private)
Values :: struct {
	workflow_id, description, step_id, role: string,
	// The payload's variables member, or a zero node.
	declared:                                Node,
	// The index over declared, nil without a payload file.
	// lifetime: both pointers outlive these Values: the index belongs to the
	// workflow and the map to the frame that made them.
	variables:                               ^Variables,
	// Variables already reported, so a repeated placeholder costs nothing.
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

// inspected is the number of bytes looked at.
@(private)
plain_integer :: proc "contextless" (text: string) -> (integer: bool, inspected: int) {
	first := 1 if len(text) > 0 && text[0] == '-' else 0
	for i in first ..< len(text) {
		if text[i] < '0' || text[i] > '9' {
			return false, i + 1
		}
	}
	return len(text) > first, len(text)
}

// Classifies every declared variable once. One without a fixed value is left
// out, so naming it is naming nothing.
@(private)
index_variables :: proc(j: Judge, variables: ^Variables, declared: Node) {
	variables.built = true
	variables.index = make(map[string]Variable, 8, j.s.a)
	j.s.stats.index_builds += 1
	if declared.kind != .Object {
		return
	}
	for variable in declared.children {
		j.s.stats.classified += 1
		#partial switch variable.kind {
		case .String:
		case .Scalar:
			if variable.text != "true" && variable.text != "false" {
				integer, inspected := plain_integer(variable.text)
				j.s.stats.digits += inspected
				if !integer {
					continue
				}
			}
		case:
			continue
		}
		entry := Variable{variable.text, strings.index_byte(variable.text, 0) >= 0}
		// The workflow's memory records a failed insertion.
		if _, err := map_insert(&variables.index, variable.key, entry); err != nil {
			return
		}
		j.s.stats.index_inserts += 1
	}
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
	if v.variables == nil {
		return "", false
	}
	if !v.variables.built {
		index_variables(j, v.variables, v.declared)
	}
	variable, known := v.variables.index[name]
	if !known {
		return "", false
	}
	if name not_in v.noted^ {
		// Only a step that names a variable pays for the map.
		if cap(v.noted^) == 0 {
			// The step's watch records a failure.
			_ = reserve(v.noted, 8)
		}
		v.noted[name] = true
		field := join(j.s.a, "variables.", name)
		if variable.has_nul {
			refuse(j, .Prompt_Not_Text, where_, field)
		} else {
			report_add(j.r, .Variable_Fixed, where_, field)
		}
	}
	return variable.text, true
}

// The authored text of one step: the trimmed parts joined by blank lines. The
// exact length is counted, the bytes are kept only up to MAX_TEXT.
@(private)
Candidate :: struct {
	kept:   [MAX_TEXT]u8,
	total:  int, // length of the finished parts and their separators
	length: int, // of the current part, from its first non-space rune
	solid:  int, // of the current part, up to its last non-space rune
}

// piece is whole UTF-8.
@(private)
candidate_write :: proc(c: ^Candidate, piece: string) {
	rest := piece
	if c.length == 0 {
		rest = strings.trim_left_space(rest)
	}
	if rest == "" {
		return
	}
	at := c.total + (2 if c.total > 0 else 0) + c.length
	if at < MAX_TEXT {
		copy(c.kept[at:], rest)
	}
	if solid := strings.trim_right_space(rest); solid != "" {
		c.solid = c.length + len(solid)
	}
	c.length += len(rest)
}

// Ends the current part. false when nothing but space was written.
@(private)
candidate_finish :: proc "contextless" (c: ^Candidate) -> bool {
	solid := c.solid
	c.length, c.solid = 0, 0
	if solid == 0 {
		return false
	}
	if c.total > 0 {
		if c.total < MAX_TEXT {
			copy(c.kept[c.total:], "\n\n")
		}
		c.total += 2
	}
	c.total += solid
	return true
}

// Inserted values are not scanned again. An unknown name is refused, not
// rendered empty. false stops a part whose text is above the file limit.
@(private)
render :: proc(j: Judge, v: Values, text, where_, field: string, out: ^Candidate) -> (fits: bool) {
	written := 0
	i := 0
	for i < len(text) {
		piece := text[i:]
		next := len(text)
		if brace := strings.index_byte(piece, '{'); brace > 0 {
			piece, next = piece[:brace], i + brace
		} else if brace == 0 {
			piece, next = piece[:1], i + 1
			if name, end, ok := placeholder_at(text, i); ok {
				value, found := lookup(j, v, name, where_)
				if !found {
					refuse(j, .Prompt_Placeholder, where_, field, name[:min(len(name), MAX_NAME)])
				}
				piece, next = value, end
			}
		}
		if len(piece) > MAX_FILE_BYTES - written {
			return false
		}
		written += len(piece)
		candidate_write(out, piece)
		i = next
	}
	return true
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

// entry is the node entry, payload its node file or a zero scalar, variables the
// index of that file or nil. The text belongs to j.s.a.
@(private)
compose :: proc(j: Judge, root: Node, step: Step, entry, payload: Node, node_id: string, variables: ^Variables) -> (result: Composed, ok: bool) {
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
	// What only this step needs: the reported names and the written schema.
	// lifetime: temporary and watch live in this frame and nothing from them leaves it.
	temporary := scratch_make(j.s.backing)
	defer scratch_release(&temporary)
	watch := Watched{backing = {scratch_proc, &temporary}}
	step_memory := mem.Allocator{watched_proc, &watch}
	// A failed request here fails the whole call, on every way out of this step.
	// safety: j.s.watched outlives this frame; the flag is only ever set.
	defer {
		j.s.stats.step_requests += temporary.requests
		if watch.failed {
			j.s.watched.failed = true
		}
	}
	// Nothing is allocated for a step whose text is literal.
	noted: map[string]bool
	noted.allocator = step_memory
	values := Values{
		workflow_id = workflow_id,
		description = description,
		step_id     = step.id,
		role        = role,
		variables   = variables,
		noted       = &noted,
	}
	if declared := present(payload, "variables"); declared != nil {
		values.declared = declared^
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

	out: Candidate
	include := true
	if flag := member(payload, "includeRuntimeVariablesInPrompt"); flag != nil {
		include = flag.kind != .Scalar || flag.text != "false"
	}
	limit := MAX_TEXT - len(INPUT_SUFFIX) if include else MAX_TEXT
	complete, main_present := true, false
	for part, i in parts {
		if i == 2 {
			// The schema is appended without placeholder rendering.
			schema := schema_of(entry, payload)
			if schema == nil {
				continue
			}
			compact := strings.builder_make(step_memory)
			// write_value sorts in place, so it gets a copy.
			cli.write_value(&compact, copy_tree(schema^, step_memory), false, 0)
			candidate_write(&out, SCHEMA_LEAD)
			candidate_write(&out, strings.to_string(compact))
		} else {
			if part.text == "" {
				continue
			}
			if strings.index_byte(part.text, 0) >= 0 {
				refuse(j, .Prompt_Not_Text, part.where_, part.field)
				complete = false
				continue
			}
			if !render(j, values, part.text, part.where_, part.field, &out) {
				refuse(j, .Prompt_Too_Long, step_where, "prompt",
					fmt.aprintf("over %d bytes, limit %d", MAX_FILE_BYTES, limit, allocator = j.s.a))
				return {}, false
			}
		}
		if candidate_finish(&out) && i == 4 {
			main_present = true
		}
	}
	if watch.failed {
		return {}, false
	}
	if !main_present {
		refuse(j, .Prompt_Missing, step_where, "prompt")
		return {}, false
	}
	if out.total > limit {
		refuse(j, .Prompt_Too_Long, step_where, "prompt",
			fmt.aprintf("%d bytes, limit %d", out.total, limit, allocator = j.s.a))
		return {}, false
	}
	text := strings.clone(string(out.kept[:out.total]), j.s.a)
	return {text, !include}, complete
}
