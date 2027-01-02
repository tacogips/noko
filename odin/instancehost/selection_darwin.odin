#+build darwin
package instancehost

import "core:mem"
import "core:strings"
import fp "../flowplan"
import patch "../instancepatch"
import x "../instanceexecution"
import rh "../runhost"

// Room for one decoded settings document. Wiped on release.
SETTINGS_ARENA :: 1024 * 1024

Applied :: struct {
	source:            []u8, // owned by the caller
	authored, applied: x.Digests,
	agents:            u32,
}

settings_fault_name :: proc(fault: patch.Fault) -> string {
	switch fault {
	case .None: return ""
	case .Corrupt, .Not_Applied: return "Corrupt"
	case .Out_Of_Memory: return "Resource"
	case .Too_Large: return "Limit"
	case .Unknown_Node: return "NodePatchUnknown"
	case .Not_Agent: return "NodePatchNotAgent"
	case .Escaped: return "DefinitionDenied"
	case .Model_Conflict: return "NodeSettingConflict: model"
	case .Effort_Conflict: return "NodeSettingConflict: effort"
	case .Effort_Needs_Model: return "NodeSettingNeedsModel"
	case .Backend_Conflict: return "NodeSettingConflict: executionBackend"
	}
	return "Corrupt"
}

// Field names are fixed words. No configured value or key is ever printed.
@(private = "file")
instance_unsupported :: proc(fields: patch.Fields) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "Unsupported instance configuration fields: ")
	first := true
	for field in patch.Field {
		if field not_in fields { continue }
		if !first { strings.write_string(&b, ", ") }
		first = false
		strings.write_string(&b, patch.field_names[field])
	}
	return strings.to_string(b)
}

// One compiled plan of the admissible shape: compute and assistant steps, no
// dependencies, question or advisory step. The caller releases it, also on
// refusal.
compile_settings_plan :: proc(source: []u8, allocator: mem.Allocator) -> (plan: fp.Plan, summary: fp.Summary, refusal: string) {
	diagnostic: fp.Diagnostic
	plan, diagnostic = fp.compile(source, nil, allocator)
	if plan == nil || diagnostic.code != .None {
		return plan, {}, "Resource" if diagnostic.code == .Out_Of_Memory else "Corrupt"
	}
	if fp.admit(&plan, {roles = {.Compute, .Assistant}, agent = true}).code != .None {
		return plan, {}, "DefinitionDenied"
	}
	if _, status := fp.question(&plan); status != .Absent { return plan, {}, "DefinitionDenied" }
	ok: bool
	summary, ok = fp.summary(&plan)
	if !ok { return plan, {}, "Corrupt" }
	for i in 0 ..< summary.steps {
		step, found := fp.step(&plan, fp.Step_Index(i))
		if !found { return plan, {}, "Corrupt" }
		if step.advisory_size > 0 { return plan, {}, "DefinitionDenied" }
	}
	return plan, summary, ""
}

// Compile, admit, check and patch one source. Compiled plans never leave it.
apply_settings :: proc(
	source: []u8, document: string, has_environment: bool, allocator: mem.Allocator,
) -> (out: Applied, refusal: string) {
	workspace, workspace_err := make([]u8, SETTINGS_ARENA, allocator)
	if workspace_err != nil { return {}, "Resource" }
	defer {
		mem.zero_explicit(raw_data(workspace), len(workspace))
		delete(workspace, allocator)
	}
	arena: mem.Arena
	mem.arena_init(&arena, workspace)
	settings, fault := patch.decode(document, has_environment, mem.arena_allocator(&arena))
	if fault != .None { return {}, settings_fault_name(fault) }
	if settings.unsupported != {} { return {}, instance_unsupported(settings.unsupported) }

	before, authored, problem := compile_settings_plan(source, allocator)
	defer fp.release(&before)
	if problem != "" { return {}, problem }
	if fault = patch.check_nodes(&before, &settings); fault != .None { return {}, settings_fault_name(fault) }
	if authored.agents == 0 && settings.working_directory != "" {
		return {}, instance_unsupported({.Working_Directory})
	}
	applied, apply_fault := patch.apply_access(source, &settings, allocator)
	if apply_fault != .None { return {}, settings_fault_name(apply_fault) }
	published := false
	defer if !published { delete(applied, allocator) }

	after, result, again := compile_settings_plan(applied, allocator)
	defer fp.release(&after)
	if again != "" { return {}, again }
	if fault = patch.check_applied(&before, &after, &settings); fault != .None { return {}, settings_fault_name(fault) }
	if result.agents == 0 {
		// The literal path runs only what the ordinary compute admission accepts.
		revision, instance, admitted := rh.pinned_digests(applied, allocator)
		if !admitted || revision != result.revision || instance != result.instance { return {}, "DefinitionDenied" }
	}
	published = true
	out = {
		source = applied,
		authored = {authored.revision, authored.instance},
		applied = {result.revision, result.instance},
		agents = result.agents,
	}
	return out, ""
}
