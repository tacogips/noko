// Package instancepatch applies the stored node settings of one workflow instance
// to its definition (docs/migration/noko-instance-agents.md). It is pure: no
// store, process, grant or driver is reached. A setting is applied or refused by
// name, never dropped.
package instancepatch

import "core:encoding/json"
import "core:mem"
import "core:slice"
import "core:strings"
import "../agentaccess"
import fp "../flowplan"

MAX_NODES  :: 16 // instances.KEY_MAX
MAX_SOURCE :: 1024 * 1024 // instances.MAX_DEFINITION

Field :: enum u8 {
	Working_Directory,
	Environment_File_Path,
	Environment_Resolution,
	Environment_Variables,
	Default_Variables,
	Execution_Backend,
	Agent_Sandbox,
	Sandbox,
	Effort,
}

Fields :: bit_set[Field; u16]

field_names := [Field]string {
	.Working_Directory      = "workingDirectory",
	.Environment_File_Path  = "environmentFilePath",
	.Environment_Resolution = "environmentResolution",
	.Environment_Variables  = "environmentVariables",
	.Default_Variables      = "defaultVariables",
	.Execution_Backend      = "nodePatches.executionBackend",
	.Agent_Sandbox          = "nodePatches.agentSandbox",
	.Sandbox                = "nodePatches.sandbox",
	.Effort                 = "nodePatches.effort",
}

// Empty when absent. Every string borrows the arena of decode.
Node_Setting :: struct {
	id, backend, sandbox, model, effort: string,
}

Settings :: struct {
	working_directory: string,
	unsupported:       Fields,
	nodes:             [MAX_NODES]Node_Setting, // sorted by id
	count:             int,
}

Fault :: enum u8 {
	None,
	Corrupt,
	Out_Of_Memory,
	Too_Large,
	Unknown_Node,
	Not_Agent,
	Escaped,
	Not_Applied,
	Model_Conflict,
	Effort_Conflict,
	Effort_Needs_Model,
	Backend_Conflict,
}

@(private)
member_string :: proc(value: json.Value) -> (string, bool) {
	text, ok := value.(json.String)
	return string(text), ok
}

@(private)
node_setting :: proc(id: string, value: json.Value, out: ^Settings) -> Fault {
	patch, is_object := value.(json.Object)
	if !is_object { return .Corrupt }
	setting := Node_Setting{id = id}
	for name, item in patch {
		if name == "sandbox" {
			if _, object := item.(json.Object); !object { return .Corrupt }
			out.unsupported += {.Sandbox}
			continue
		}
		text, ok := member_string(item)
		if !ok { return .Corrupt }
		switch name {
		case "executionBackend":
			switch text {
			case "codex-agent", "claude-code-agent", "kiro-acp-agent", "opencode-acp-agent", "muse-acp-agent",
			     "pi-rpc-agent", "antigravity-agent":
			case "cursor-cli-agent", "official/openai-sdk", "official/anthropic-sdk", "official/gemini-sdk",
			     "official/cursor-sdk":
				out.unsupported += {.Execution_Backend}
			case:
				return .Corrupt
			}
			setting.backend = text
		case "agentSandbox":
			if _, known := agentaccess.parse(text); !known { return .Corrupt }
			setting.sandbox = text
		case "model":
			setting.model = strings.trim_space(text)
			if setting.model == "" { return .Corrupt }
		case "effort":
			switch text {
			case "medium":
			case "low", "high", "xhigh": out.unsupported += {.Effort}
			case: return .Corrupt
			}
			setting.effort = text
		case:
			return .Corrupt
		}
	}
	out.nodes[out.count] = setting
	out.count += 1
	return .None
}

// document is the stored text, empty for none. Results borrow arena.
decode :: proc(document: string, has_environment: bool, arena: mem.Allocator) -> (Settings, Fault) {
	out: Settings
	if has_environment { out.unsupported += {.Environment_Variables} }
	if document == "" { return out, .None }
	value, err := json.parse(transmute([]u8)document, .JSON, true, arena)
	if err == .Out_Of_Memory { return {}, .Out_Of_Memory }
	if err != .None { return {}, .Corrupt }
	root, is_object := value.(json.Object)
	if !is_object { return {}, .Corrupt }
	for name, item in root {
		switch name {
		case "workingDirectory":
			text, ok := member_string(item)
			if !ok || text == "" { return {}, .Corrupt }
			out.working_directory = text
		case "environmentFilePath":
			if _, ok := member_string(item); !ok { return {}, .Corrupt }
			out.unsupported += {.Environment_File_Path}
		case "environmentResolution":
			if _, ok := item.(json.Object); !ok { return {}, .Corrupt }
			out.unsupported += {.Environment_Resolution}
		case "defaultVariables":
			variables, ok := item.(json.Object)
			if !ok { return {}, .Corrupt }
			if len(variables) > 0 { out.unsupported += {.Default_Variables} }
		case "nodePatches":
			patches, ok := item.(json.Object)
			if !ok || len(patches) > MAX_NODES { return {}, .Corrupt }
			keys: [MAX_NODES]string
			count := 0
			for key in patches {
				keys[count] = key
				count += 1
			}
			// Map order is random, so the first refused key is chosen by name.
			slice.sort(keys[:count])
			for key in keys[:count] {
				if fault := node_setting(key, patches[key], &out); fault != .None { return {}, fault }
			}
		case:
			return {}, .Corrupt
		}
	}
	return out, .None
}

// The setting of one node, if the document names it.
@(private)
setting_of :: proc(s: ^Settings, id: string) -> (Node_Setting, bool) {
	for item in s.nodes[:s.count] {
		if item.id == id { return item, true }
	}
	return {}, false
}

// Every key names an agent node of the compiled plan, even with an empty patch.
check_nodes :: proc(plan: ^fp.Plan, s: ^Settings) -> Fault {
	for item in s.nodes[:s.count] {
		index, found := fp.find_node(plan, item.id)
		if !found { return .Unknown_Node }
		view, ok := fp.node(plan, index)
		if !ok { return .Unknown_Node }
		if view.kind != .Agent { return .Not_Agent }
	}
	return .None
}
