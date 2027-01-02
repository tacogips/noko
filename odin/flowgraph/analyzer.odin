package flowgraph

// The pure 3-phase analyzer of design.md ("Invariants to review"), matching
// proofs/Flowgraph.lean `analyzerInit`, `analyzerLoad`, `analyzerPivot` and
// `analyzerReport` branch for branch.
//
// After `k` pivots r[i][j] holds exactly when a positive-length walk from i to
// j exists whose internal vertices are all below k. Identity is never seeded,
// so r[i][i] means a real cycle through i: cycle tails are not members.
// Storage is the value itself: no allocation, no recursion, at most 128^3
// updates. Indices and counts are `int` within the caps above.

Phase :: enum u8 {
	Empty,
	Running,
	Done,
}

Edge :: struct {
	from, to: int,
}

Analyzer :: struct {
	phase:      Phase,
	n:          int,
	entry:      int,
	edge_count: int,
	k:          int,
	r:          [MAX_STEPS][MAX_STEPS]bool,
}

analyzer_init :: proc "contextless" (a: ^Analyzer) {
	a^ = {}
}

// Guards first, then seed. Any guard violation returns false and leaves the
// analyzer untouched.
analyzer_load :: proc "contextless" (a: ^Analyzer, n, entry: int, edges: []Edge) -> bool {
	if a.phase != .Empty { return false }
	if n < 1 || n > MAX_STEPS || entry < 0 || entry >= n || len(edges) > MAX_TRANSITIONS {
		return false
	}
	for e in edges {
		if e.from < 0 || e.from >= n || e.to < 0 || e.to >= n { return false }
	}
	a.r = {}
	for e in edges {
		a.r[e.from][e.to] = true // parallel and self edges included
	}
	a.n = n
	a.entry = entry
	a.edge_count = len(edges)
	a.k = 0
	a.phase = .Running
	return true
}

// One in-place row-major Warshall sweep for pivot k.
analyzer_pivot :: proc "contextless" (a: ^Analyzer) -> bool {
	if a.phase != .Running || a.k >= a.n { return false }
	k := a.k
	for i in 0 ..< a.n {
		for j in 0 ..< a.n {
			a.r[i][j] = a.r[i][j] || (a.r[i][k] && a.r[k][j])
		}
	}
	a.k += 1
	if a.k == a.n { a.phase = .Done }
	return true
}

// Ascending index lists written into caller storage (each at least n long).
// Both are empty until the phase is Done.
analyzer_report :: proc "contextless" (a: ^Analyzer, unreachable, cyclic: []int) -> (nu, nc: int) {
	if a.phase != .Done { return 0, 0 }
	for i in 0 ..< a.n {
		if i != a.entry && !a.r[a.entry][i] {
			unreachable[nu] = i
			nu += 1
		}
		if a.r[i][i] {
			cyclic[nc] = i
			nc += 1
		}
	}
	return
}
