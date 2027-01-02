package statestep

import policy "../cachepolicy"
import "core:mem"
import "core:strings"

// The members a config may state, separated by spaces
// (docs/migration/noko-state-steps.md section 5.1).
@(private)
CACHE_MEMBERS :: "cacheId scope key keys entries fetchedAt payload expectedRevision references retainedReferences ttlSeconds maxBytes maxOutputBytes cacheIds maxDurationSeconds"
@(private)
MEMORY_WRITE_MEMBERS :: "memoryId recordId tag tags relatedRecordId relatedRecordIds payloadTemplate payload payloadSource files filePaths filePath clearFiles nodeId nodeScope workflowScopeOnly"
@(private)
MEMORY_READ_MEMBERS :: "memoryId tag tags relatedRecordId relatedRecordIds match matchPatterns limit maxPayloadBytes workflowScopeOnly"

config_members :: proc "contextless" (op: Op) -> string {
	switch op {
	case .Kv_Set:                return "scope key value valueTemplate"
	case .Kv_Get:                return "scope key default"
	case .Kv_Delete:             return "scope key"
	case .Kv_List:               return "scope keyPrefix limit offset"
	case .Page_State:            return "action pageId scope expectedRevision state"
	case .Checkpoint:            return "action key scope expectedRevision items cursor acquisitionComplete"
	case .Cache_Configure, .Cache_Exchange, .Cache_Put, .Cache_Get, .Cache_Delete, .Cache_Prune,
	     .Cache_Protect, .Cache_Reconcile, .Cache_Maintain:
		return CACHE_MEMBERS
	case .Memory_Save, .Memory_Update: return MEMORY_WRITE_MEMBERS
	case .Memory_Load, .Memory_Search: return MEMORY_READ_MEMBERS
	case .Routine_Create:
		return "name routineName workflowName workflow catalogToken task schedule every completionCriteria timezone instruction deactivateWorkflowOnCompletion"
	case .Routine_Get, .Routine_Delete: return "routineId"
	case .Routine_List:          return "status workflowName limit"
	case .Routine_Update_Status: return "routineId status"
	case .Routine_Complete:      return "routineId conditionMet note"
	case .Durable_Queue:         return "action storage requestId value"
	case .Snapshot_Store:        return "action storage expectedHead value context maxPayloadBytes label expiresInSeconds retainedLabels"
	case .Snapshot_Scan:         return "storage pageSize maxPages maxPayloadBytes"
	case .Snapshot_Rotate:       return "storage keep"
	case .Write_Intent_Store:    return "action storage key serializedJSON selectedReference reference released"
	}
	return ""
}

// Names that carry host authority. Neither a config nor an input may hold one.
reserved_member :: proc "contextless" (name: string) -> bool {
	switch name {
	case "kvRoot", "storeId", "owner", "root", "cacheRoot", "memoryRoot", "eventRoot", "routineStoreRoot", "routineStore":
		return true
	}
	return false
}

@(private)
listed :: proc(list, name: string) -> bool {
	rest := list
	for word in strings.split_iterator(&rest, " ") {
		if word == name {return true}
	}
	return false
}

// Balanced, not nested and not empty `{{ }}`.
@(private)
template_ok :: proc(text: string) -> bool {
	open := -1
	for i := 0; i + 1 < len(text); {
		switch text[i:i+2] {
		case "{{":
			if open >= 0 {return false}
			open = i + 2
			i += 2
		case "}}":
			if open < 0 || strings.trim_space(text[open:i]) == "" {return false}
			open = -1
			i += 2
		case:
			i += 1
		}
	}
	return open < 0
}

@(private)
templates_ok :: proc(v: policy.Value) -> bool {
	#partial switch v.kind {
	case .String: return template_ok(v.text)
	case .Array:
		for item in v.items {
			if !templates_ok(item) {return false}
		}
	case .Object:
		for m in v.members {
			if !templates_ok(m.value) {return false}
		}
	}
	return true
}

// Checks member names, template syntax and size. load reports a literal
// "action":"load". Everything allocated here is freed before the return.
check_config :: proc(op: Op, config: string, a: mem.Allocator) -> (load: bool, r: Reason) {
	if len(config) > MAX_CONFIG_BYTES {return false, .Limit}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, a, a)
	defer mem.dynamic_arena_destroy(&arena)
	latch := policy.Latch{backing = mem.dynamic_arena_allocator(&arena)}
	root, ok := policy.parse(config, policy.latch_allocator(&latch))
	if latch.failed {return false, .Out_Of_Memory}
	if !ok || root.kind != .Object {return false, .Config}
	names := config_members(op)
	for m, i in root.members {
		if !listed(names, m.key) {return false, .Config}
		// Every accepted name is in the list, so this stays quadratic in it only.
		for prior in root.members[:i] {
			if prior.key == m.key {return false, .Config}
		}
	}
	if !templates_ok(root) {return false, .Template}
	return literal_load(op, root), .None
}

literal_load :: proc(op: Op, root: policy.Value) -> bool {
	action, has := policy.member(root, "action")
	if !has || action.kind != .String {return false}
	#partial switch op {
	case .Page_State, .Checkpoint, .Write_Intent_Store:
		return action.text == "load"
	case .Snapshot_Store:
		return action.text == "load" || action.text == "load-retained"
	}
	return false
}
