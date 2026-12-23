// Bounded model of the interactive input of noko tui. Bytes are numbers. The
// alphabet holds ASCII, one CJK scalar, one fullwidth digit, one combining
// mark, one invalid byte, controls and the paste marker bytes. Five receipts
// with attempts 1 to 5 stand for the status view.
module terminal_input {
  type State = {
    focus: str,
    draft: List[int],
    scalar: List[int],
    marker: int,
    pasting: bool,
    stage: List[int],
    poisoned: bool,
    endn: int,
    consumed: int,
    since: int,
    now: int,
    selected: int,
    notice: str,
    refreshes: int,
    status: str,
    failRefresh: bool,
    heldDraft: List[int],
    heldSelected: int,
    heldRefreshes: int,
  }

  type Input = { op: str, data: List[int], times: int, ms: int, width: int, height: int }

  pure val CAPACITY = 256
  pure val BODY = 4096
  pure val DEADLINE = 5000
  pure val COUNT = 5
  pure val PASTE_START: List[int] = List(27, 91, 50, 48, 48, 126)
  pure val PASTE_END: List[int] = List(27, 91, 50, 48, 49, 126)
  // "Attempt " and "   Success   rev 0   0 bytes"
  pure val ROW_HEAD: List[int] = List(65, 116, 116, 101, 109, 112, 116, 32)
  pure val ROW_TAIL: List[int] = List(32, 32, 32, 83, 117, 99, 99, 101, 115, 115, 32, 32, 32,
    114, 101, 118, 32, 48, 32, 32, 32, 48, 32, 98, 121, 116, 101, 115)
  pure val ALPHABET: Set[int] = Set(3, 4, 7, 8, 13, 47, 106, 107, 113, 114, 116, 122, 127,
    129, 140, 148, 149, 188, 204, 231, 239, 255)

  pure def lower(a: int, b: int): int = if (a < b) a else b
  pure def upper(a: int, b: int): int = if (a > b) a else b

  pure def scalarLen(b: int): int =
    if (b < 128) 1 else if (b < 224) 2 else if (b < 240) 3 else 4

  // Lead byte 204 is the only combining mark of the alphabet.
  pure def clusters(data: List[int]): { ok: bool, skip: int, span: int, start: int, at: int } =
    data.foldl({ ok: true, skip: 0, span: 0, start: 0, at: 0 }, (acc, b) =>
      if (acc.skip > 0) { ok: acc.ok, skip: acc.skip - 1, span: acc.span, start: acc.start, at: acc.at + 1 }
      else {
        ok: acc.ok and (if (b == 204) acc.span + 2 <= 32 and acc.at != 0 else true),
        skip: scalarLen(b) - 1,
        span: if (b == 204) acc.span + 2 else scalarLen(b),
        start: if (b == 204) acc.start else acc.at,
        at: acc.at + 1,
      })

  pure def wellFormed(data: List[int]): bool = {
    val walk = data.foldl({ ok: true, need: 0 }, (acc, b) =>
      if (acc.need > 0) { ok: acc.ok and b >= 128 and b <= 191, need: acc.need - 1 }
      else if (b < 128) acc
      else if (b >= 194 and b <= 244) { ok: acc.ok, need: scalarLen(b) - 1 }
      else { ok: false, need: 0 })
    walk.ok and walk.need == 0
  }

  pure def joins(draft: List[int], add: List[int]): bool =
    if (add.length() > CAPACITY - draft.length()) false
    else wellFormed(add) and clusters(draft.concat(add)).ok

  pure def typed(s: State, add: List[int]): State =
    if (add.length() > CAPACITY - s.draft.length()) { ...s, notice: "full" }
    else if (not(joins(s.draft, add))) { ...s, notice: "rejected" }
    else { ...s, draft: s.draft.concat(add), notice: "none" }

  pure def refuse(s: State): State =
    if (s.focus == "browse") s else { ...s, notice: "rejected" }

  pure def broken(s: State): State = { ...s, status: "fail" }

  pure def pendingFrame(s: State): bool = s.pasting or s.marker > 0 or s.scalar.length() > 0

  pure def expired(s: State): bool = pendingFrame(s) and s.now - s.since >= DEADLINE

  // Fullwidth ASCII folds for comparison only. The alphabet reaches the block
  // that starts with bytes 239 188. Its last byte is the ASCII code plus 96.
  pure def foldedQuery(data: List[int]): List[int] =
    data.foldl(List(), (acc, b) =>
      if (acc.length() >= 2 and b >= 129 and b <= 191 and acc[acc.length() - 2] == 239 and acc[acc.length() - 1] == 188)
        acc.slice(0, acc.length() - 2).append(b - 96)
      else acc.append(b))

  pure def holds(row: List[int], query: List[int]): bool =
    if (query.length() > row.length()) false
    else range(0, row.length() - query.length() + 1).foldl(false, (acc, i) =>
      acc or row.slice(i, i + query.length()) == query)

  pure def firstRow(query: List[int]): int =
    range(0, COUNT).foldl(-1, (acc, i) =>
      if (acc >= 0) acc
      else if (holds(ROW_HEAD.append(49 + i).concat(ROW_TAIL), query)) i
      else acc)

  pure def resolve(s: State): State = {
    val hit = firstRow(foldedQuery(s.draft))
    if (hit >= 0) { ...s, focus: "browse", draft: List(), notice: "none", selected: hit }
    else { ...s, notice: "noMatch" }
  }

  pure def browseByte(s: State, b: int): State =
    if (b == 3 or b == 4 or b == 113) { ...s, status: "quit" }
    else if (b == 106) { ...s, selected: lower(s.selected + 1, COUNT - 1), notice: "none" }
    else if (b == 107) { ...s, selected: upper(s.selected - 1, 0), notice: "none" }
    else if (b == 114) {
      val asked = { ...s, refreshes: s.refreshes + 1, notice: "none" }
      if (s.failRefresh) broken(asked) else asked
    }
    else if (b == 47) { ...s, focus: "edit", draft: List(), notice: "none" }
    else s

  pure def editByte(s: State, b: int): State =
    if (b == 3) { ...s, status: "quit" }
    else if (b == 4) { ...s, notice: "eof" }
    else if (b == 7) { ...s, focus: "browse", draft: List(), notice: "none" }
    else if (b == 8 or b == 127) {
      val keep = if (s.draft.length() == 0) 0 else clusters(s.draft).start
      { ...s, draft: s.draft.slice(0, keep), notice: "none" }
    }
    else if (b == 10 or b == 13) {
      if (s.draft.length() == 0) { ...s, notice: "emptyFind" } else resolve(s)
    }
    else if (b < 32) refuse(s)
    else typed(s, List(b))

  pure def markerByte(s: State, b: int): State =
    if (s.marker == 0) {
      val base = if (s.scalar.length() > 0) refuse(s) else s
      { ...base, scalar: List(), marker: 1, since: s.now }
    }
    else if (b != PASTE_START[s.marker]) broken(s)
    else if (s.marker < 5) { ...s, marker: s.marker + 1 }
    else {
      ...s, marker: 0, pasting: true, poisoned: false, stage: List(), endn: 0, consumed: 0,
      heldDraft: s.draft, heldSelected: s.selected, heldRefreshes: s.refreshes,
    }

  pure def stageByte(s: State, b: int): State =
    if (s.poisoned) s
    else if (b < 32 or b == 127 or s.stage.length() == CAPACITY) { ...s, poisoned: true }
    else { ...s, stage: s.stage.append(b) }

  pure def finishPaste(s: State): State = {
    val done = { ...s, pasting: false, endn: 0, stage: List() }
    if (s.focus == "browse") { ...done, notice: "pasteIgnored" }
    else if (not(s.poisoned) and s.stage.length() == 0) done
    else if (s.poisoned or not(joins(s.draft, s.stage))) { ...done, notice: "pasteRejected" }
    else { ...done, draft: s.draft.concat(s.stage), notice: "none" }
  }

  pure def bounded(s: State): State =
    if (s.consumed - s.endn > BODY) broken(s) else s

  pure def pasteByte(s: State, b: int): State = {
    val counted = { ...s, consumed: s.consumed + 1 }
    if (b == PASTE_END[s.endn]) {
      val matched = { ...counted, endn: s.endn + 1 }
      if (matched.endn == 6) finishPaste(matched) else bounded(matched)
    } else {
      val moved = { ...counted, poisoned: s.poisoned or s.endn > 0, endn: if (b == 27) 1 else 0 }
      bounded(if (b == 27) moved else stageByte(moved, b))
    }
  }

  pure def scalarByte(s: State, b: int): State =
    if (b < 128 or b > 191) refuse({ ...s, scalar: List() })
    else {
      val grown = s.scalar.append(b)
      if (grown.length() < scalarLen(grown[0])) { ...s, scalar: grown }
      else if (s.focus == "browse") { ...s, scalar: List() }
      else typed({ ...s, scalar: List() }, grown)
    }

  pure def leadByte(s: State, b: int): State =
    if (b >= 194 and b <= 244) { ...s, scalar: List(b), since: s.now }
    else refuse(s)

  pure def feed(s: State, b: int): State =
    if (s.status != "run") s
    else if (expired(s)) broken(s)
    else if (s.pasting) pasteByte(s, b)
    else if (s.marker > 0 or b == 27) markerByte(s, b)
    else if (s.scalar.length() > 0) scalarByte(s, b)
    else if (b >= 128) leadByte(s, b)
    else if (s.focus == "browse") browseByte(s, b)
    else editByte(s, b)

  pure def feedAll(s: State, data: List[int], times: int): State =
    range(0, times).foldl(s, (acc, _) => data.foldl(acc, (inner, b) => feed(inner, b)))

  pure val START_STATE: State = {
    focus: "browse", draft: List(), scalar: List(), marker: 0, pasting: false, stage: List(),
    poisoned: false, endn: 0, consumed: 0, since: 0, now: 0, selected: 0, notice: "none",
    refreshes: 0, status: "run", failRefresh: false, heldDraft: List(), heldSelected: 0,
    heldRefreshes: 0,
  }

  var st: State
  var inp: Input

  pure def event(op: str): Input = { op: op, data: List(), times: 0, ms: 0, width: 0, height: 0 }

  action init = all {
    st' = START_STATE,
    inp' = event("init"),
  }

  action feedBytes(data: List[int], times: int): bool = all {
    st.status == "run",
    st' = feedAll(st, data, times),
    inp' = { ...event("bytes"), data: data, times: times },
  }

  action press(b: int): bool = feedBytes(List(b), 1)

  action idle(ms: int): bool = {
    val waited = { ...st, now: st.now + ms }
    all {
      st.status == "run",
      st' = if (expired(waited)) broken(waited) else waited,
      inp' = { ...event("idle"), ms: ms },
    }
  }

  action resize(width: int, height: int): bool = all {
    st.status == "run",
    st' = st,
    inp' = { ...event("resize"), width: width, height: height },
  }

  action armRefresh = all {
    st.status == "run",
    st' = { ...st, failRefresh: true },
    inp' = event("armRefresh"),
  }

  action failRead = all {
    st.status == "run",
    st' = broken(st),
    inp' = event("failRead"),
  }

  action failDraw = all {
    st.status == "run",
    st' = broken(st),
    inp' = event("failDraw"),
  }

  action step =
    nondet b = oneOf(ALPHABET)
    nondet ms = oneOf(Set(100, 4900))
    nondet shape = oneOf(Set(1, 2, 3))
    any {
      press(b),
      press(b),
      press(b),
      press(47),
      feedBytes(PASTE_START, 1),
      feedBytes(PASTE_END, 1),
      feedBytes(List(27), 1),
      feedBytes(List(231, 149, 140), 1),
      idle(ms),
      resize(if (shape == 1) 8 else if (shape == 2) 40 else 80, if (shape == 1) 1 else 12),
      armRefresh,
      failRead,
      failDraw,
    }

  val safe = and {
    st.draft.length() <= CAPACITY,
    st.stage.length() <= CAPACITY,
    st.consumed <= BODY + 6,
    st.marker < 6,
    st.scalar.length() < 4,
    st.selected >= 0 and st.selected < COUNT,
    st.focus == "edit" or st.draft.length() == 0,
    clusters(st.draft).ok,
    // A paste dispatches no key and appends nothing before its end.
    st.pasting implies and {
      st.draft == st.heldDraft,
      st.selected == st.heldSelected,
      st.refreshes == st.heldRefreshes,
      st.status != "quit",
    },
  }

  run browse_run = init
    .then(press(106)).then(press(106)).then(press(107)).then(press(114))
    .expect(and { st.selected == 1, st.refreshes == 1, st.status == "run" })
    .then(press(113))
    .expect(st.status == "quit")

  run fullwidthFind_run = init
    .then(press(47)).then(press(239)).then(press(188)).then(press(148))
    .expect(st.selected == 0)
    .then(press(13))
    .expect(and { st.selected == 3, st.focus == "browse", st.draft == List() })

  run pasteInert_run = init
    .then(press(47))
    .then(feedBytes(PASTE_START.concat(List(47, 106, 106, 114, 113)).concat(PASTE_END), 1))
    .expect(and { st.draft == List(47, 106, 106, 114, 113), st.selected == 0, st.refreshes == 0 })
    .then(press(7))
    .then(feedBytes(PASTE_START.concat(List(113)).concat(PASTE_END), 1))
    .expect(and { st.status == "run", st.notice == "pasteIgnored", st.draft == List() })

  run splitFrames_run = init
    .then(press(47))
    .then(press(27)).then(press(91)).then(resize(8, 1)).then(press(50)).then(press(48))
    .then(press(48)).then(press(126))
    .then(press(231)).then(resize(80, 12)).then(press(149)).then(press(140))
    .expect(and { st.pasting, st.draft == List(), st.stage == List(231, 149, 140) })
    .then(press(27)).then(press(91)).then(resize(9, 3)).then(press(50)).then(press(48))
    .then(press(49)).then(press(126))
    .expect(and { not(st.pasting), st.draft == List(231, 149, 140) })
    .then(press(231)).then(resize(7, 3)).then(press(149)).then(press(140))
    .expect(st.draft == List(231, 149, 140, 231, 149, 140))

  run exactFit_run = init
    .then(press(47)).then(feedBytes(List(122), 255)).then(press(122))
    .expect(st.draft.length() == 256)
    .then(press(122))
    .expect(and { st.draft.length() == 256, st.notice == "full" })

  run pasteFit_run = init
    .then(press(47)).then(feedBytes(PASTE_START, 1)).then(feedBytes(List(122), 256))
    .then(feedBytes(PASTE_END, 1))
    .expect(st.draft.length() == 256)
    .then(press(7)).then(press(47)).then(feedBytes(PASTE_START, 1))
    .then(feedBytes(List(122), 257)).then(feedBytes(PASTE_END, 1))
    .expect(and { st.draft == List(), st.notice == "pasteRejected" })

  run poisoned_run = init
    .then(press(47)).then(press(122))
    .then(feedBytes(PASTE_START.concat(List(122, 3, 122)).concat(PASTE_END).append(116), 1))
    .expect(and { st.draft == List(122, 116), st.status == "run" })
    .then(feedBytes(PASTE_START.concat(List(27)).concat(PASTE_END), 1))
    .expect(and { st.draft == List(122, 116), st.notice == "pasteRejected" })
    .then(feedBytes(PASTE_START.concat(PASTE_START).concat(PASTE_END), 1))
    .expect(and { st.draft == List(122, 116), not(st.pasting) })

  run marks_run = init
    .then(press(47)).then(feedBytes(List(204, 129), 1))
    .expect(and { st.draft == List(), st.notice == "rejected" })
    .then(press(122)).then(feedBytes(PASTE_START.concat(List(204, 129)).concat(PASTE_END), 1))
    .expect(st.draft == List(122, 204, 129))
    .then(press(127))
    .expect(st.draft == List())

  run orphanTyped_run = init
    .then(press(47)).then(press(204)).then(press(129))
    .expect(and { st.draft == List(), st.notice == "rejected" })
    .then(press(122)).then(feedBytes(PASTE_START.concat(List(204, 129)).concat(PASTE_END), 1))
    .expect(st.draft == List(122, 204, 129))
    .then(press(127))
    .expect(st.draft == List())
    .then(press(106))
    .expect(st.draft == List(106))

  run orphanPaste_run = init
    .then(press(47)).then(feedBytes(PASTE_START.concat(List(204, 129, 122)).concat(PASTE_END), 1))
    .expect(and { st.draft == List(), st.notice == "pasteRejected", st.status == "run" })
    .then(press(113))
    .expect(and { st.draft == List(113), st.status == "run" })

  run invalid_run = init
    .then(press(47)).then(press(231)).then(press(113))
    .expect(and { st.status == "run", st.draft == List(), st.notice == "rejected" })
    .then(press(255))
    .expect(st.draft == List())

  run refusals_run = init
    .then(press(47)).then(press(13))
    .expect(st.notice == "emptyFind")
    .then(press(4))
    .expect(and { st.notice == "eof", st.status == "run" })
    .then(press(106)).then(press(13))
    .expect(and { st.notice == "noMatch", st.draft == List(106), st.selected == 0 })
    .then(press(7))
    .expect(and { st.focus == "browse", st.draft == List() })
    .then(press(3))
    .expect(st.status == "quit")

  run markerDeadline_run = init
    .then(press(27)).then(idle(4900))
    .expect(st.status == "run")
    .then(idle(100))
    .expect(st.status == "fail")

  run scalarDeadline_run = init
    .then(press(47)).then(press(231)).then(idle(4900)).then(idle(100))
    .expect(st.status == "fail")

  run bodyBound_run = init
    .then(press(47)).then(feedBytes(PASTE_START, 1)).then(feedBytes(List(122), 4096))
    .expect(st.status == "run")
    .then(press(122))
    .expect(st.status == "fail")

  run protocol_run = init
    .then(press(27)).then(press(106))
    .expect(and { st.status == "fail", st.selected == 0 })

  run refreshFailure_run = init
    .then(armRefresh).then(press(114))
    .expect(st.status == "fail")

  run readFailure_run = init.then(press(47)).then(failRead).expect(st.status == "fail")

  run drawFailure_run = init.then(failDraw).expect(st.status == "fail")
}
