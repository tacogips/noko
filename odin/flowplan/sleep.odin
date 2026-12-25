package flowplan

// The sleep node of noko-plan-2: {"sleep":{"durationMs":N}}.

// flowrun.MAX_DEADLINE_MS; flowplan/local asserts that they are equal.
MAX_SLEEP_MS :: 86_399_000

Sleep_View :: struct {duration_ms: u32}

@(private)
schema_sleep :: proc(s: ^Schema, i: u32) -> bool {
	f: Fields
	return fields(s, i, {"durationMs"}, 1, &f) && positive(s, f.values[0], MAX_SLEEP_MS)
}

@(private)
lower_sleep :: proc(p: ^Preparation, b: ^Backing, node: int, obj: u32) {
	s := &p.schema
	b.sleeps[node] = validated_uint(s, lookup_member(s, lookup_member(s, obj, "sleep"), "durationMs"))
}

sleep :: proc(p: ^Plan, i: Node_Index) -> (Sleep_View, bool) {
	b := backing(p)
	if b == nil || u32(i) >= b.graph.n_nodes || b.graph.nodes[i].kind != .Sleep {return {}, false}
	return {b.sleeps[i]}, true
}
