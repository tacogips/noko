// Quint model of the flowgraph analyzer (design.md "Invariants to review").
//
// One action per analyzer operation: init, load (1..4 vertices, an entry and
// an ordered edge list; invalid inputs are refused), pivot (one per call until
// k = n). The post-state records the operation and every input.
//
// Reachability is modeled independently of Warshall: `walks` extends walks one
// edge at a time, lengths 1 through n, and an extension may only pass through
// vertices below k. Matrix cells, the unreachable list and the cyclic list are
// derived from those walks. `safe` is written from the design text over the
// recorded graph and checks closure, tails and ordering without calling the
// derivation of the lists.
//
// Out of model scope: sizes above 4 vertices and above 3 edges, the 128 and
// 1024 caps, negative inputs, JSON parsing, rendering and I/O.
module flowgraph {
  type Edge = { src: int, dst: int }

  var op: str
  var inN: int
  var inEntry: int
  var inEdges: List[Edge]
  var accepted: bool
  var phase: str
  var n: int
  var entry: int
  var edgeCount: int
  var k: int
  var edges: List[Edge]
  var cells: List[bool]
  var unreachable: List[int]
  var cyclic: List[int]

  // ---------------------------------------------------------------------
  // Independent reachability by bounded walks
  // ---------------------------------------------------------------------

  pure def hasEdge(es: List[Edge], i: int, j: int): bool =
    es.indices().exists(x => es[x].src == i and es[x].dst == j)

  pure def hasOut(es: List[Edge], i: int): bool = es.indices().exists(x => es[x].src == i)
  pure def hasIn(es: List[Edge], i: int): bool = es.indices().exists(x => es[x].dst == i)

  // Walks of one more edge. The old end vertex becomes internal, so it must be < k.
  pure def ext(s: Set[(int, int)], es: List[Edge], kk: int): Set[(int, int)] =
    es.indices().fold(Set(), (acc, x) =>
      acc.union(s.filter(p => p._2 == es[x].src and p._2 < kk).map(p => (p._1, es[x].dst))))

  // Pairs joined by a walk of length 1..nn whose internal vertices are < kk.
  pure def walks(es: List[Edge], nn: int, kk: int): Set[(int, int)] = {
    val s1: Set[(int, int)] = es.indices().map(x => (es[x].src, es[x].dst))
    2.to(nn).fold((s1, s1), (acc, l) => {
      val nx = ext(acc._1, es, kk)
      (nx, acc._2.union(nx))
    })._2
  }

  pure def cellsOf(es: List[Edge], nn: int, kk: int): List[bool] = {
    val w = walks(es, nn, kk)
    range(0, nn * nn).foldl(List(), (acc, c) => acc.append(w.contains((c / nn, c % nn))))
  }

  pure def unreachableOf(cs: List[bool], nn: int, en: int): List[int] =
    range(0, nn).foldl(List(), (acc, i) =>
      if (i != en and not(cs[en * nn + i])) acc.append(i) else acc)

  pure def cyclicOf(cs: List[bool], nn: int): List[int] =
    range(0, nn).foldl(List(), (acc, i) => if (cs[i * nn + i]) acc.append(i) else acc)

  pure def validLoad(nn: int, en: int, es: List[Edge]): bool =
    nn >= 1 and en >= 0 and en < nn and
    es.indices().forall(x => es[x].src >= 0 and es[x].src < nn and es[x].dst >= 0 and es[x].dst < nn)

  // ---------------------------------------------------------------------
  // Transitions
  // ---------------------------------------------------------------------

  action commit(o: str, ni: int, ne: int, ned: List[Edge], acc: bool,
                ph: str, nn: int, en: int, ec: int, kk: int, es: List[Edge]): bool = {
    val cs = if (ph == "Empty") List() else cellsOf(es, nn, kk)
    all {
      op' = o,
      inN' = ni,
      inEntry' = ne,
      inEdges' = ned,
      accepted' = acc,
      phase' = ph,
      n' = nn,
      entry' = en,
      edgeCount' = ec,
      k' = kk,
      edges' = es,
      cells' = cs,
      unreachable' = if (ph == "Done") unreachableOf(cs, nn, en) else List(),
      cyclic' = if (ph == "Done") cyclicOf(cs, nn) else List(),
    }
  }

  action init: bool = commit("init", 0, 0, List(), true, "Empty", 0, 0, 0, 0, List())

  action loadWith(nn: int, en: int, es: List[Edge]): bool =
    if (phase == "Empty" and validLoad(nn, en, es))
      commit("load", nn, en, es, true, "Running", nn, en, es.length(), 0, es)
    else
      commit("load", nn, en, es, false, phase, n, entry, edgeCount, k, edges)

  action pivot: bool =
    if (phase == "Running" and k < n)
      commit("pivot", 0, 0, List(), true,
             if (k + 1 == n) "Done" else "Running", n, entry, edgeCount, k + 1, edges)
    else
      commit("pivot", 0, 0, List(), false, phase, n, entry, edgeCount, k, edges)

  val PAIRS: Set[Edge] = tuples(0.to(3), 0.to(3)).map(p => { src: p._1, dst: p._2 })

  action load: bool = {
    nondet nn = 0.to(4).oneOf()
    nondet en = 0.to(4).oneOf()
    nondet e1 = PAIRS.oneOf()
    nondet e2 = PAIRS.oneOf()
    nondet e3 = PAIRS.oneOf()
    nondet cnt = 0.to(3).oneOf()
    loadWith(nn, en, List(e1, e2, e3).slice(0, cnt))
  }

  action step: bool = any {
    load,
    pivot,
  }

  // ---------------------------------------------------------------------
  // Invariant, from the design text over the recorded graph
  // ---------------------------------------------------------------------

  pure def cellIn(cs: List[bool], nn: int, i: int, j: int): bool = cs[i * nn + j]

  pure def ascending(l: List[int], lo: int, hi: int): bool =
    l.indices().forall(x => l[x] >= lo and l[x] < hi and (x == 0 or l[x - 1] < l[x]))

  val safe = {
    val live = phase != "Empty"
    and {
      or { phase == "Empty", phase == "Running", phase == "Done" },
      // Empty carries nothing.
      (phase != "Empty") or (n == 0 and k == 0 and entry == 0 and edgeCount == 0 and
        edges.length() == 0 and cells.length() == 0),
      // Running has a valid graph and one pivot per step so far.
      (phase != "Running") or (n >= 1 and n <= 4 and k >= 0 and k < n and entry < n),
      (phase != "Done") or (n >= 1 and n <= 4 and k == n and entry < n),
      // Lists are empty until Done.
      (phase == "Done") or (unreachable.length() == 0 and cyclic.length() == 0),
      // The recorded graph is what was loaded.
      (not(live)) or (edgeCount == edges.length() and
        edges.indices().forall(x => edges[x].src < n and edges[x].dst < n)),
      (not(live)) or cells.length() == n * n,
      // Base: before any pivot a cell is exactly a local edge (no identity seed).
      (not(live and k == 0)) or
        0.to(n - 1).forall(i => 0.to(n - 1).forall(j => cellIn(cells, n,i, j) == hasEdge(edges, i, j))),
      // Every edge is always a cell, and every cell has an edge out and an edge in.
      (not(live)) or edges.indices().forall(x => cellIn(cells, n,edges[x].src, edges[x].dst)),
      (not(live)) or
        0.to(n - 1).forall(i => 0.to(n - 1).forall(j =>
          (not(cellIn(cells, n,i, j))) or (hasOut(edges, i) and hasIn(edges, j)))),
      // Done: closed under composition.
      (phase != "Done") or
        0.to(n - 1).forall(i => 0.to(n - 1).forall(j => 0.to(n - 1).forall(m =>
          (not(cellIn(cells, n,i, m) and cellIn(cells, n,m, j))) or cellIn(cells, n,i, j)))),
      // Done reports: ordered, bounded, entry never unreachable, tails not cyclic.
      (phase != "Done") or (
        ascending(unreachable, 0, n) and ascending(cyclic, 0, n) and
        unreachable.length() <= n - 1 and
        unreachable.indices().forall(x => unreachable[x] != entry and
          not(hasEdge(edges, entry, unreachable[x]))) and
        cyclic.indices().forall(x => hasOut(edges, cyclic[x]) and hasIn(edges, cyclic[x]))),
      // Only load and pivot can be refused. State preservation on refusal is
      // proved in Flowgraph.lean and exercised by refused_load_run and
      // out_of_phase_run.
      accepted or (op == "load") or (op == "pivot"),
    }
  }

  // ---------------------------------------------------------------------
  // Named cases
  // ---------------------------------------------------------------------

  // Cycle 1 <-> 2 with entry 0 as its incoming tail.
  run success_run =
    init.then(loadWith(3, 0, List({ src: 0, dst: 1 }, { src: 1, dst: 2 }, { src: 2, dst: 1 })))
      .then(pivot).then(pivot).then(pivot)
      .expect(phase == "Done" and k == 3 and n == 3 and entry == 0 and edgeCount == 3 and
        unreachable == List() and cyclic == List(1, 2) and accepted and op == "pivot" and
        cells == List(false, true, true, false, true, true, false, true, true))

  run initial_run =
    init.expect(phase == "Empty" and n == 0 and k == 0 and cells == List() and op == "init")

  run isolated_entry_run =
    init.then(loadWith(1, 0, List())).then(pivot)
      .expect(phase == "Done" and unreachable == List() and cyclic == List() and cells == List(false))

  run self_loop_run =
    init.then(loadWith(2, 0, List({ src: 0, dst: 0 }, { src: 0, dst: 1 }))).then(pivot).then(pivot)
      .expect(phase == "Done" and cyclic == List(0) and unreachable == List())

  // Incoming tail 0, cycle 1 <-> 2, outgoing tail 3: tails are not members.
  run tails_run =
    init.then(loadWith(4, 0, List({ src: 0, dst: 1 }, { src: 1, dst: 2 },
                                  { src: 2, dst: 1 }, { src: 2, dst: 3 })))
      .then(pivot).then(pivot).then(pivot).then(pivot)
      .expect(phase == "Done" and cyclic == List(1, 2) and unreachable == List())

  // A cycle nobody enters is cyclic and unreachable.
  run disconnected_cycle_run =
    init.then(loadWith(3, 0, List({ src: 1, dst: 2 }, { src: 2, dst: 1 })))
      .then(pivot).then(pivot).then(pivot)
      .expect(phase == "Done" and cyclic == List(1, 2) and unreachable == List(1, 2))

  run nonfirst_entry_run =
    init.then(loadWith(3, 1, List({ src: 1, dst: 2 }))).then(pivot).then(pivot).then(pivot)
      .expect(phase == "Done" and entry == 1 and unreachable == List(0) and cyclic == List())

  run parallel_edges_run =
    init.then(loadWith(2, 0, List({ src: 0, dst: 1 }, { src: 0, dst: 1 }))).then(pivot).then(pivot)
      .expect(phase == "Done" and edgeCount == 2 and cyclic == List() and unreachable == List())

  // Convergence-shaped graph from the real sample: work <-> review, review -> done.
  run convergence_run =
    init.then(loadWith(3, 0, List({ src: 0, dst: 1 }, { src: 1, dst: 0 }, { src: 1, dst: 2 })))
      .then(pivot).then(pivot).then(pivot)
      .expect(phase == "Done" and cyclic == List(0, 1) and unreachable == List())

  run refused_load_run =
    init.then(loadWith(0, 0, List()))
      .expect(phase == "Empty" and not(accepted) and op == "load")
      .then(loadWith(2, 2, List()))
      .expect(phase == "Empty" and not(accepted))
      .then(loadWith(2, 0, List({ src: 0, dst: 2 })))
      .expect(phase == "Empty" and not(accepted) and n == 0)
      .then(loadWith(2, 1, List({ src: 0, dst: 1 })))
      .expect(phase == "Running" and accepted and n == 2 and entry == 1)

  run out_of_phase_run =
    init.then(pivot)
      .expect(phase == "Empty" and not(accepted) and op == "pivot")
      .then(loadWith(2, 0, List({ src: 0, dst: 1 })))
      .then(loadWith(1, 0, List()))
      .expect(phase == "Running" and not(accepted) and n == 2 and k == 0)
      .then(pivot).then(pivot)
      .expect(phase == "Done" and accepted)
      .then(pivot)
      .expect(phase == "Done" and not(accepted) and k == 2)
      .then(loadWith(1, 0, List()))
      .expect(phase == "Done" and not(accepted) and n == 2)
}
