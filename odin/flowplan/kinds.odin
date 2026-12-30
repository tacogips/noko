package flowplan

// The registration tables of node kinds (docs/migration/noko-data-steps.md
// section 4). A new kind adds one line here per table and its own file.

@(private)
Kind_Rules :: struct {
	input: bool, // a step may state an input projection
	join:  bool, // may be a fan-out join
	gated: bool, // Capabilities.kinds must name it
	bound: u32,  // largest result; Literal and Pass are computed by check_policy
}

@(private)
kind_rules :: proc "contextless" (k: Node_Kind) -> Kind_Rules {
	switch k {
	case .Literal, .Fail: return {}
	case .Pass:           return {join = true}
	case .Agent, .Command: return {input = true, join = true, bound = 4096}
	case .Sleep:          return {join = true, gated = true, bound = 2}
	case .Data:           return {input = true, join = true, gated = true, bound = 65536}
	case .Container:      return {input = true, join = true, gated = true, bound = 4096}
	case .Records:        return {input = true, join = true, gated = true, bound = 65536}
	case .Git:            return {input = true, join = true, gated = true, bound = 65536}
	case .Plugin:         return {input = true, join = true, gated = true, bound = 65536}
	case .Native:         return {gated = true, bound = 65536}
	case .Media:          return {input = true, gated = true, bound = 65536}
	case .Workflow:       return {input = true, join = true, gated = true, bound = 65536}
	}
	return {}
}

// The spellings of "kind". The first LEGACY_KINDS exist in every format; the
// others only in noko-plan-2 and each has a member of the same name.
@(private)
LEGACY_KINDS :: 4

@(private, rodata)
KIND_NAMES := [?]string{
	"literal",
	"pass",
	"fail",
	"agent",
	"command",
	"sleep",
	"data",
	"container",
	"records",
	"git",
	"plugin",
	"workflow",
	"native",
	"media",
}

@(private)
schema_kind_member :: proc(s: ^Schema, name: string, value: u32) -> bool {
	switch name {
	case "command": return schema_command(s, value)
	case "sleep": return schema_sleep(s, value)
	case "data": return schema_data(s, value)
	case "container": return schema_container(s, value)
	case "records": return schema_records(s, value)
	case "git": return schema_git(s, value)
	case "plugin": return schema_plugin(s, value)
	case "native": return schema_native(s, value)
	case "media": return schema_media(s, value)
	case "workflow": return schema_workflow(s, value)
	}
	return false
}

// Kind records beyond the access level, which lower stores itself.
@(private)
lower_kind :: proc(p: ^Preparation, b: ^Backing, node: int, obj: u32) -> Diagnostic {
	#partial switch node_kind(&p.schema, obj) {
	case .Sleep: lower_sleep(p, b, node, obj)
	case .Data: return lower_data(p, b, node, obj)
	case .Container: return lower_container(p, b, node, obj)
	case .Records: return lower_records(p, b, node, obj)
	case .Git: return lower_git(p, b, node, obj)
	case .Plugin: lower_plugin(p, b, node, obj)
	case .Native: return lower_native(p, b, node, obj)
	case .Media: lower_media(p, b, node, obj)
	case .Workflow: lower_workflow(p, b, node, obj)
	}
	return {}
}
