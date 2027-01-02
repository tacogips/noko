package flowplan

// Temporary tables for phase 3. The schema pass has checked every object,
// including rows which will be replaced. All strings borrow decoded spans.
// Index zero denotes the root layer. A zero-length optional ID means absent.
@(private)
Declaration :: struct {
	id: string,
	id_offset, token: u32,
}

// One authored transition object token and its byte offset, in wire order.
@(private)
Transition_Ref :: struct {
	token, offset: u32,
}

@(private)
Layer :: struct {
	definition: Declaration,
	parent, entry: Declaration,
	nodes, steps: []Declaration,
	transitions: []Transition_Ref,
}

@(private)
Member :: enum u8 {Definition, Extends, Entry, Nodes, Steps, Transitions}

@(private)
Origin :: struct {
	layer, ordinal, offset: u32,
	member: Member,
}

@(private)
Merge_Error :: struct {
	code: enum u8 {None, Count_Limit, Duplicate_Id, Missing_Parent, Inheritance_Cycle, Unused_Base, Missing_Field},
	at, related: Origin,
	has_related: bool,
}

@(private)
Record :: struct {
	decl: Declaration,
	origin: Origin,
}

@(private)
Namespace :: struct {
	rows: [128]Record,
	count: u32,
}

@(private)
Merged :: struct {
	// Consumed by parameters and workflow requirements, including shadowed rows.
	order: [16]u32,
	depth: u32,
	entry: Record,
	nodes, steps: Namespace,
	transitions: [256]struct {token, layer, ordinal: u32},
	edge_count: u32,
}

#assert(size_of(Merged) <= 32*1024)

// resolveIdx_unique_of_nodup. The two namespaces are independent.
@(private)
resolve_record :: proc(table: ^Namespace, id: string) -> (u32, bool) {
	for row, i in table.rows[:table.count] {
		if row.decl.id == id {return u32(i), true}
	}
	return 0, false
}

// upsertRecord_preserves_nodup_and_slots. Replace the entire reference,
// including its origin. A replacement consumes no additional capacity.
@(private)
merge_records :: proc(table: ^Namespace, records: []Declaration, layer: u32, member: Member) -> Merge_Error {
	for decl, i in records {
		at := Origin{layer, u32(i), decl.id_offset, member}
		slot, found := resolve_record(table, decl.id)
		if found {
			prior := table.rows[slot].origin
			if prior.layer == layer {return {.Duplicate_Id, at, prior, true}}
		} else {
			if table.count == len(table.rows) {return {code = .Count_Limit, at = at}}
			slot = table.count
			table.count += 1
		}
		table.rows[slot] = {decl, at}
	}
	return {}
}

// Call after schema and binding byte limits. Only publish a complete merge.
// The compiler keeps this scratch result until all graph references are lowered.
@(private)
merge_layers :: proc(layers: []Layer, root_close: u32, out: ^Merged) -> Merge_Error {
	m: Merged
	if len(layers) == 0 || len(layers) > len(m.order) {return {code = .Count_Limit}}
	definition :: proc(rows: []Layer, index: int) -> Origin {
		return {u32(index), 0, rows[index].definition.id_offset, .Definition}
	}
	for layer, i in layers {
		for prev, j in layers[:i] {
			if layer.definition.id == prev.definition.id {
				return {.Duplicate_Id, definition(layers,i), definition(layers,j), true}
			}
		}
	}
	seen: [16]bool
	current := 0
	for {
		seen[current] = true
		m.depth += 1
		m.order[len(layers)-int(m.depth)] = u32(current)
		parent := layers[current].parent
		if len(parent.id) == 0 {break}
		at := Origin{layer = u32(current), offset = parent.id_offset, member = .Extends}
		found := false
		for candidate, i in layers {
			if candidate.definition.id != parent.id {continue}
			if seen[i] {return {.Inheritance_Cycle, at, definition(layers,i), true}}
			current, found = i, true
			break
		}
		if !found {return {code = .Missing_Parent, at = at}}
	}
	for _, i in layers {
		if !seen[i] {return {code = .Unused_Base, at = definition(layers,i)}}
	}
	for index in m.order[:m.depth] {
		layer := &layers[index]
		if len(layer.entry.id) != 0 {
			m.entry = {layer.entry, {index, 0, layer.entry.id_offset, .Entry}}
		}
		if err := merge_records(&m.nodes, layer.nodes, index, .Nodes); err.code != .None {return err}
		if err := merge_records(&m.steps, layer.steps, index, .Steps); err.code != .None {return err}
		for ref, i in layer.transitions {
			if m.edge_count == len(m.transitions) {
				return {code = .Count_Limit, at = {layer = index, ordinal = u32(i), offset = ref.offset, member = .Transitions}}
			}
			m.transitions[m.edge_count] = {ref.token, index, u32(i)}
			m.edge_count += 1
		}
	}
	if len(m.entry.decl.id) == 0 {return {code = .Missing_Field, at = {offset = root_close, member = .Entry}}}
	if m.nodes.count == 0 {return {code = .Count_Limit, at = {offset = root_close, member = .Nodes}}}
	if m.steps.count == 0 {return {code = .Count_Limit, at = {offset = root_close, member = .Steps}}}
	out^ = m
	return {}
}
