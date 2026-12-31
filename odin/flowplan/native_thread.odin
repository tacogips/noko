package flowplan

import spec "../connectors/thread/spec"

thread_workflow_lookup :: proc(local: string) -> Social_Row {
	return thread_workflow_row(spec.lookup(local))
}

thread_workflow_row :: proc(id: spec.ID) -> Social_Row {
	entry := spec.row(id)
	if !spec.saved(entry) {return {}}
	return {u16(id), entry.name, .Required if entry.mode == .Effect else .None}
}

// The checked preorder tape and decoded pool stay owned by the plan.
thread_workflow_decode :: proc(id: spec.ID, value: Social_Literal) -> (spec.Operands, bool) {
	entry := spec.row(id)
	if !spec.saved(entry) || value.index >= u32(len(value.tape)) {return {}, false}
	root := value.tape[value.index]
	if root.kind != .Object || root.next <= value.index || root.next > u32(len(value.tape)) {
		return {}, false
	}
	result: spec.Operands
	seen: spec.Keys
	for index := value.index + 1; index < root.next; index += 2 {
		if index + 1 >= root.next {return {}, false}
		property, literal := value.tape[index], value.tape[index+1]
		if property.kind != .Key || literal.next != index + 2 ||
		   property.offset > u32(len(value.pool)) || property.size > u32(len(value.pool)) - property.offset {
			return {}, false
		}
		name := string(value.pool[property.offset:property.offset+property.size])
		key: spec.Key
		for candidate, item in spec.LITERALS {
			if candidate != "" && name == candidate {key = item; break}
		}
		if key == .Invalid || key in seen || key not_in (entry.required | entry.optional) {return {}, false}
		seen += {key}
		if spec.boolean(key) {
			if literal.kind != .True && literal.kind != .False {return {}, false}
			result.values[key] = "true" if literal.kind == .True else "false"
		} else if spec.number(key) {
			if literal.kind != .Number || literal.start >= literal.end || literal.end > u32(len(value.source)) {
				return {}, false
			}
			result.values[key] = string(value.source[literal.start:literal.end])
		} else {
			if literal.kind != .Text || literal.offset > u32(len(value.pool)) || literal.size == 0 ||
				literal.size > u32(len(value.pool)) - literal.offset {return {}, false}
			result.values[key] = string(value.pool[literal.offset:literal.offset+literal.size])
		}
	}
	if !spec.valid(id, result) {return {}, false}
	return result, true
}
