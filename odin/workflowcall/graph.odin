// Package workflowcall holds the pure rules of a step that calls another
// workflow (docs/migration/noko-workflow-calls.md section 7.1): the limits of
// the call graph, the names of child runs, their records, the frozen callee
// file and the decisions taken for one call. No IO and no allocation.
package workflowcall

MAX_CALLEES      :: 16
MAX_DEPTH        :: 8
MAX_FANOUT_DEPTH :: 4
MAX_LIVE         :: 16
MAX_RUNS         :: 256
MAX_TRIES        :: 4
MAX_TREE_BYTES   :: 4 << 20 // source bytes of all callees together
MAX_ID           :: 128
EVIDENCE_BYTES   :: 192

// Node 0 is the root plan, node k is callee k-1. A width is the concurrency of
// the wave that makes the call, 1 for an ordinary step.
Edge :: struct {
	present, fanout: bool,
	width:           u8,
}

Graph :: struct {
	n:     int,
	edges: [MAX_CALLEES + 1][MAX_CALLEES + 1]Edge,
}

Graph_Refusal :: enum u8 {None, Invalid, Cycle, Depth, Fanout, Width}

// Several calls between the same pair merge to the larger demand. False for an
// index outside the graph.
graph_add :: proc(g: ^Graph, from, to: int, fanout: bool, width: u8) -> bool {
	if g == nil || g.n < 1 || g.n > MAX_CALLEES + 1 || from < 0 || from >= g.n || to < 0 || to >= g.n {
		return false
	}
	e := &g.edges[from][to]
	e.fanout = fanout || e.fanout
	e.width = max(width, e.width)
	e.present = true
	return true
}

@(private)
saturate :: proc "contextless" (v: int) -> u8 {
	return u8(min(v, 255))
}

// Refuses a cycle and every chain above the limits. node is the lowest node
// that could not be ordered for a cycle, 0 for the limits on a chain.
graph_check :: proc(g: ^Graph) -> (why: Graph_Refusal, node: int) {
	if g == nil || g.n < 1 || g.n > MAX_CALLEES + 1 {return .Invalid, 0}
	degree: [MAX_CALLEES + 1]int
	for u in 0 ..< g.n {
		for v in 0 ..< g.n {
			e := g.edges[u][v]
			if !e.present {continue}
			if e.width < 1 || e.width > 2 {return .Invalid, u}
			if v == 0 {return .Invalid, u}
			degree[u] += 1
		}
	}
	// height: calls on the longest chain below a node. fan: fan-out calls on it.
	// live: child runs that can be open below one run of the node at once.
	height, fan, live: [MAX_CALLEES + 1]u8
	done: [MAX_CALLEES + 1]bool
	ordered := 0
	for {
		next := -1
		for u in 0 ..< g.n {
			if !done[u] && degree[u] == 0 {next = u; break}
		}
		if next < 0 {break}
		done[next] = true
		ordered += 1
		for v in 0 ..< g.n {
			e := g.edges[next][v]
			if !e.present {continue}
			height[next] = max(height[next], saturate(1 + int(height[v])))
			fan[next] = max(fan[next], saturate((1 if e.fanout else 0) + int(fan[v])))
			live[next] = max(live[next], saturate(int(e.width) * (1 + int(live[v]))))
		}
		for u in 0 ..< g.n {
			if g.edges[u][next].present {degree[u] -= 1}
		}
	}
	if ordered != g.n {
		for u in 0 ..< g.n {
			if !done[u] {return .Cycle, u}
		}
	}
	if height[0] > MAX_DEPTH {return .Depth, 0}
	if fan[0] > MAX_FANOUT_DEPTH {return .Fanout, 0}
	if live[0] > MAX_LIVE {return .Width, 0}
	return .None, 0
}

// own[k] is what node k itself needs. below[k] adds everything reachable.
// Only valid for a graph that graph_check accepted.
graph_needs :: proc(g: ^Graph, own: ^[MAX_CALLEES + 1]u16) -> (below: [MAX_CALLEES + 1]u16) {
	below = own^
	n := clamp(g.n, 0, MAX_CALLEES + 1)
	// An acyclic graph is settled after at most n rounds.
	for _ in 0 ..< n {
		for u in 0 ..< n {
			for v in 0 ..< n {
				if g.edges[u][v].present {below[u] |= below[v]}
			}
		}
	}
	return
}

// The lowest callee that a fan-out reaches, directly or below it, and whose own
// needs contain a bit of mask. 0 when there is none.
graph_fanout_reach :: proc(g: ^Graph, own: ^[MAX_CALLEES + 1]u16, mask: u16) -> int {
	reached: [MAX_CALLEES + 1]bool
	n := clamp(g.n, 0, MAX_CALLEES + 1)
	for _ in 0 ..< n {
		for u in 0 ..< n {
			for v in 0 ..< n {
				e := g.edges[u][v]
				if e.present && (e.fanout || reached[u]) {reached[v] = true}
			}
		}
	}
	for k in 1 ..< n {
		if reached[k] && own[k] & mask != 0 {return k}
	}
	return 0
}
