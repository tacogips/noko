package flowplan

// Checked window declarations (docs/migration/noko-fanout-window.md).
// Only compile_checked accepts the window key. compile and every legacy
// accessor keep their original behavior. A window edge never reports items
// through Edge_View, item or item_text, so a legacy consumer rejects it.

WINDOW_MAX_ITEMS :: 254
WINDOW_MAX_CONCURRENCY :: 2
WINDOW_MAX_TEXT :: 4096

Plan_Mode :: enum u8 {Legacy, Checked_Window}

Window_Edge :: struct {
	tagged: bool, // false for every legacy wave and non-wave edge
	count, concurrency: u32, // count may be zero for a tagged edge
}

// Mode the plan was compiled in. A plan owns its mode until release.
plan_mode :: proc(p: ^Plan) -> (Plan_Mode, bool) {
	b := backing(p)
	if b == nil {return .Legacy,false}
	return b.mode,true
}

// Operands across all window edges, at most WINDOW_MAX_ITEMS.
window_total :: proc(p: ^Plan) -> (u32, bool) {
	b := backing(p)
	if b == nil {return 0,false}
	return b.graph.n_window,true
}

// Fails only for a released plan or an edge index out of range.
window_edge :: proc(p: ^Plan, i: Edge_Index) -> (Window_Edge, bool) {
	b := backing(p)
	if b == nil || u32(i) >= b.graph.n_edges {return {},false}
	e := &b.graph.edges[i]
	if !e.window {return {},true}
	return {true,e.window_count,e.concurrency},true
}

@(private)
window_span :: proc(b: ^Backing, i: Edge_Index, k: u32) -> (Span, bool) {
	if u32(i) >= b.graph.n_edges {return {},false}
	e := &b.graph.edges[i]
	if !e.window || k >= e.window_count {return {},false}
	at := u64(e.window_first) + u64(k)
	if at >= u64(b.graph.n_window) {return {},false}
	return b.graph.window_items[at],true
}

// Resolved size in bytes of operand k, at most WINDOW_MAX_TEXT.
window_item_size :: proc(p: ^Plan, i: Edge_Index, k: u32) -> (u32, bool) {
	b := backing(p)
	if b == nil {return 0,false}
	span, ok := window_span(b,i,k)
	return span.size,ok
}

// Resolved operand text, borrowed from the plan until release.
// Copy it before releasing the plan.
window_item_text :: proc(p: ^Plan, i: Edge_Index, k: u32) -> (string, bool) {
	b := backing(p)
	if b == nil {return "",false}
	span, ok := window_span(b,i,k)
	if !ok || span.size > WINDOW_MAX_TEXT || u64(span.offset) + u64(span.size) > u64(len(b.pool)) {return "",false}
	return material(b.pool,span),true
}
