package workflowconvert

// String `extends`, parent lookup and the recursion shared with object extends.

import "core:mem"

@(private)
Workflow :: struct {
	root:     Node,
	payloads: [dynamic]Payload,
}

@(private)
Problem :: struct {
	code:                  Code, // None on success
	where_, field, detail: string,
}

@(private)
inheritance_problem :: proc(detail: string, field := "extends") -> Problem {
	return {.Inheritance, "workflow", field, detail}
}

@(private)
entry_id :: proc(entry: Node) -> string {
	return string_of(entry, "id")
}

// A repeated id inside one layer.
@(private)
check_layer_duplicates :: proc(s: ^State, root: Node) -> Problem {
	for section in ([4]string{"nodes", "nodeRegistry", "memories", "steps"}) {
		entries := present(root, section)
		if entries == nil || entries.kind != .Array {
			continue
		}
		seen := make(map[string]bool, 8, s.a)
		for entry in entries.children {
			id := entry_id(entry)
			if id == "" {
				continue
			}
			if id in seen {
				switch section {
				case "steps":
					return {.Duplicate_Id, location(s.a, "step ", id), "id", ""}
				case "memories":
					return {.Duplicate_Id, "workflow", "memories", ""}
				case:
					return {.Duplicate_Id, location(s.a, "node ", id), "id", ""}
				}
			}
			seen[id] = true
		}
	}
	return {}
}

@(private)
copy_payloads :: proc(payloads: []Payload, a: mem.Allocator) -> [dynamic]Payload {
	result := make([dynamic]Payload, 0, len(payloads), a)
	for payload in payloads {
		copy_of := payload
		if payload.has_tree {
			copy_of.tree = copy_tree(payload.tree, a)
		}
		append(&result, copy_of)
	}
	return result
}

@(private)
merge_map :: proc(s: ^State, parent: ^Node, child: Node) {
	for value in child.children {
		existing := member(parent^, value.key)
		if existing != nil && existing.kind == .Object && value.kind == .Object {
			merge_map(s, existing, value)
		} else {
			set_member(parent, value.key, copy_tree(value, s.a))
		}
	}
}

@(private)
merge_by_id :: proc(s: ^State, parent: ^Node, key: string, child: Node) {
	existing := member(parent^, key)
	if existing == nil || existing.kind != .Array || child.kind != .Array {
		set_member(parent, key, copy_tree(child, s.a))
		return
	}
	places := make(map[string]int, 8, s.a)
	for entry, i in existing.children {
		if id := entry_id(entry); id != "" {
			places[id] = i
		}
	}
	for entry in child.children {
		added := copy_tree(entry, s.a)
		added.key = ""
		if at, found := places[entry_id(entry)]; found {
			existing.children[at] = added
		} else {
			append(&existing.children, added)
		}
	}
}

@(private)
merge_environment :: proc(s: ^State, parent: ^Node, child: Node) {
	existing := member(parent^, "requiredEnvironment")
	if existing == nil || existing.kind != .Array || child.kind != .Array {
		set_member(parent, "requiredEnvironment", copy_tree(child, s.a))
		return
	}
	seen := make(map[string]bool, 8, s.a)
	for name in existing.children {
		seen[name.text] = true
	}
	for name in child.children {
		if name.text in seen {
			continue
		}
		seen[name.text] = true
		append(&existing.children, copy_tree(name, s.a))
	}
}

// Child over parent. parent is a private copy of the resolved parent.
@(private)
merge_layers :: proc(s: ^State, parent: ^Node, child: Node) {
	remove_member(parent, "id")
	remove_member(parent, "workflowId")
	for value in child.children {
		key := value.key
		if key == "extends" {
			continue
		}
		if key == "id" || key == "workflowId" {
			set_member(parent, key, value)
			continue
		}
		if is_absent(value) {
			continue
		}
		switch key {
		case "description", "loop", "handover", "admission":
			set_member(parent, key, copy_tree(value, s.a))
		case "defaults", "attributes", "triggerDefaults":
			existing := member(parent^, key)
			if existing != nil && existing.kind == .Object && value.kind == .Object {
				merge_map(s, existing, value)
			} else {
				set_member(parent, key, copy_tree(value, s.a))
			}
		case "requiredEnvironment":
			merge_environment(s, parent, value)
		case "nodes", "nodeRegistry", "memories", "steps":
			merge_by_id(s, parent, key, value)
		case "transitions":
			existing := member(parent^, key)
			if existing != nil && existing.kind == .Array && value.kind == .Array {
				for transition in value.children {
					append(&existing.children, copy_tree(transition, s.a))
				}
			} else {
				set_member(parent, key, copy_tree(value, s.a))
			}
		case "tags":
		// Tags stay those of the parent.
		case:
			set_member(parent, key, copy_tree(value, s.a))
		}
	}
}

// A replaced node also replaces its payload.
@(private)
merge_payloads :: proc(s: ^State, parent: ^Workflow, child: Loaded) {
	replaced := make(map[string]bool, 8, s.a)
	for section in ([2]string{"nodes", "nodeRegistry"}) {
		entries := present(child.root, section)
		if entries == nil || entries.kind != .Array {
			continue
		}
		for entry in entries.children {
			replaced[entry_id(entry)] = true
		}
	}
	kept := make([dynamic]Payload, 0, len(parent.payloads) + len(child.payloads), s.a)
	for payload in parent.payloads {
		if payload.node not_in replaced {
			append(&kept, payload)
		}
	}
	own := copy_payloads(child.payloads[:], s.a)
	for payload in own {
		append(&kept, payload)
	}
	parent.payloads = kept
}

@(private)
find_parent :: proc(s: ^State, id: string) -> (index: int, problem: Problem) {
	count := 0
	for loaded, i in s.loaded {
		if loaded.usable && loaded.id == id {
			index = i
			count += 1
		}
	}
	switch {
	case count == 0:
		return 0, inheritance_problem("missing parent")
	case count > 1:
		return 0, inheritance_problem("ambiguous parent")
	}
	return index, {}
}

// stack holds the sources from the child to this one. depth is len - 1.
@(private)
Stack :: struct {
	items: [MAX_DEPTH + 1]int,
	len:   int,
}

@(private)
resolve_parent :: proc(s: ^State, id: string, stack: ^Stack) -> (parent: Workflow, problem: Problem) {
	at, missing := find_parent(s, id)
	if missing.code != .None {
		return {}, missing
	}
	for used in stack.items[:stack.len] {
		if used == at {
			return {}, inheritance_problem("cycle")
		}
	}
	// The stack holds the child and at most MAX_DEPTH parents.
	if stack.len >= len(stack.items) {
		return {}, inheritance_problem("too deep")
	}
	parent, problem = resolve(s, at, stack)
	// The call's search allowance is not the parent's fault: it keeps its name.
	spent := s.scan_refused && problem.code == .Too_Large
	if problem.code != .None && problem.code != .Inheritance && !spent {
		return {}, inheritance_problem("parent unusable")
	}
	return
}

@(private)
resolve :: proc(s: ^State, index: int, stack: ^Stack) -> (result: Workflow, problem: Problem) {
	if s.watched.failed {
		return {}, inheritance_problem("not enough memory")
	}
	loaded := s.loaded[index]
	if !loaded.usable {
		return {}, inheritance_problem("parent unusable")
	}
	stack.items[stack.len] = index
	stack.len += 1
	defer stack.len -= 1
	extends := present(loaded.root, "extends")
	if extends == nil {
		if found := check_layer_duplicates(s, loaded.root); found.code != .None {
			return {}, found
		}
		result = {copy_tree(loaded.root, s.a), copy_payloads(loaded.payloads[:], s.a)}
		remove_member(&result.root, "extends")
		return
	}
	#partial switch extends.kind {
	case .String:
		parent, failed := resolve_parent(s, extends.text, stack)
		if failed.code != .None {
			return {}, failed
		}
		if found := check_layer_duplicates(s, loaded.root); found.code != .None {
			return {}, found
		}
		merge_layers(s, &parent.root, loaded.root)
		merge_payloads(s, &parent, loaded)
		return parent, {}
	case .Object:
		declaration, invalid := parse_declaration(s, loaded.root)
		if invalid.code != .None {
			return {}, invalid
		}
		parent, failed := resolve_parent(s, declaration.parent, stack)
		if failed.code != .None {
			return {}, failed
		}
		if refused := apply_declaration(s, declaration, &parent); refused.code != .None {
			return {}, refused
		}
		return parent, {}
	}
	return {}, {.Invalid_Field, "workflow", "extends", ""}
}
