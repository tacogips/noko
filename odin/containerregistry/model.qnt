module model {
  // Container profile registry, default selection and read only resolution.
  // `s` is the observable state after a step and `inp` carries the operation
  // and its inputs, so the replay runner drives production from the trace
  // alone. Target ids: 1 podman, 2 docker, 3 apple-container, 4 podman with an
  // explicit runner, 9 an invalid image. A slot value 0 means absent. Names
  // "a", "b", "c" are registrable, "default" is reserved, "zz" never exists.
  type S = {
    a: int, b: int, c: int, filled: bool,
    kind: str, dname: str, dtarget: int,
    status: str, rt: str, img: int, custom: bool, probes: int
  }
  type Inp = {
    op: str, name: str, target: int, replace: bool, force: bool, named: bool,
    ovp: str, ovr: str, ovi: int, available: bool
  }
  var s: S
  var inp: Inp

  pure def blank(o: str): Inp = {
    op: o, name: "", target: 0, replace: false, force: false, named: false,
    ovp: "", ovr: "", ovi: 0, available: false
  }

  pure def slot(c: S, n: str): int =
    if (n == "a") c.a else if (n == "b") c.b else if (n == "c") c.c else 0

  pure def with_slot(c: S, n: str, v: int): S =
    if (n == "a") { ...c, a: v } else if (n == "b") { ...c, b: v }
    else if (n == "c") { ...c, c: v } else c

  pure def total(c: S): int =
    (if (c.a == 0) 0 else 1) + (if (c.b == 0) 0 else 1) + (if (c.c == 0) 0 else 1)
      + (if (c.filled) 254 else 0)

  pure def clean(c: S, st: str): S =
    { ...c, status: st, rt: "", img: 0, custom: false, probes: 0 }

  // Registration never draws "zz", which stays absent.
  pure def registrable(n: str): bool = n == "a" or n == "b" or n == "c"

  pure def register_status(c: S, n: str, t: int, rep: bool): str =
    if (not(registrable(n))) "invalid_name"
    else if (t == 9) "invalid_image"
    else if (slot(c, n) != 0 and not(rep)) "exists"
    else if (slot(c, n) == 0 and total(c) >= 256) "capacity"
    else "ok"

  action init: bool = all {
    s' = { a: 0, b: 0, c: 0, filled: false, kind: "none", dname: "", dtarget: 0,
           status: "ok", rt: "", img: 0, custom: false, probes: 0 },
    inp' = blank("start")
  }

  action register_profile(n: str, t: int, rep: bool): bool = all {
    s' = if (register_status(s, n, t, rep) == "ok") clean(with_slot(s, n, t), "ok")
         else clean(s, register_status(s, n, t, rep)),
    inp' = { ...blank("register"), name: n, target: t, replace: rep }
  }

  // The write fails before the rename, so the registry is unchanged.
  action commit_failure(n: str, t: int): bool = all {
    register_status(s, n, t, true) == "ok",
    s' = clean(s, "commit_failed"),
    inp' = { ...blank("commit_failure"), name: n, target: t, replace: true }
  }

  pure def removal_status(c: S, n: str, f: bool): str =
    if (slot(c, n) == 0) "unavailable"
    else if (c.kind == "named" and c.dname == n and not(f)) "selected"
    else "ok"

  pure def removed(c: S, n: str): S = {
    val dropped = with_slot(c, n, 0)
    if (c.kind == "named" and c.dname == n) { ...dropped, kind: "none", dname: "" } else dropped
  }

  action remove_profile(n: str, f: bool): bool = all {
    s' = if (removal_status(s, n, f) == "ok") clean(removed(s, n), "ok")
         else clean(s, removal_status(s, n, f)),
    inp' = { ...blank("remove"), name: n, force: f }
  }

  action select_profile(n: str): bool = all {
    s' = if (slot(s, n) == 0) clean(s, "unavailable")
         else clean({ ...s, kind: "named", dname: n, dtarget: 0 }, "ok"),
    inp' = { ...blank("select_profile"), name: n }
  }

  action select_concrete(t: int): bool = all {
    s' = if (t == 9) clean(s, "invalid_image")
         else clean({ ...s, kind: "concrete", dname: "", dtarget: t }, "ok"),
    inp' = { ...blank("select_target"), target: t }
  }

  action clear_selection: bool = all {
    s' = clean({ ...s, kind: "none", dname: "", dtarget: 0 }, "ok"),
    inp' = blank("clear")
  }

  // Raise the registry to two free places.
  action fill_capacity: bool = all {
    not(s.filled), total(s) <= 2,
    s' = clean({ ...s, filled: true }, "ok"),
    inp' = blank("fill")
  }

  action reopen: bool = all {
    s' = clean(s, "ok"),
    inp' = blank("reopen")
  }

  pure def runtime_of(t: int): str =
    if (t == 2) "docker" else if (t == 3) "apple-container" else "podman"

  type Choice = { status: str, rt: str, img: int, custom: bool }
  pure def refuse(st: str): Choice = { status: st, rt: "", img: 0, custom: false }
  pure def of_target(t: int): Choice =
    { status: "ok", rt: runtime_of(t), img: t, custom: t == 4 }

  pure def stored_target(c: S): int =
    if (c.kind == "concrete") c.dtarget else if (c.kind == "named") slot(c, c.dname) else 0

  pure def known_runtime(r: str): bool = r == "podman" or r == "docker" or r == "apple-container"

  pure def implicit(c: S, i: Inp): Choice = {
    val t = stored_target(c)
    val rt = if (i.ovr != "") i.ovr else if (t != 0) runtime_of(t) else ""
    val same = t != 0 and runtime_of(t) == rt
    if (rt == "") refuse(if (i.ovi != 0) "missing_runtime" else "no_default")
    else if (i.ovi == 0 and not(same)) refuse("missing_image")
    else {
      status: "ok", rt: rt, img: if (i.ovi != 0) i.ovi else t,
      custom: same and t == 4
    }
  }

  pure def pick_selection(c: S, i: Inp): Choice =
    if (i.named) {
      if (slot(c, i.name) == 0) refuse("profile_unavailable") else of_target(slot(c, i.name))
    }
    else if (i.ovr != "" and not(known_runtime(i.ovr))) refuse("invalid_runtime")
    else if (i.ovp != "") {
      val t = slot(c, i.ovp)
      if (t == 0) refuse("profile_unavailable")
      else if (i.ovr != "" and i.ovr != runtime_of(t)) refuse("runtime_mismatch")
      else { ...of_target(t), img: if (i.ovi != 0) i.ovi else t }
    }
    else implicit(c, i)

  pure def resolved(c: S, i: Inp): S = {
    val pick = pick_selection(c, i)
    if (pick.status != "ok") clean(c, pick.status)
    else if (pick.rt == "apple-container") clean(c, "apple_not_admitted")
    else if (not(i.available)) { ...clean(c, "image_unavailable"), probes: 1 }
    else { ...c, status: "ok", rt: pick.rt, img: pick.img, custom: pick.custom, probes: 1 }
  }

  pure def request(named: bool, n: str, ovp: str, ovr: str, ovi: int, available: bool): Inp =
    { ...blank("resolve"), named: named, name: n, ovp: ovp, ovr: ovr, ovi: ovi, available: available }

  action resolve_request(named: bool, n: str, ovp: str, ovr: str, ovi: int, available: bool): bool = all {
    s' = resolved(s, request(named, n, ovp, ovr, ovi, available)),
    inp' = request(named, n, ovp, ovr, ovi, available)
  }

  action step = {
    nondet n = oneOf(Set("a", "b", "c", "zz", "default"))
    nondet t = oneOf(Set(1, 2, 3, 4, 9))
    nondet flag = oneOf(Set(true, false))
    nondet named = oneOf(Set(true, false))
    nondet available = oneOf(Set(true, false))
    nondet ovp = oneOf(Set("", "a", "b", "zz"))
    nondet ovr = oneOf(Set("", "podman", "docker", "bogus"))
    nondet ovi = oneOf(Set(0, 5))
    nondet r = oneOf(Set("a", "b", "c", "default"))
    any {
      register_profile(r, t, flag),
      commit_failure(r, t),
      fill_capacity,
      remove_profile(n, flag),
      select_profile(n),
      select_concrete(t),
      clear_selection,
      reopen,
      resolve_request(named, n, ovp, ovr, ovi, available),
    }
  }

  val live_reference = (s.kind == "named") implies (slot(s, s.dname) != 0)
  val bounded = total(s) <= 256
  val probe_only_on_resolve = (inp.op != "resolve") implies (s.probes == 0)
  val safe = and { live_reference, bounded, probe_only_on_resolve }

  run register_run = init
    .then(register_profile("a", 1, false))
    .then(register_profile("a", 2, false))
    .expect(s.status == "exists" and s.a == 1)
    .then(register_profile("a", 2, true))
    .then(register_profile("default", 1, false))
    .expect(s.status == "invalid_name")
    .then(register_profile("b", 9, false))
    .expect(s.status == "invalid_image" and s.a == 2 and s.b == 0 and safe)

  run default_run = init
    .then(select_profile("zz"))
    .expect(s.status == "unavailable")
    .then(register_profile("a", 1, false))
    .then(select_profile("a"))
    .then(register_profile("a", 2, true))
    .expect(s.kind == "named" and s.dname == "a")
    .then(select_concrete(9))
    .expect(s.status == "invalid_image" and s.kind == "named")
    .then(select_concrete(2))
    .then(clear_selection)
    .then(clear_selection)
    .expect(s.kind == "none" and s.a == 2 and safe)

  run remove_run = init
    .then(register_profile("b", 2, false))
    .then(register_profile("a", 1, false))
    .then(select_profile("a"))
    .then(remove_profile("b", false))
    .expect(s.status == "ok" and s.kind == "named")
    .then(remove_profile("a", false))
    .expect(s.status == "selected" and s.a == 1)
    .then(remove_profile("a", true))
    .expect(s.kind == "none" and s.a == 0)
    .then(reopen)
    .then(remove_profile("a", true))
    .expect(s.status == "unavailable")
    .then(register_profile("a", 1, false))
    .expect(s.kind == "none" and safe)

  run unrelated_default_run = init
    .then(select_concrete(2))
    .then(register_profile("a", 1, false))
    .then(remove_profile("a", false))
    .expect(s.kind == "concrete" and s.dtarget == 2 and safe)

  run capacity_run = init
    .then(fill_capacity)
    .then(register_profile("a", 1, false))
    .then(register_profile("b", 2, false))
    .then(register_profile("c", 1, false))
    .expect(s.status == "capacity" and s.c == 0)
    .then(register_profile("a", 2, true))
    .expect(s.status == "ok" and total(s) == 256 and safe)

  run failure_run = init
    .then(register_profile("a", 1, false))
    .then(commit_failure("a", 2))
    .expect(s.status == "commit_failed" and s.a == 1)
    .then(reopen)
    .then(register_profile("a", 2, true))
    .expect(s.a == 2 and safe)

  run resolve_run = init
    .then(resolve_request(false, "", "", "", 0, true))
    .expect(s.status == "no_default" and s.probes == 0)
    .then(resolve_request(false, "", "", "", 5, true))
    .expect(s.status == "missing_runtime")
    .then(register_profile("a", 1, false))
    .then(register_profile("b", 2, false))
    .then(register_profile("c", 3, false))
    .then(select_profile("a"))
    .then(resolve_request(false, "", "", "", 0, true))
    .expect(s.status == "ok" and s.img == 1 and s.probes == 1)
    .then(resolve_request(false, "", "", "", 0, false))
    .expect(s.status == "image_unavailable" and s.probes == 1)
    .then(resolve_request(true, "b", "a", "podman", 5, true))
    .expect(s.status == "ok" and s.rt == "docker" and s.img == 2)
    .then(resolve_request(false, "", "b", "", 0, true))
    .expect(s.rt == "docker")
    .then(resolve_request(false, "", "b", "podman", 0, true))
    .expect(s.status == "runtime_mismatch" and s.probes == 0)
    .then(resolve_request(false, "", "", "docker", 5, true))
    .expect(s.rt == "docker" and s.img == 5)
    .then(resolve_request(false, "", "", "docker", 0, true))
    .expect(s.status == "missing_image")
    .then(resolve_request(false, "", "", "bogus", 0, true))
    .expect(s.status == "invalid_runtime")
    .then(resolve_request(false, "", "zz", "", 0, true))
    .expect(s.status == "profile_unavailable")
    .then(resolve_request(true, "zz", "", "", 0, true))
    .expect(s.status == "profile_unavailable")
    .then(resolve_request(true, "c", "", "", 0, true))
    .expect(s.status == "apple_not_admitted" and s.probes == 0)
    .then(select_concrete(4))
    .then(resolve_request(false, "", "", "", 0, true))
    .expect(s.custom and s.img == 4 and safe)
}
