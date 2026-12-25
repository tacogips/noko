package workflowconvert

// Object `extends`: a derived declaration is checked completely before its
// parent is changed, then replaced, renamed and patched.

import "core:slice"
import "core:strings"

@(private)
Pair :: struct {
	source, target: string,
}

@(private)
Declaration :: struct {
	id, parent, description: string,
	pairs:                   []Pair,
	agent_patch:             Node, // object, empty when absent
	node_patches:            Node, // object of objects
}

@(private)
PRESERVED_KEYS := [?]string{
	"nodeFile", "stepFile", "promptTemplateFile", "systemPromptTemplateFile",
	"sessionStartPromptTemplateFile", "executable", "workingDirectory", "scriptPath",
	"containerfilePath", "contextPath",
}

@(private)
BACKENDS := [?]string{
	"codex-agent", "claude-code-agent", "cursor-cli-agent", "kiro-acp-agent", "kiroAcpAgent",
	"opencode-acp-agent", "opencodeAcpAgent", "muse-acp-agent", "museAcpAgent", "pi-rpc-agent",
	"piRpcAgent", "antigravity-agent", "official/openai-sdk", "official/anthropic-sdk",
	"official/gemini-sdk", "official/cursor-sdk",
}

@(private)
derived_id :: proc(node: ^Node) -> (string, bool) {
	if node == nil || node.kind != .String || !valid_id(node.text) {
		return "", false
	}
	if strings.index_byte(node.text, '.') >= 0 {
		return "", false
	}
	return node.text, true
}

@(private)
one_of :: proc(value: string, names: []string) -> bool {
	for name in names {
		if name == value {
			return true
		}
	}
	return false
}

@(private)
valid_patch :: proc(patch: Node) -> bool {
	if patch.kind != .Object {
		return false
	}
	for field in patch.children {
		null := field.kind == .Scalar && field.text == "null"
		if field.key == "kaibaInstanceId" {
			if !null && (field.kind != .String || strings.trim_space(field.text) == "") {
				return false
			}
			continue
		}
		if null {
			return false
		}
		switch field.key {
		case "executionBackend":
			if field.kind != .String || !one_of(field.text, BACKENDS[:]) {
				return false
			}
		case "agentSandbox":
			if field.kind != .String || !one_of(field.text, {"read-only", "workspace-write", "danger-full-access"}) {
				return false
			}
		case "effort":
			if field.kind != .String || !one_of(field.text, {"low", "medium", "high", "xhigh"}) {
				return false
			}
		case "model":
			if field.kind != .String || strings.trim_space(field.text) == "" {
				return false
			}
		case "sandbox":
			if field.kind != .Object {
				return false
			}
		case:
			return false
		}
	}
	return true
}

@(private)
pair_before :: proc(a, b: Pair) -> bool {
	if len(a.source) != len(b.source) {
		return len(a.source) > len(b.source)
	}
	return a.source < b.source
}

@(private)
parse_declaration :: proc(s: ^State, root: Node) -> (result: Declaration, problem: Problem) {
	for field in root.children {
		if field.key != "workflowId" && field.key != "description" && field.key != "extends" && !is_absent(field) {
			return {}, inheritance_problem("unsupported field", field.key)
		}
	}
	id, id_ok := derived_id(member(root, "workflowId"))
	if !id_ok {
		return {}, inheritance_problem("invalid id", "workflowId")
	}
	result.id = id
	if description := present(root, "description"); description != nil {
		if description.kind != .String || strings.trim_space(description.text) == "" {
			return {}, inheritance_problem("invalid value", "description")
		}
		result.description = description.text
	}
	extends := member(root, "extends")
	for field in extends.children {
		switch field.key {
		case "workflowId", "stringReplacements", "agentNodePatch", "nodePatch":
		case:
			return {}, inheritance_problem("unsupported field", join(s.a, "extends.", field.key))
		}
	}
	parent, parent_ok := derived_id(member(extends^, "workflowId"))
	if !parent_ok {
		return {}, inheritance_problem("invalid id", "extends.workflowId")
	}
	result.parent = parent
	pairs := make([dynamic]Pair, s.a)
	if map_node := present(extends^, "stringReplacements"); map_node != nil {
		if map_node.kind != .Object {
			return {}, inheritance_problem("invalid value", "extends.stringReplacements")
		}
		if len(map_node.children) > MAX_REPLACEMENTS {
			return {}, {.Too_Large, "workflow", "extends.stringReplacements", ""}
		}
		for field in map_node.children {
			if field.key == "" || field.kind != .String {
				return {}, inheritance_problem("invalid value", "extends.stringReplacements")
			}
			append(&pairs, Pair{field.key, field.text})
		}
	}
	slice.sort_by(pairs[:], pair_before)
	result.pairs = pairs[:]
	result.agent_patch = {kind = .Object}
	if patch := present(extends^, "agentNodePatch"); patch != nil {
		if !valid_patch(patch^) {
			return {}, inheritance_problem("invalid patch", "extends.agentNodePatch")
		}
		result.agent_patch = patch^
	}
	result.node_patches = {kind = .Object}
	if patches := present(extends^, "nodePatch"); patches != nil {
		if patches.kind != .Object {
			return {}, inheritance_problem("invalid patch", "extends.nodePatch")
		}
		for patch in patches.children {
			if !valid_patch(patch) {
				return {}, inheritance_problem("invalid patch", "extends.nodePatch")
			}
		}
		result.node_patches = patches^
	}
	return
}

// Each pair runs over the result of the previous one. Every search is charged to
// the call before it runs, a miss included, one more than the bytes it covers.
// The size of a replacement is checked before anything is allocated.
@(private)
replace_text :: proc(s: ^State, text: string, pairs: []Pair) -> (result: string, ok: bool) {
	result = text
	for pair in pairs {
		if len(result) >= MAX_SCANNED - s.scanned {
			s.scan_refused = true
			return "", false
		}
		s.scanned += len(result) + 1
		count := strings.count(result, pair.source)
		if count == 0 {
			continue
		}
		// count and both lengths are bounded by the file and replacement limits.
		size := len(result) + count * (len(pair.target) - len(pair.source))
		if size > MAX_REPLACED - s.replaced {
			return "", false
		}
		s.replaced += size
		result, _ = strings.replace_all(result, pair.source, pair.target, s.a)
	}
	return result, true
}

@(private)
replace_tree :: proc(s: ^State, node: ^Node, key: string, pairs: []Pair) -> bool {
	#partial switch node.kind {
	case .Object:
		for &child in node.children {
			replace_tree(s, &child, child.key, pairs) or_return
		}
	case .Array:
		for &child in node.children {
			replace_tree(s, &child, key, pairs) or_return
		}
	case .String:
		if !one_of(key, PRESERVED_KEYS[:]) {
			node.text = replace_text(s, node.text, pairs) or_return
		}
	}
	return true
}

@(private)
is_agent_payload :: proc(tree: Node) -> bool {
	if present(tree, "command") != nil || present(tree, "container") != nil {
		return false
	}
	kind := present(tree, "nodeType")
	return kind == nil || kind.kind == .String && kind.text == "agent"
}

@(private)
apply_patch :: proc(s: ^State, payload: ^Payload, patch: Node) -> Problem {
	backend := member(patch, "executionBackend")
	sandbox_level := member(patch, "agentSandbox")
	if backend != nil {
		set_member(&payload.tree, "executionBackend", backend^)
		if strings.has_prefix(backend.text, "official/") && sandbox_level == nil {
			remove_member(&payload.tree, "agentSandbox")
		}
	}
	if sandbox_level != nil {
		set_member(&payload.tree, "agentSandbox", sandbox_level^)
	}
	if sandbox := member(patch, "sandbox"); sandbox != nil {
		set_member(&payload.tree, "sandbox", copy_tree(sandbox^, s.a))
	}
	if model := member(patch, "model"); model != nil {
		wanted := strings.trim_space(model.text)
		frozen := present(payload.tree, "modelFreeze")
		current := string_of(payload.tree, "model")
		if frozen != nil && frozen.kind == .Scalar && frozen.text == "true" && current != wanted {
			return inheritance_problem("model is frozen", join(s.a, "extends.nodePatch.", payload.node))
		}
		set_member(&payload.tree, "model", text_node(wanted))
	}
	if effort := member(patch, "effort"); effort != nil {
		set_member(&payload.tree, "effort", effort^)
	}
	return {}
}

@(private)
apply_declaration :: proc(s: ^State, d: Declaration, workflow: ^Workflow) -> Problem {
	if len(d.pairs) > 0 {
		if !replace_tree(s, &workflow.root, "", d.pairs) {
			return {.Too_Large, "workflow", "extends.stringReplacements", ""}
		}
		seen := make(map[string]bool, 8, s.a)
		for &payload in workflow.payloads {
			node, ok := replace_text(s, payload.node, d.pairs)
			if !ok {
				return {.Too_Large, "workflow", "extends.stringReplacements", ""}
			}
			payload.node = node
			if payload.has_tree && !replace_tree(s, &payload.tree, "", d.pairs) {
				return {.Too_Large, "workflow", "extends.stringReplacements", ""}
			}
			if payload.node in seen {
				return {.Duplicate_Id, location(s.a, "node ", payload.node), "id", ""}
			}
			seen[payload.node] = true
		}
	}
	if found := check_layer_duplicates(s, workflow.root); found.code != .None {
		return found
	}
	remove_member(&workflow.root, "id")
	remove_member(&workflow.root, "workflowId")
	set_member(&workflow.root, "workflowId", text_node(d.id))
	if d.description != "" {
		set_member(&workflow.root, "description", text_node(d.description))
	}
	known := make(map[string]bool, 8, s.a)
	for payload in workflow.payloads {
		known[payload.node] = true
	}
	for patch in d.node_patches.children {
		if patch.key not_in known {
			return inheritance_problem("unknown node", join(s.a, "extends.nodePatch.", patch.key))
		}
	}
	for &payload in workflow.payloads {
		// A payload that failed to load is refused where it is used.
		if !payload.has_tree {
			continue
		}
		effective := Node{kind = .Object, children = make([dynamic]Node, s.a)}
		if is_agent_payload(payload.tree) {
			for field in d.agent_patch.children {
				set_member(&effective, field.key, field)
			}
		}
		if own := member(d.node_patches, payload.node); own != nil {
			for field in own.children {
				set_member(&effective, field.key, field)
			}
		}
		if found := apply_patch(s, &payload, effective); found.code != .None {
			return found
		}
	}
	return {}
}
