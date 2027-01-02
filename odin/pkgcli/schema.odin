// The camelCase WorkflowManifest and lock schemas. normalize type checks a
// decoded tree, refuses unknown fields and applies aliases and defaults.
package pkgcli

import "core:strconv"

@(private)
Type :: enum u8 {
	Str,
	Bool,
	UInt,
	Str_List,
	Package_Kind,
	Execution_Kind,
	Vendor,
	Integrity,
	Signatures,
	Workflow_One,
	Workflow_Many,
	Plugins,
	Execution,
	Capabilities,
	Skills,
	Dependencies,
	Pins,
	Grants,
	Environment,
	Loop,
}

@(private)
Field :: struct {
	name, alias: string,
	type:        Type,
	required:    bool,
	nonnull:     bool,
}

@(private)
MANIFEST_FIELDS := []Field {
	{name = "name", type = .Str, required = true},
	{name = "version", type = .Str},
	{name = "kind", type = .Package_Kind, nonnull = true},
	{name = "description", type = .Str},
	{name = "title", type = .Str},
	{name = "license", type = .Str},
	{name = "homepage", type = .Str},
	{name = "repository", type = .Str},
	{name = "registry", type = .Str},
	{name = "minNokoVersion", alias = "minimumRielaVersion", type = .Str},
	{name = "tags", type = .Str_List, nonnull = true},
	{name = "authors", type = .Str_List},
	{name = "examples", type = .Str_List},
	{name = "backends", type = .Str_List},
	{name = "workflow", type = .Workflow_One},
	{name = "workflows", type = .Workflow_Many},
	{name = "workflowDirectory", type = .Str},
	{name = "skillDirectory", type = .Str},
	{name = "plugins", alias = "addons", type = .Plugins},
	{name = "skills", type = .Skills},
	{name = "dependencies", type = .Dependencies},
	{name = "loop", type = .Loop},
	{name = "environmentVariables", type = .Environment},
	{name = "integrity", type = .Integrity},
	{name = "checksum", type = .Str},
	{name = "checksumAlgorithm", type = .Str},
}

@(private)
WORKFLOW_FIELDS := []Field {
	{name = "title", type = .Str},
	{name = "description", type = .Str, required = true},
	{name = "tags", type = .Str_List, nonnull = true},
	{name = "backends", type = .Str_List},
}

@(private)
INTEGRITY_FIELDS := []Field {
	{name = "algorithm", alias = "digestAlgorithm", type = .Str},
	{name = "format", type = .Str},
	{name = "digest", type = .Str, required = true},
	{name = "signatures", type = .Signatures},
}

@(private)
SIGNATURE_FIELDS := []Field {
	{name = "keyId", type = .Str, required = true},
	{name = "algorithm", type = .Str},
	{name = "signature", type = .Str, required = true},
}

@(private)
PLUGIN_FIELDS := []Field {
	{name = "name", type = .Str, required = true},
	{name = "version", type = .Str, required = true},
	{name = "sourcePath", type = .Str, required = true},
	{name = "execution", type = .Execution},
	{name = "capabilities", type = .Capabilities},
	{name = "contentDigest", type = .Str},
}

@(private)
EXECUTION_FIELDS := []Field {
	{name = "kind", type = .Execution_Kind, required = true},
	{name = "entrypoint", type = .Str},
	{name = "containerfilePath", type = .Str},
	{name = "image", type = .Str},
	{name = "imageDigest", type = .Str},
	{name = "abiVersion", type = .UInt},
	{name = "bundleIdentifier", type = .Str},
	{name = "codeSignatureRequirement", type = .Str},
	{name = "runtimeHints", type = .Str_List},
}

@(private)
CAPABILITY_FIELDS := []Field {
	{name = "name", type = .Str, required = true},
	{name = "required", type = .Bool},
	{name = "scope", type = .Str},
	{name = "reason", type = .Str},
	{name = "defaultPolicy", type = .Str},
}

@(private)
SKILL_FIELDS := []Field {
	{name = "vendor", type = .Vendor, required = true},
	{name = "name", type = .Str, required = true},
	{name = "sourcePath", type = .Str, required = true},
}

@(private)
DEPENDENCY_FIELDS := []Field {
	{name = "packageId", type = .Str, required = true},
	{name = "registry", type = .Str},
	{name = "branch", type = .Str},
	{name = "kind", type = .Package_Kind},
	{name = "plugins", alias = "addons", type = .Pins},
}

@(private)
PIN_FIELDS := []Field {
	{name = "name", type = .Str, required = true},
	{name = "version", type = .Str, required = true},
	{name = "contentDigest", type = .Str},
	{name = "executionKind", type = .Execution_Kind},
	{name = "abiVersion", type = .UInt},
	{name = "bundleIdentifier", type = .Str},
	{name = "dependencyClosureDigest", type = .Str},
	{name = "codeSignatureRequirementDigest", type = .Str},
	{name = "sourceScope", type = .Str},
	{name = "capabilityGrant", type = .Grants},
	{name = "optional", type = .Bool},
}

@(private)
GRANT_FIELDS := []Field {
	{name = "allowed", type = .Bool, required = true},
	{name = "scope", type = .Str},
}

@(private)
ENVIRONMENT_FIELDS := []Field {
	{name = "name", type = .Str, required = true},
	{name = "description", type = .Str},
	{name = "required", type = .Bool},
	{name = "secret", type = .Bool},
}

@(private)
LOOP_FIELDS := []Field {
	{name = "promotionReady", type = .Bool},
	{name = "usageContract", type = .Bool},
	{name = "requiredMockScenarios", type = .Str_List},
	{name = "expectedResults", type = .Str_List},
	{name = "requiredGates", type = .Str_List},
	{name = "requiredPolicies", type = .Str_List},
	{name = "minimumEvidenceSchemaVersion", type = .UInt},
}

@(private)
normalize_object :: proc(v: Value, fields: []Field) -> (Value, bool) {
	if v.kind != .Object {return {}, false}
	used := 0
	keys := make([dynamic]string)
	items := make([dynamic]Value)
	for f in fields {
		x, found := get(v, f.name)
		if f.alias != "" {
			y, aliased := get(v, f.alias)
			if aliased {
				if found {return {}, false} // alias collision
				x, found = y, true
			}
		}
		if found {used += 1}
		if !found || x.kind == .Null {
			if f.required || (found && f.nonnull) {return {}, false}
			continue
		}
		n, ok := normalize(x, f.type)
		if !ok {return {}, false}
		if _, failed := append(&keys, f.name); failed != nil {return {}, false}
		if _, failed := append(&items, n); failed != nil {return {}, false}
	}
	if used != len(v.keys) {return {}, false}
	return Value{kind = .Object, keys = keys[:], items = items[:]}, true
}

@(private)
normalize_list :: proc(v: Value, element: proc(x: Value) -> (Value, bool)) -> (Value, bool) {
	if v.kind != .Array {return {}, false}
	items, failed := make([]Value, len(v.items))
	if failed != nil {return {}, false}
	for x, i in v.items {
		n, ok := element(x)
		if !ok {return {}, false}
		items[i] = n
	}
	return Value{kind = .Array, items = items}, true
}

@(private)
with_default :: proc(v: Value, key: string, value: Value) -> (Value, bool) {
	if _, ok := get(v, key); ok {return v, true}
	keys, keys_failed := make([]string, len(v.keys) + 1)
	items, items_failed := make([]Value, len(v.keys) + 1)
	if keys_failed != nil || items_failed != nil {return {}, false}
	copy(keys, v.keys)
	copy(items, v.items)
	keys[len(v.keys)] = key
	items[len(v.keys)] = value
	return Value{kind = .Object, keys = keys, items = items}, true
}

@(private)
one_of :: proc(v: Value, allowed: ..string) -> (Value, bool) {
	if v.kind != .String {return {}, false}
	for a in allowed {
		if v.s == a {return v, true}
	}
	return {}, false
}

@(private)
normalize_string :: proc(x: Value) -> (Value, bool) {
	return x, x.kind == .String
}

@(private)
normalize_selection :: proc(x: Value) -> (Value, bool) {
	if x.kind == .String {return x, true}
	return normalize_object(x, WORKFLOW_FIELDS)
}

@(private)
normalize :: proc(v: Value, type: Type) -> (Value, bool) {
	switch type {
	case .Str: return v, v.kind == .String
	case .Bool: return v, v.kind == .Bool
	case .UInt:
		if v.kind != .Int || v.s[0] == '-' {return {}, false}
		_, ok := strconv.parse_u64_of_base(v.s, 10)
		return v, ok
	case .Str_List: return normalize_list(v, normalize_string)
	case .Package_Kind:
		if v.kind == .String && v.s == "node-addon" {return str("plugin"), true}
		return one_of(v, "workflow", "plugin")
	case .Execution_Kind: return one_of(v, "declarative", "container", "local-command", "native-bundle")
	case .Vendor: return one_of(v, "codex", "claude", "cursor", "agents", "gemini")
	case .Integrity: return normalize_object(v, INTEGRITY_FIELDS)
	case .Signatures:
		return normalize_list(v, proc(x: Value) -> (Value, bool) {
			n, ok := normalize_object(x, SIGNATURE_FIELDS)
			if !ok {return {}, false}
			return with_default(n, "algorithm", str("ed25519"))
		})
	case .Workflow_One: return normalize_selection(v)
	case .Workflow_Many: return normalize_list(v, normalize_selection)
	case .Plugins:
		return normalize_list(v, proc(x: Value) -> (Value, bool) {return normalize_object(x, PLUGIN_FIELDS)})
	case .Execution: return normalize_object(v, EXECUTION_FIELDS)
	case .Capabilities:
		return normalize_list(v, proc(x: Value) -> (Value, bool) {return normalize_object(x, CAPABILITY_FIELDS)})
	case .Skills:
		return normalize_list(v, proc(x: Value) -> (Value, bool) {return normalize_object(x, SKILL_FIELDS)})
	case .Dependencies:
		return normalize_list(v, proc(x: Value) -> (Value, bool) {
			if x.kind == .String {return x, true}
			return normalize_object(x, DEPENDENCY_FIELDS)
		})
	case .Pins:
		return normalize_list(v, proc(x: Value) -> (Value, bool) {return normalize_object(x, PIN_FIELDS)})
	case .Grants:
		if v.kind != .Object {return {}, false}
		items, failed := make([]Value, len(v.items))
		if failed != nil {return {}, false}
		for x, i in v.items {
			n, ok := normalize_object(x, GRANT_FIELDS)
			if !ok {return {}, false}
			items[i] = n
		}
		return Value{kind = .Object, keys = v.keys, items = items}, true
	case .Environment:
		return normalize_list(v, proc(x: Value) -> (Value, bool) {
			if x.kind == .String {return x, true}
			n, ok := normalize_object(x, ENVIRONMENT_FIELDS)
			if !ok {return {}, false}
			n, ok = with_default(n, "required", Value{kind = .Bool, b = true})
			if !ok {return {}, false}
			return with_default(n, "secret", Value{kind = .Bool})
		})
	case .Loop: return normalize_object(v, LOOP_FIELDS)
	}
	return {}, false
}
