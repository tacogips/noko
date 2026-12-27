// The single outstanding creation. Catalog writes and post-action reads are
// separate transitions. An uncertain rename can be visible without a commit
// receipt. The native catalog decision supplies the generation and the fences.
module create {
  type Event = { kind: str, name: str, mode: int }
  type Catalog = { revision: int, active: str, members: str -> int }
  type State = {
    catalog: Catalog, visible: Catalog, stamp: int, phase: str, draft: str,
    pin: int, ticket: int, posts: int, shown: int, calls: int, sent: str,
    code: str, receipt: int, marker: int, matched: bool, delivered: bool,
    acted: int, finished: int, markerName: str, markerReceipt: int, success: bool,
  }

  var ev: Event
  var s: State

  pure val initial: Catalog = { revision: 0, active: "default", members: Map("default" -> 0) }

  action init = all {
    ev' = { kind: "init", name: "", mode: 0 },
    s' = { catalog: initial, visible: initial, stamp: 1, phase: "idle", draft: "",
           pin: 0, ticket: 0, posts: 0, shown: 0, calls: 0, sent: "",
           code: "", receipt: 0, marker: 0, matched: false, delivered: false,
           acted: 0, finished: 0, markerName: "", markerReceipt: 0, success: false },
  }

  action record(kind: str, name: str, mode: int, after: State): bool = all {
    ev' = { kind: kind, name: name, mode: mode }, s' = after,
  }

  action edit = all {
    s.phase == "idle",
    record("edit", "", 0, { ...s, phase: "editing", draft: "", pin: s.stamp, success: false }),
  }

  action write(name: str): bool = all {
    s.phase == "editing", s.draft == "",
    record("write", name, 0, { ...s, draft: name }),
  }

  action review = all {
    s.phase == "editing", s.draft != "", not(s.visible.members.keys().contains(s.draft)),
    record("review", "", 0, { ...s, phase: "review" }),
  }

  action shown = all {
    s.phase == "review",
    record("shown", "", 0, { ...s, phase: "shown", shown: s.shown + 1 }),
  }

  action back = all {
    Set("editing", "review", "shown").contains(s.phase),
    record("back", "", 0, { ...s, phase: "idle" }),
  }

  action post(mode: int): bool = {
    val accepted = s.phase == "shown" and mode == 0
    all {
      Set("review", "shown").contains(s.phase),
      record("post", "", mode,
        if (accepted) { ...s, phase: "queued", ticket: s.posts + 1,
                        posts: s.posts + 1, sent: s.draft, code: "", receipt: 0, delivered: false }
        else if (s.phase == "shown") { ...s, phase: "idle" }
        else s),
    }
  }

  // Switch to the current name still increments the catalog revision.
  action external = all {
    s.catalog.revision < 6,
    record("external", "", 0, { ...s, catalog: { ...s.catalog, revision: s.catalog.revision + 1 } }),
  }

  action dispatch(mode: int): bool = {
    val stale = s.pin != s.stamp or s.catalog != s.visible
    val writes = mode != 1 and not(stale)
    val generation = s.catalog.revision + 1
    val code = if (mode == 1) "Busy" else if (stale) "Stale" else if (mode == 2) "Uncertain" else "Done"
    all {
      s.phase == "queued",
      record("dispatch", "", mode, { ...s, phase: "await", code: code, finished: s.ticket,
        calls: s.calls + (if (writes) 1 else 0),
        receipt: if (code == "Done") generation else 0,
        catalog: if (writes) { ...s.catalog, revision: generation,
                               members: s.catalog.members.put(s.sent, generation) }
                 else s.catalog }),
    }
  }

  pure def settle(x: State): State =
    if (x.phase == "await" and x.delivered and
        (not(Set("Done", "Uncertain").contains(x.code)) or (x.marker == x.ticket and x.acted >= x.ticket)))
      { ...x, phase: "idle", ticket: 0, success: x.code == "Done" and x.matched }
    else x

  action read(mode: int): bool = {
    val fresh = mode == 0
    val observed = if (fresh) s.catalog else s.visible
    val changed = observed != s.visible
    val readback = fresh and s.phase == "await" and Set("Done", "Uncertain").contains(s.code)
    val name = if (readback) s.sent else s.markerName
    val receipt = if (readback) s.receipt else s.markerReceipt
    val same = receipt != 0 and observed.revision == receipt and
               observed.members.keys().contains(name) and observed.members.get(name) == receipt
    val cancels = changed and Set("editing", "review", "shown").contains(s.phase)
    record("read", "", mode, settle({ ...s, visible: observed, stamp: s.stamp + (if (changed) 1 else 0),
           marker: if (readback) s.ticket else s.marker, markerName: name, markerReceipt: receipt,
           matched: same, acted: s.finished, phase: if (cancels) "idle" else s.phase,
           success: s.success and not(changed) }))
  }

  action delivery = all {
    s.phase == "await", not(s.delivered),
    record("delivery", "", 0, settle({ ...s, delivered: true })),
  }

  action step = {
    nondet n = oneOf(Set("a", "b"))
    nondet m = oneOf(Set(0, 1, 2))
    any { edit, write(n), review, shown, back, post(m % 2), external, dispatch(m), read(m % 2), delivery }
  }

  val safe = and {
    s.posts <= s.shown,
    s.calls <= s.posts,
    s.catalog.active == "default",
    s.catalog.members.get("default") == 0,
    s.visible.revision <= s.catalog.revision,
    (s.phase == "idle" and s.code == "Uncertain") implies not(s.success),
    s.success implies (s.marker == s.posts and s.matched and s.acted >= s.posts),
    ev.kind == "dispatch" and s.code == "Stale" implies s.receipt == 0,
  }

  run busy_then_read_run = init.then(edit).then(write("a")).then(review).then(shown).then(post(0))
    .then(dispatch(0)).then(delivery).then(read(1)).expect(s.phase == "await" and s.marker == 0)
    .then(read(0)).expect(s.success and s.visible.members.get("a") == 1)

  run uncertain_first_read_run = init.then(edit).then(write("b")).then(review).then(shown).then(post(0))
    .then(dispatch(2)).then(read(0)).expect(s.phase == "await" and s.marker == 1)
    .then(delivery).expect(s.phase == "idle" and not(s.success) and s.visible.members.get("b") == 1)

  run stale_run = init.then(edit).then(write("a")).then(review).then(shown).then(post(0))
    .then(external).then(dispatch(0)).then(delivery).then(read(0))
    .expect(s.code == "Stale" and s.calls == 0 and not(s.visible.members.keys().contains("a")))

  run refused_run = init.then(edit).then(write("a")).then(review).then(post(0)).expect(s.posts == 0)
    .then(shown).then(post(1)).expect(s.phase == "idle" and s.posts == 0)
    .then(edit).then(write("b")).then(review).then(back).expect(s.posts == 0)

  run coalesced_run = init.then(edit).then(write("a")).then(review).then(shown).then(post(0))
    .then(dispatch(0)).then(read(0)).then(external).then(read(0)).then(read(1)).then(delivery)
    .expect(s.marker == 1 and not(s.success) and s.catalog.members.get("a") == 1)
}
