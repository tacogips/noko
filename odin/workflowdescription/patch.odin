package workflowdescription

import "core:mem"
import "core:strings"

// Historical node patches. A patch map is strict JSON keyed by node ID.

@(private)
Backend :: struct {
	spelling, canonical: string,
	cli: bool,
}

@(private)
find_backend :: proc(name: string) -> (Backend, bool) {
	table := [?]Backend{
		{"codex-agent", "codex-agent", true},
		{"claude-code-agent", "claude-code-agent", true},
		{"cursor-cli-agent", "cursor-cli-agent", true},
		{"kiro-acp-agent", "kiro-acp-agent", true},
		{"kiroAcpAgent", "kiro-acp-agent", true},
		{"opencode-acp-agent", "opencode-acp-agent", true},
		{"opencodeAcpAgent", "opencode-acp-agent", true},
		{"muse-acp-agent", "muse-acp-agent", true},
		{"museAcpAgent", "muse-acp-agent", true},
		{"pi-rpc-agent", "pi-rpc-agent", true},
		{"piRpcAgent", "pi-rpc-agent", true},
		{"antigravity-agent", "antigravity-agent", true},
		{"official/openai-sdk", "official/openai-sdk", false},
		{"official/anthropic-sdk", "official/anthropic-sdk", false},
		{"official/gemini-sdk", "official/gemini-sdk", false},
		{"official/cursor-sdk", "official/cursor-sdk", false},
	}
	for entry in table {
		if entry.spelling == name {return entry, true}
	}
	return {}, false
}

// Decoding checks shape and vocabulary only. Application happens later.
@(private)
decode_patch :: proc(root: Value) -> bool {
	if root.kind != .Object {return false}
	for patch in root.items {
		if patch.kind != .Object {return false}
		for value, i in patch.items {
			if value.kind == .Null {return false}
			switch patch.keys[i] {
			case "executionBackend":
				if value.kind != .String {return false}
				if _, ok := find_backend(value.text); !ok {return false}
			case "agentSandbox":
				if value.kind != .String {return false}
				switch value.text {
				case "read-only", "workspace-write", "danger-full-access":
				case: return false
				}
			case "effort":
				if value.kind != .String {return false}
				switch value.text {
				case "low", "medium", "high", "xhigh":
				case: return false
				}
			case "model":
				if value.kind != .String || len(strings.trim_space(value.text)) == 0 {return false}
			case "sandbox":
				if value.kind != .Object {return false}
			case:
				return false
			}
		}
	}
	return true
}

@(private)
check_patch :: proc(text: string, a: mem.Allocator) -> Json_Error {
	doc, err := parse_document(text, a)
	if err != .None {return err}
	defer destroy_document(&doc)
	return .None if decode_patch(doc.root) else .Invalid
}

@(private)
set_member :: proc(object: ^Value, key: string, value: Value) -> bool {
	if i := member_index(object^, key); i >= 0 {
		object.items[i] = value
		return true
	}
	if _, e := append(&object.items, value); e != nil {return false}
	_, e := append(&object.keys, key)
	return e == nil
}

@(private)
remove_member :: proc(object: ^Value, key: string) {
	if i := member_index(object^, key); i >= 0 {
		ordered_remove(&object.items, i)
		ordered_remove(&object.keys, i)
	}
}

// payloads is a request-owned object of request-owned objects. A refusal
// discards all of it, so no partial patch is ever visible.
@(private)
apply_patch :: proc(payloads: ^Value, patches: Value, a := context.allocator) -> Refusal {
	previous := ""
	for n in 0 ..< len(patches.items) {
		index := sorted_index(patches, previous, n)
		previous = patches.keys[index]
		patch := patches.items[index]
		at := member_index(payloads^, previous)
		if at < 0 {return .Unknown_Node}
		payload := &payloads.items[at]
		if payload.kind != .Object {return .Invalid}
		if i := member_index(patch, "sandbox"); i >= 0 {
			kind := member_index(payload^, "kind")
			if kind < 0 || payload.items[kind].text != "agent" {return .Unsupported_Sandbox}
			if problem := canonical_sandbox(&patch.items[i], a); problem != .None {return problem}
			if !set_member(payload, "sandbox", patch.items[i]) {return .Out_Of_Memory}
		}
		if i := member_index(patch, "executionBackend"); i >= 0 {
			backend, ok := find_backend(patch.items[i].text)
			if !ok {return .Invalid_Patch}
			if !set_member(payload, "executionBackend", {kind = .String, text = backend.canonical}) {return .Out_Of_Memory}
			if !backend.cli && member_index(patch, "agentSandbox") < 0 {remove_member(payload, "agentSandbox")}
		}
		if i := member_index(patch, "agentSandbox"); i >= 0 {
			if !set_member(payload, "agentSandbox", patch.items[i]) {return .Out_Of_Memory}
		}
		if i := member_index(patch, "model"); i >= 0 {
			model := strings.trim_space(patch.items[i].text)
			freeze := member_index(payload^, "modelFreeze")
			if freeze >= 0 && payload.items[freeze].kind == .True {
				current := member_index(payload^, "model")
				if current < 0 || payload.items[current].kind != .String || strings.trim_space(payload.items[current].text) != model {
					return .Frozen_Model
				}
			}
			if !set_member(payload, "model", {kind = .String, text = model}) {return .Out_Of_Memory}
		}
		if i := member_index(patch, "effort"); i >= 0 {
			if !set_member(payload, "effort", patch.items[i]) {return .Out_Of_Memory}
		}
	}
	return .None
}
