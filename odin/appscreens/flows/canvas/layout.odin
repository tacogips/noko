// Pure geometry of the Workflows canvas: where the steps of a workflow stand and
// which corners an edge turns. No allocation, i64 world points.
// docs/migration/noko-app-workflows.md, section 6.1.
package flowcanvas

MAX_STEPS :: 128
MAX_EDGES :: 512
NODE_W :: 176
NODE_H :: 64
GAP_X :: 96
GAP_Y :: 40
MARGIN :: 40
MAX_EXTENT :: i64(1) << 24
MUTANT :: #config(FLOWCANVAS_MUTANT, "") // test only

Edge :: struct {
	from, to: u16,
	back:     bool,
}

Place :: struct {
	layer, row: u16,
	x, y:       i64,
}

Size :: struct {
	w, h: i64,
}

// Sets places[i] for each step and back for each edge. False for no steps, more
// than a limit, a short places, or an index out of range; then nothing is used.
layout :: proc "contextless" (steps, entry: int, edges: []Edge, places: []Place) -> (world: Size, ok: bool) {
	if steps < 1 || steps > MAX_STEPS || len(edges) > MAX_EDGES || len(places) < steps {return {}, false}
	if entry < 0 || entry >= steps {return {}, false}
	for e in edges {
		if int(e.from) >= steps || int(e.to) >= steps {return {}, false}
	}

	// Depth-first search with one edge cursor per step, no recursion. A step is
	// finished after all it reaches, so the reverse finishing order is a
	// topological order of the forward edges.
	visited: [MAX_STEPS]bool
	stack: [MAX_STEPS]u16
	cursor: [MAX_STEPS]int
	rank: [MAX_STEPS]int
	order: [MAX_STEPS]u16 // order[rank] is the step
	finished := 0
	for i in -1 ..< steps {
		root := entry if i < 0 else i
		if visited[root] {continue}
		visited[root] = true
		stack[0] = u16(root)
		depth := 1
		for depth > 0 {
			u := int(stack[depth - 1])
			next := -1
			for cursor[u] < len(edges) {
				e := edges[cursor[u]]
				cursor[u] += 1
				if int(e.from) == u && !visited[e.to] {
					next = int(e.to)
					break
				}
			}
			if next >= 0 {
				visited[next] = true
				stack[depth] = u16(next)
				depth += 1
				continue
			}
			depth -= 1
			rank[u] = steps - 1 - finished
			order[rank[u]] = u16(u)
			finished += 1
		}
	}
	for &e in edges {
		e.back = rank[e.to] <= rank[e.from]
	}

	// Longest path in rank order: every predecessor of a step is done before it.
	layer: [MAX_STEPS]int
	placed: [MAX_STEPS]bool
	for r in 0 ..< steps {
		u := order[r]
		for e in edges {
			if e.from != u || e.back {continue}
			when MUTANT == "first_layer" {
				if placed[e.to] {continue}
			}
			placed[e.to] = true
			layer[e.to] = max(layer[e.to], layer[u] + 1)
		}
	}

	rows: [MAX_STEPS]int // steps of each layer
	layers, most := 0, 0
	for i in 0 ..< steps {
		places[i] = {layer = u16(layer[i]), row = u16(rows[layer[i]])}
		rows[layer[i]] += 1
		layers = max(layers, layer[i] + 1)
		most = max(most, rows[layer[i]])
	}
	for i in 0 ..< steps {
		p := &places[i]
		n := rows[int(p.layer)]
		p.x = MARGIN + i64(NODE_W + GAP_X) * i64(p.layer)
		p.y = MARGIN + i64((NODE_H + GAP_Y) / 2) * i64(most - n) + i64(NODE_H + GAP_Y) * i64(p.row)
	}
	world.w = 2 * MARGIN + NODE_W * i64(layers) + GAP_X * i64(layers - 1)
	world.h = 2 * MARGIN + NODE_H * i64(most) + GAP_Y * i64(most - 1)
	return world, true
}

// The corners of an edge: 4 for a forward edge, 6 for one that goes back.
edge_path :: proc "contextless" (from, to: Place, back: bool, out: ^[6][2]i64) -> int {
	start := [2]i64{from.x + NODE_W, from.y + NODE_H / 2}
	end := [2]i64{to.x, to.y + NODE_H / 2}
	if !back {
		turn := to.x - GAP_X / 2
		out[0] = start
		out[1] = {turn, start.y}
		out[2] = {turn, end.y}
		out[3] = end
		return 4
	}
	right := start.x + 24
	under := max(from.y, to.y) + NODE_H + 20
	left := to.x - 24
	out[0] = start
	out[1] = {right, start.y}
	out[2] = {right, under}
	out[3] = {left, under}
	out[4] = {left, end.y}
	out[5] = end
	return 6
}
