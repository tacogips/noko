// Physical schedule oracle. Slot order: current, previous, candidate,
// retired current, retired previous. Tree equality includes both ID and pin.
module install {
  type Tree = { id: int, pin: int }
  type Change = { effect: str, src: int, dst: int }
  type Layout = { trees: List[Tree], cleanup: Set[int], journal: int, receipt: int,
                  review: int, sequence: int }
  type Observation = { layout: Layout, root: int, partial: int, incomplete: bool }
  type Event = { op: str, input: int, observed: Observation, effect: Change, status: str }
  pure val MAX = 18446744073709551615
  pure val empty: Tree = { id: 0, pin: 0 }
  pure val A: Tree = { id: 1, pin: 11 }
  pure val B: Tree = { id: 2, pin: 12 }
  pure val C: Tree = { id: 3, pin: 13 }
  pure val X: Tree = { id: 4, pin: 14 }
  pure def ch(effect: str, src: int, dst: int): Change = { effect: effect, src: src, dst: dst }
  pure val none = ch("None", -1, -1)
  pure val write = ch("Write_Intent", -1, -1)
  pure val receipt = ch("Publish_Receipt", -1, -1)
  pure val clear = ch("Clear_Intent", -1, -1)
  pure val copy = ch("Copy_Candidate", -1, 2)
  pure def move(src: int, dst: int): Change = ch("Move_Exclusive", src, dst)
  pure def swap(src: int, dst: int): Change = ch("Swap", src, dst)
  pure def cleanup(src: int): List[Change] =
    [ch("Start_Cleanup", src, -1), ch("Remove_Tree", src, -1)]
  pure def original(kind: str, seq: int): Layout = {
    val cur = if (kind == "First" or kind == "None") empty else A
    val prev = if (kind == "None" or kind == "First" or kind == "UpgradeSingle" or kind == "UninstallSingle") empty else B
    val prior = if (cur == empty) 0 else 1
    { trees: [cur, prev, empty, empty, empty], cleanup: Set(), journal: 0, receipt: prior, review: prior, sequence: seq }
  }
  pure def forward(kind: str): List[Change] =
    if (kind == "None") []
    else if (kind == "First") [write, copy, move(2, 0), receipt, clear]
    else if (kind == "UpgradeSingle") [write, copy, swap(2, 0), move(2, 1), receipt, clear]
    else if (kind == "Upgrade") [write, copy, move(1, 4), swap(2, 0), move(2, 1), receipt]
      .concat(cleanup(4)).append(clear)
    else if (kind == "Rollback") [write, swap(1, 0), receipt, clear]
    else if (kind == "UninstallSingle") [write, move(0, 3), receipt].concat(cleanup(3)).append(clear)
    else [write, move(0, 3), move(1, 4), receipt].concat(cleanup(3)).concat(cleanup(4)).append(clear)

  pure def apply(l: Layout, e: Change): Layout =
    if (e.effect == "Write_Intent") l.with("journal", 2)
    else if (e.effect == "Copy_Candidate") l.with("trees", l.trees.replaceAt(2, C))
    else if (e.effect == "Move_Exclusive")
      l.with("trees", l.trees.replaceAt(e.dst, l.trees[e.src]).replaceAt(e.src, empty))
    else if (e.effect == "Swap")
      l.with("trees", l.trees.replaceAt(e.dst, l.trees[e.src]).replaceAt(e.src, l.trees[e.dst]))
    else if (e.effect == "Publish_Receipt") l.with("receipt", 2).with("review", 2).with("sequence", l.sequence + 1)
    else if (e.effect == "Start_Cleanup") l.with("cleanup", l.cleanup.union(Set(e.src)))
    else if (e.effect == "Remove_Tree") l.with("trees", l.trees.replaceAt(e.src, empty))
    else if (e.effect == "Clear_Intent") l.with("journal", 0).with("cleanup", Set())
    else l

  pure def positions(origin: Layout, changes: List[Change]): List[Layout] =
    changes.foldl([origin], (xs, e) => xs.append(apply(xs[xs.length() - 1], e)))

  pure def matching(origin: Layout, changes: List[Change], o: Observation, allowIncomplete: bool): Set[int] = {
    val ps = positions(origin, changes)
    changes.indices().filter(i => and {
      o.root == 1,
      ps[i] == o.layout,
      o.partial == -1 or (o.layout.cleanup.contains(o.partial) and changes[i] == ch("Remove_Tree", o.partial, -1)),
      not(o.incomplete) or (allowIncomplete and o.layout.trees[2] == C),
    })
  }

  pure def recover(kind: str, seq: int, o: Observation): List[Change] = {
    val l = o.layout
    val old = original(kind, seq)
    val fs = forward(kind)
    val found = matching(old, fs, o, l.receipt != 2 and l.trees[0] == old.trees[0] and l.trees[1] == old.trees[1])
    val index = found.fold(0, (a, i) => if (i > a) i else a)
    if (o.root != 1 or l.journal != 2) []
    else if (l.receipt == 2)
      if (found.size() == 1 and not(o.incomplete)) fs.slice(index, fs.length()) else []
    else if (l.cleanup.contains(2)) {
      val restored = old.with("journal", 2).with("cleanup", Set(2)).with("trees", old.trees.replaceAt(2, l.trees[2]))
      if (l != restored or (l.trees[2] != C and l.trees[2] != empty)
          or (o.partial != -1 and (o.partial != 2 or l.trees[2] != C))
          or (o.incomplete and l.trees[2] != C)) []
      else if (l.trees[2] == C) [ch("Remove_Tree", 2, -1), clear] else [clear]
    }
    else if (found.size() != 1 or (o.incomplete and index != 2)) []
    else {
      val undo = fs.slice(0, index).foldl([], (out, e) =>
        if (e.effect == "Move_Exclusive" or e.effect == "Swap") [ch(e.effect, e.dst, e.src)].concat(out)
        else out)
      if (l.trees.select(t => t == C).length() != 0) undo.concat(cleanup(2)).append(clear) else undo.append(clear)
    }
  }

  pure val initial = { layout: original("First", 0), root: 1, partial: -1, incomplete: false }
  pure def event(op: str, input: int, effect: Change, status: str): Event =
    { op: op, input: input, observed: initial, effect: effect, status: status }

  var s: { kind: str, seq: int, disk: Observation, origin: Observation, mode: str,
           due: int, undoCrash: bool, enteredSwap: bool, partialCommit: bool, repeated: bool }
  var last: Event

  action init = all {
    s' = { kind: "None", seq: 0, disk: initial, origin: initial, mode: "None", due: 0,
           undoCrash: false, enteredSwap: false, partialCommit: false, repeated: false },
    last' = event("init", 0, none, "None"),
  }

  action begin(kind: str, seq: int): bool = all {
    s.kind == "None",
    s' = s.with("kind", kind).with("seq", seq)
      .with("disk", initial.with("layout", original(kind, seq)))
      .with("mode", if (seq == MAX) "Malformed" else "Forward"),
    last' = event(kind, seq, none, if (seq == MAX) "Malformed" else "Preview"),
  }

  val schedule = if (s.mode == "Forward") forward(s.kind)
    else if (s.mode == "Recovery") recover(s.kind, s.seq, s.origin) else []
  val anchor = if (s.mode == "Recovery") s.origin.layout else original(s.kind, s.seq)
  val matches = matching(anchor, schedule, s.disk, s.mode == "Recovery")
  val index = matches.fold(0, (a, i) => if (i > a) i else a)
  val nextEffect = if (matches.size() == 1) schedule[index] else none

  action enact: bool = {
    val e = nextEffect
    val d = s.disk
    val removed = e.effect == "Remove_Tree"
    all {
      e != none, s.due == 0,
      s' = s.with("disk", d.with("layout", apply(d.layout, e))
              .with("partial", if (removed) -1 else d.partial)
              .with("incomplete", if (removed and e.src == 2) false else d.incomplete))
        .with("due", 1)
        .with("enteredSwap", s.enteredSwap or (s.kind == "Upgrade" and e == swap(2, 0) and s.mode == "Forward")),
      last' = event("effect", index, e, "Applied"),
    }
  }

  action sync: bool = all {
    s.due > 0,
    s' = s.with("due", if (s.due == 1) 2 else 0),
    last' = event(if (s.due == 1) "fileSync" else "directorySync", s.due, none, "Synced"),
  }

  action interrupt(kind: str): bool = {
    val e = nextEffect
    val partial = kind == "partial"
    val incomplete = kind == "incomplete"
    val disk = if (partial) s.disk.with("partial", e.src)
      else if (incomplete) s.disk.with("layout", apply(s.disk.layout, copy)).with("incomplete", true)
      else s.disk
    all {
      s.mode == "Forward" or s.mode == "Recovery",
      if (partial) e.effect == "Remove_Tree" and s.due == 0
      else if (incomplete) e == copy and s.due == 0 else true,
      s' = s.with("disk", disk).with("mode", "Lost").with("origin", initial).with("due", 0)
        .with("undoCrash", s.undoCrash or (s.mode == "Recovery" and s.enteredSwap and s.disk.layout.receipt != 2
          and s.disk.layout.trees[0] == A))
        .with("partialCommit", s.partialCommit or (partial and s.disk.layout.receipt == 2)),
      last' = event(kind, s.due, e, "Lost"),
    }
  }

  action preview(fault: int): bool = {
    val actual = s.disk
    val input = if (fault == 1) actual.with("root", 2)
      else if (fault == 2) actual.with("layout", actual.layout.with("trees", actual.layout.trees.replaceAt(0, X)))
      else if (fault == 3) actual.with("partial", 0)
      else if (fault == 4) actual.with("layout", actual.layout.with("review", 9))
      else if (fault == 5) actual.with("layout", actual.layout.with("trees",
        actual.layout.trees.replaceAt(0, actual.layout.trees[0].with("pin", 99))))
      else actual
    val r = recover(s.kind, s.seq, input)
    val done = input.layout.journal == 0 and fault == 0
    all {
      s.kind != "None", s.mode != "Malformed", s.due == 0,
      s.mode == "Lost" or s.mode == "Done"
        or (s.mode == "Forward" and actual.layout.journal == 0 and actual.layout.receipt == 2),
      s' = if (done) s.with("mode", "Done").with("repeated", s.mode == "Done")
        else if (r.length() > 0) s.with("mode", "Recovery").with("origin", input) else s,
      last' = event("preview", fault, none, if (done)
        (if (actual.layout.receipt == 2) "Committed" else "Unchanged")
        else if (r.length() > 0) "Recovery" else "Recovery_Required").with("observed", input),
    }
  }

  action complete: bool = all {
    s.mode == "Recovery", s.disk.layout.journal == 0, s.due == 0,
    s' = s.with("mode", "Done").with("origin", initial),
    last' = event("complete", 0, none, if (s.disk.layout.receipt == 2) "Committed" else "Unchanged"),
  }

  action step = any {
    {
      nondet kind = Set("First", "Upgrade", "UpgradeSingle", "Rollback", "Uninstall", "UninstallSingle").oneOf()
      nondet seq = Set(0, 1, MAX - 1, MAX).oneOf()
      begin(kind, seq)
    },
    enact, sync, interrupt("crash"), interrupt("partial"), interrupt("incomplete"), complete,
    {
      nondet fault = 0.to(5).oneOf()
      preview(fault)
    },
    all { s.mode == "Malformed", s' = s, last' = last },
  }

  val safe = {
    val l = s.disk.layout
    val old = original(s.kind, s.seq)
    val final = forward(s.kind).foldl(old, apply)
    and {
      l.receipt == old.receipt or l.receipt == 2,
      l.sequence == (if (l.receipt == 2) s.seq + 1 else s.seq),
      l.sequence <= MAX,
      l.review == l.receipt,
      l.trees.indices().forall(i => l.trees.indices().forall(j =>
        i == j or l.trees[i] == empty or l.trees[i] != l.trees[j])),
      l.trees.indices().forall(i => Set(empty, A, B, C).contains(l.trees[i])),
      l.journal == 0 implies (l == old or l == final),
      l.receipt == 2 implies l.trees[0] == final.trees[0] and l.trees[1] == final.trees[1],
      l.receipt != 2 implies Set(0, 1).forall(i => old.trees[i] == empty or l.trees.select(t => t == old.trees[i]).length() == 1),
      s.disk.partial != -1 implies and {
        Set(2, 3, 4).contains(s.disk.partial),
        l.cleanup.contains(s.disk.partial),
        l.trees[s.disk.partial] != empty,
      },
      s.disk.incomplete implies (l.receipt != 2 and l.trees[2] == C and l.trees[0] == old.trees[0] and l.trees[1] == old.trees[1]),
      ((s.mode == "Forward" or s.mode == "Recovery") and l.journal != 0) implies matches.size() == 1,
      last.effect.effect == "Remove_Tree" implies last.effect.src >= 2,
      s.mode == "Lost" and l.journal != 0 implies recover(s.kind, s.seq, s.disk).length() > 0,
      last.op == "preview" and last.status == "Recovery" implies
        (s.origin == last.observed and s.origin.layout == s.disk.layout),
      s.mode == "Recovery" implies s.origin.root == s.disk.root and s.origin.layout.journal == 2,
    }
  }

  val noUndo = not(s.undoCrash and last.status == "Unchanged" and s.disk.layout.journal == 0)
  val noResume = not(s.kind == "Uninstall" and s.partialCommit and last.status == "Committed" and s.disk.layout.journal == 0)
  val noRollback = not(s.kind == "Rollback" and s.repeated and last.status == "Committed")

  action cutDone = enact.then(sync).then(sync)
  action upgraded = init.then(begin("Upgrade", 1)).then(cutDone).then(cutDone).then(cutDone).then(cutDone)
    .expect(s.disk.layout.trees == [C, empty, A, empty, B])
  run undo_run = upgraded.then(interrupt("crash")).then(preview(0)).then(cutDone)
    .then(interrupt("crash")).then(preview(0)).then(cutDone).then(cutDone).then(cutDone).then(cutDone)
    .then(complete).expect(safe and not(noUndo) and s.disk.layout.trees == [A, B, empty, empty, empty])
    .then(preview(0)).expect(last.status == "Unchanged")
  run resume_run = init.then(begin("Uninstall", 1)).then(cutDone).then(cutDone).then(cutDone).then(cutDone)
    .then(cutDone).then(interrupt("partial")).then(preview(0)).then(cutDone)
    .then(cutDone).then(interrupt("partial")).then(preview(0)).then(cutDone).then(cutDone).then(complete)
    .expect(safe and not(noResume) and s.disk.layout.sequence == 2)
  run rollback_run = init.then(begin("Rollback", 0)).then(cutDone).then(cutDone).then(cutDone)
    .then(interrupt("crash")).then(preview(0)).then(cutDone).then(complete)
    .then(preview(0)).expect(safe and not(noRollback) and s.disk.layout.trees == [B, A, empty, empty, empty])
  run rollback_undo_run = init.then(begin("Rollback", 1)).then(cutDone).then(cutDone)
    .then(interrupt("crash")).then(preview(0)).then(cutDone).then(cutDone).then(complete)
    .expect(safe and last.status == "Unchanged" and s.disk.layout.trees == [A, B, empty, empty, empty])
  run single_upgrade_run = init.then(begin("UpgradeSingle", 1)).then(cutDone).then(cutDone).then(cutDone)
    .then(cutDone).then(cutDone).then(cutDone).then(preview(0))
    .expect(safe and last.status == "Committed" and s.disk.layout.trees == [C, A, empty, empty, empty])
  run single_uninstall_run = init.then(begin("UninstallSingle", 1)).then(cutDone).then(cutDone).then(cutDone)
    .then(cutDone).then(cutDone).then(cutDone).then(preview(0))
    .expect(safe and last.status == "Committed" and s.disk.layout.trees == [empty, empty, empty, empty, empty])
  run incomplete_run = init.then(begin("First", 0)).then(cutDone).then(interrupt("incomplete")).then(preview(0))
    .then(cutDone).then(interrupt("partial")).then(preview(0)).then(cutDone).then(cutDone).then(complete)
    .expect(safe and last.status == "Unchanged")
  run before_effect_run = init.then(begin("First", 0)).then(interrupt("crash"))
    .then(preview(0)).expect(safe and last.status == "Unchanged" and s.disk.layout == original("First", 0))
  run before_sync_run = init.then(begin("First", 0)).then(enact).then(interrupt("crash"))
    .then(preview(0)).then(cutDone).then(complete).expect(safe and last.status == "Unchanged")
  run between_syncs_run = init.then(begin("First", 0)).then(enact).then(sync).then(interrupt("crash"))
    .then(preview(0)).then(cutDone).then(complete).expect(safe and last.status == "Unchanged")
  run observation_fences_run = upgraded.then(interrupt("crash"))
    .then(preview(1)).expect(last.status == "Recovery_Required").then(preview(2)).expect(last.status == "Recovery_Required")
    .then(preview(3)).expect(last.status == "Recovery_Required").then(preview(4)).expect(last.status == "Recovery_Required")
    .then(preview(5)).expect(safe and last.status == "Recovery_Required")
  run sequence_limit_run = init.then(begin("First", MAX - 1)).then(cutDone).then(cutDone).then(cutDone)
    .then(cutDone).then(cutDone).then(preview(0)).expect(safe and s.disk.layout.sequence == MAX and last.status == "Committed")
  run sequence_exhausted_run = init.then(begin("Upgrade", MAX)).expect(safe and s.mode == "Malformed")
}
