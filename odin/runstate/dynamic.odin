package runstate

// A fan-out over items produced during the run
// (docs/migration/noko-dynamic-fanout.md section 8). The items are a pure
// function of the plan and the stored source result, so replay derives them
// again and none of them is stored a second time.

import fc "../flowcore"

// lifetime: spans index Workspace.text (items) and Workspace.arena (results);
// both live in the same Workspace value and are copied with it.
Dynamic_Wave :: struct {
	on:      bool,
	refusal: fc.Items_Refusal, // why the last settlement was turned into a failure
	n:       u32,
	used:    u32, // bytes of arena
	joined:  u32, // bytes of the join text so far, brackets included
	decisive: Key, // first final dependency failure, if any
	items:   [fc.MAX_DYNAMIC_ITEMS]fc.Span,
	results: [fc.MAX_DYNAMIC_ITEMS]fc.Span,
}

// The number of items one wave of this run may have. It bounds every item index.
item_limit :: proc "contextless" (h: Header) -> u32 {
	return fc.MAX_DYNAMIC_ITEMS if h.dynamic_items else fc.MAX_ITEMS
}

// The one rule for a failed step that keeps its report: a command or data step,
// and under a dynamic run also the source and the workers of its fan-out.
keeps_evidence :: proc(plan: ^fc.Plan, h: Header, step: u32) -> bool {
	if !h.commands {return false}
	if fc.kind_traits(fc.plan_node_kind(plan, step)).evidence {return true}
	return h.dynamic_items && (fc.plan_dynamic_source(plan, step) || fc.plan_dynamic_worker(plan, step))
}

// Why the settlement just prepared in s turned a success into a failure.
items_refusal :: proc(s: ^Workspace) -> fc.Items_Refusal {
	return s.dyn.refusal
}

// Changes only s.dyn. text is not changed: it may be s.text itself.
@(private)
dynamic_check :: proc(s: ^Workspace, plan: ^fc.Plan, t: fc.Ticket, text: []u8, graph: ^fc.Dependency_Graph) -> fc.Items_Refusal {
	if t.wave == 0 {
		if !fc.plan_dynamic_source(plan, t.step) {return .None}
		n, why := fc.items_find(text, fc.plan_items_from(plan, t.step), &s.dyn.items)
		s.dyn.n = n
		row := &plan.steps[t.step]
		if why == .None && row.mixed.present {
			if n != 2 {return .Count}
			for span in s.dyn.items[:n] {
				if !fc.mixed_singleton(text[span.off:][:span.len]) {return .Type}
			}
		}
		if why == .None && row.dependencies {
			return fc.dependency_find(text, s.dyn.items[:n], fc.plan_text(plan, row.branch_id_from),
				fc.plan_text(plan, row.depends_on_from), graph)
		}
		return why
	}
	if !s.dyn.on {return .None}
	// Quotes and the escaped text, and a comma after an earlier result.
	size := fc.escaped_size(text) + 2 + int(s.dyn.joined > 2)
	if size > fc.MAX_JOINED_BYTES - int(s.dyn.joined) {return .Join_Size}
	s.dyn.joined += u32(size)
	return .None
}

// The join input: every worker result in item order, escaped as join_items does.
// False when the text is not exactly the size counted on the way.
@(private)
dynamic_join :: proc(s: ^Workspace) -> bool {
	if s.dyn.n > len(s.dyn.results) {return false}
	n, ok := render_dynamic_join(s,s.text[:],s.dyn.results[:s.dyn.n],s.dyn.used,s.dyn.joined)
	if !ok {return false}
	s.input = result_ref(s.text[:n])
	return true
}

@(private)
render_dynamic_join :: proc(s: ^Workspace, dst: []u8, results: []fc.Span, used, joined: u32) -> (int, bool) {
	hex := "0123456789abcdef"
	n := len(results)
	if n == 0 || n > fc.MAX_DYNAMIC_ITEMS || joined < 2 || joined > fc.MAX_JOINED_BYTES || int(joined) > len(dst) {return 0, false}
	want := int(joined)
	dst[0] = '['
	pos := 1
	for i in 0 ..< n {
		span := results[i]
		if span.len == 0 || span.len > fc.MAX_TEXT_BYTES || int(span.off) + int(span.len) > int(used) {return 0, false}
		result := s.arena[span.off:][:span.len]
		// Quotes, escapes, the separator and the closing bracket still to come.
		need := fc.escaped_size(result) + 2 + int(i > 0) + 1
		if need > want - pos {return 0, false}
		if i > 0 {dst[pos] = ','; pos += 1}
		dst[pos] = '"'
		pos += 1
		for b in result {
			if b == '"' || b == 92 {
				dst[pos], dst[pos + 1] = 92, b
				pos += 2
			} else if b < 32 {
				dst[pos], dst[pos + 1] = 92, 'u'
				dst[pos + 2], dst[pos + 3] = '0', '0'
				dst[pos + 4], dst[pos + 5] = hex[b >> 4], hex[b & 15]
				pos += 6
			} else {
				dst[pos] = b
				pos += 1
			}
		}
		dst[pos] = '"'
		pos += 1
	}
	dst[pos] = ']'
	pos += 1
	if pos != want {return 0, false}
	return pos, true
}

// After the source of a dynamic fan-out closed. bytes is its result, which the
// hash already covers. Items are decoded in place in s.text.
@(private)
dynamic_open :: proc(s: ^Workspace, step: u32, bytes: []u8) {
	n := s.dyn.n
	s.source_step = step
	s.slots = {}
	s.input = {}
	if n == 0 {
		s.text[0], s.text[1] = '[', ']'
		s.input = result_ref(s.text[:2])
		s.dyn = {}
		return
	}
	copy(s.text[:], bytes) // copy allows overlap: a pass source is s.text itself
	fc.items_decode(s.text[:len(bytes)], &s.dyn.items, n)
	s.dyn.on = true
	s.dyn.used = 0
	s.dyn.joined = 2
}

// Keeps one worker result until the join. The raw bytes always fit the arena,
// because their escaped form fitted the join text of the same size.
@(private)
dynamic_result :: proc(s: ^Workspace, item: u32, bytes: []u8) -> bool {
	if item >= fc.MAX_DYNAMIC_ITEMS || len(bytes) > len(s.arena) - int(s.dyn.used) {return false}
	s.dyn.results[item] = {s.dyn.used, u32(len(bytes))}
	copy(s.arena[s.dyn.used:], bytes)
	s.dyn.used += u32(len(bytes))
	return true
}
