// Quint model of odin/cliargs (design.md sections 4 and 6).
//
// One real argv string is pushed per step from a fixed alphabet. After every
// step the model records the expected result of parsing the whole argv so far.
// The expected observables come from `obsOf`, a pure fold written from
// section 4 over a static classification table (no string operations).
// `safe` is written from section 5 by counting over `argv` and calls nothing
// from the fold except the alphabet tables.
//
// Out of model scope: MAX_ARGS (a 60-step trace cannot reach it), Invalid_Spec
// (the spec is fixed and has 3 options), and Code names are the Odin enum names.
module cliargs {
  // ---------------------------------------------------------------------
  // Static alphabet tables
  // ---------------------------------------------------------------------

  // kind: "pos" | "term" | "long" | "att" | "short"
  // n: option name, v: attached value (att) or the argument itself (pos)
  type Tok = { kind: str, n: str, v: str }

  val TABLE: str -> Tok = Map(
    "--remote" -> { kind: "long", n: "remote", v: "" },
    "--remote=prod" -> { kind: "att", n: "remote", v: "prod" },
    "--remote=" -> { kind: "att", n: "remote", v: "" },
    "--remote=*" -> { kind: "att", n: "remote", v: "*" },
    "--remote=../x" -> { kind: "att", n: "remote", v: "../x" },
    "--all-remotes" -> { kind: "long", n: "all-remotes", v: "" },
    "--all-remotes=true" -> { kind: "att", n: "all-remotes", v: "true" },
    "--help" -> { kind: "long", n: "help", v: "" },
    "-h" -> { kind: "short", n: "h", v: "" },
    "--help=1" -> { kind: "att", n: "help", v: "1" },
    "--" -> { kind: "term", n: "", v: "" },
    "--output" -> { kind: "long", n: "output", v: "" },
    "--output=json" -> { kind: "att", n: "output", v: "json" },
    "--var" -> { kind: "long", n: "var", v: "" },
    "--var=-k" -> { kind: "att", n: "var", v: "-k" },
    "-v" -> { kind: "short", n: "v", v: "" },
    "-vv" -> { kind: "short", n: "vv", v: "" },
    "--bogus" -> { kind: "long", n: "bogus", v: "" },
    "--=x" -> { kind: "att", n: "", v: "x" },
    "-" -> { kind: "pos", n: "", v: "-" },
    "prod" -> { kind: "pos", n: "", v: "prod" },
    "*" -> { kind: "pos", n: "", v: "*" },
    "file" -> { kind: "pos", n: "", v: "file" }
  )

  val ALPHABET: Set[str] = TABLE.keys()

  // Remote name check for every name the alphabet can produce.
  val NAME_CODE: str -> str = Map(
    "prod" -> "None",
    "file" -> "None",
    "" -> "Remote_Name_Empty",
    "*" -> "Remote_Name_Wildcard",
    "../x" -> "Remote_Name_Unsafe",
    "-" -> "Remote_Name_Unsafe"
  )

  // Fixed command: output (Value, single), var (Value, multi), verbose/-v (Flag, multi).
  val MAX_POS = 2
  val BUF = 8
  val UNK = 100
  val MULTI: int -> bool = Map(0 -> false, 1 -> true, 2 -> true)
  val IS_VALUE: int -> bool = Map(0 -> true, 1 -> true, 2 -> false)

  // ---------------------------------------------------------------------
  // Fold (section 4.4)
  // ---------------------------------------------------------------------

  type Item = { kind: str, opt: int, value: str, argIndex: int }

  type St = {
    named: bool, remote: str, every: bool, help: bool, seen: Set[int], npos: int,
    items: List[Item], done: bool, rest: List[str], skip: int,
    err: bool, code: str, at: int, opt: int
  }

  val ST0: St = {
    named: false, remote: "", every: false, help: false, seen: Set(), npos: 0,
    items: List(), done: false, rest: List(), skip: 0,
    err: false, code: "None", at: 0, opt: 0
  }

  pure def errSt(st: St, code: str, at: int, opt: int): St =
    { ...st, err: true, code: code, at: at, opt: opt }

  // 4.3 resolution; -4 help, -2 remote, -3 all-remotes, 0..2 spec index, UNK unresolved.
  pure def resolve(t: Tok): int =
    if (t.kind == "short") {
      if (t.n == "h") -4 else if (t.n == "v") 2 else UNK
    } else {
      if (t.n == "help") -4
      else if (t.n == "remote") -2
      else if (t.n == "all-remotes") -3
      else if (t.n == "output") 0
      else if (t.n == "var") 1
      else if (t.n == "verbose") 2
      else UNK
    }

  type Take = { ok: bool, value: str, width: int, code: str, at: int }

  pure def take(t: Tok, i: int, argv: List[str]): Take =
    if (t.kind == "att") {
      { ok: true, value: t.v, width: 1, code: "None", at: i }
    } else if (i + 1 >= argv.length()) {
      { ok: false, value: "", width: 0, code: "Missing_Value", at: i }
    } else if (TABLE.get(argv[i + 1]).kind != "pos") {
      { ok: false, value: "", width: 0, code: "Flag_Like_Value", at: i + 1 }
    } else {
      { ok: true, value: TABLE.get(argv[i + 1]).v, width: 2, code: "None", at: i }
    }

  pure def addItem(st: St, it: Item, i: int, opt: int): St =
    if (st.items.length() >= BUF) errSt(st, "Too_Many_Items", i, opt)
    else { ...st, items: st.items.append(it) }

  pure def stepAt(st: St, i: int, argv: List[str], caps: int): St = {
    val hasNamed = caps == 1 or caps == 3
    val hasAll = caps == 2 or caps == 3
    if (st.err or st.done) st
    else if (st.skip > 0) { ...st, skip: st.skip - 1 }
    else {
      val t = TABLE.get(argv[i])
      val attached = t.kind == "att"
      if (t.kind == "term") {
        { ...st, done: true, rest: argv.slice(i + 1, argv.length()) }
      } else if (t.kind == "pos") {
        if (st.npos >= MAX_POS) errSt(st, "Unexpected_Positional", i, -1)
        else if (st.items.length() >= BUF) errSt(st, "Too_Many_Items", i, -1)
        else {
          { ...st, npos: st.npos + 1,
            items: st.items.append({ kind: "Positional", opt: -1, value: t.v, argIndex: i }) }
        }
      } else {
        val r = resolve(t)
        if (r == UNK) errSt(st, "Unknown_Option", i, -1)
        else if (r == -4) {
          if (attached) errSt(st, "Unexpected_Value", i, -4) else { ...st, help: true }
        } else if (r == -3) {
          if (attached) errSt(st, "Unexpected_Value", i, -3)
          else if (not(hasAll)) errSt(st, "Remote_Unsupported", i, -3)
          else if (st.every) errSt(st, "Duplicate_All_Remotes", i, -3)
          else if (st.named) errSt(st, "Remote_Conflict", i, -3)
          else { ...st, every: true }
        } else if (r == -2) {
          if (not(hasNamed)) errSt(st, "Remote_Unsupported", i, -2)
          else if (st.named) errSt(st, "Duplicate_Remote", i, -2)
          else if (st.every) errSt(st, "Remote_Conflict", i, -2)
          else {
            val tk = take(t, i, argv)
            if (not(tk.ok)) errSt(st, tk.code, tk.at, -2)
            else {
              val nc = NAME_CODE.get(tk.value)
              if (nc != "None") errSt(st, nc, i + tk.width - 1, -2)
              else { ...st, named: true, remote: tk.value, skip: tk.width - 1 }
            }
          }
        } else if (not(IS_VALUE.get(r))) {
          if (attached) errSt(st, "Unexpected_Value", i, r)
          else if (st.seen.contains(r) and not(MULTI.get(r))) errSt(st, "Duplicate_Option", i, r)
          else {
            val p = addItem(st, { kind: "Flag", opt: r, value: "", argIndex: i }, i, r)
            if (p.err) p else { ...p, seen: p.seen.union(Set(r)) }
          }
        } else {
          if (st.seen.contains(r) and not(MULTI.get(r))) errSt(st, "Duplicate_Option", i, r)
          else {
            val tk = take(t, i, argv)
            if (not(tk.ok)) errSt(st, tk.code, tk.at, r)
            else {
              val p = addItem(st, { kind: "Value", opt: r, value: tk.value, argIndex: i }, i, r)
              if (p.err) p else { ...p, seen: p.seen.union(Set(r)), skip: tk.width - 1 }
            }
          }
        }
      }
    }
  }

  type Obs = {
    outcome: str, target: str, remote: str, code: str, argIndex: int, option: int,
    items: List[Item], hasTerminator: bool, rest: List[str]
  }

  pure def obsOf(argv: List[str], caps: int): Obs = {
    val fin = range(0, argv.length()).foldl(ST0, (acc, i) => stepAt(acc, i, argv, caps))
    if (fin.err) {
      { outcome: "reject", target: "none", remote: "", code: fin.code, argIndex: fin.at,
        option: fin.opt, items: List(), hasTerminator: false, rest: List() }
    } else if (fin.help) {
      { outcome: "help", target: "none", remote: "", code: "None", argIndex: 0,
        option: 0, items: List(), hasTerminator: false, rest: List() }
    } else {
      { outcome: "dispatch",
        target: if (fin.named) "named" else if (fin.every) "all" else "local",
        remote: fin.remote, code: "None", argIndex: 0, option: 0,
        items: fin.items, hasTerminator: fin.done, rest: fin.rest }
    }
  }

  // ---------------------------------------------------------------------
  // State
  // ---------------------------------------------------------------------

  var op: str
  var arg: str
  var caps: int
  var argv: List[str]
  var outcome: str
  var target: str
  var remote: str
  var code: str
  var argIndex: int
  var option: int
  var items: List[Item]
  var hasTerminator: bool
  var rest: List[str]

  action commit(o: str, a: str, c: int, av: List[str]): bool = {
    val r = obsOf(av, c)
    all {
      op' = o,
      arg' = a,
      caps' = c,
      argv' = av,
      outcome' = r.outcome,
      target' = r.target,
      remote' = r.remote,
      code' = r.code,
      argIndex' = r.argIndex,
      option' = r.option,
      items' = r.items,
      hasTerminator' = r.hasTerminator,
      rest' = r.rest,
    }
  }

  action initWith(c: int): bool = commit("init", "", c, List())
  action resetWith(c: int): bool = commit("reset", "", c, List())
  action pushArg(a: str): bool = commit("push", a, caps, argv.append(a))

  action init = {
    nondet c = 0.to(3).oneOf()
    initWith(c)
  }

  action step = {
    nondet c = 0.to(3).oneOf()
    nondet a = ALPHABET.oneOf()
    any {
      resetWith(c),
      pushArg(a),
    }
  }

  // ---------------------------------------------------------------------
  // Invariant (section 5), by counting over argv
  // ---------------------------------------------------------------------

  val REMOTE_SPELLED: Set[str] =
    Set("--remote", "--remote=prod", "--remote=", "--remote=*", "--remote=../x")
  val ALL_SPELLED: Set[str] = Set("--all-remotes", "--all-remotes=true")
  val SAFE_NAMES: Set[str] = Set("prod", "file")

  pure def spelled(a: str): bool = REMOTE_SPELLED.contains(a) or ALL_SPELLED.contains(a)

  pure def firstTerm(av: List[str]): int = {
    val hits = av.indices().filter(j => av[j] == "--")
    hits.fold(av.length(), (m, j) => if (j < m) j else m)
  }

  val safe = {
    val n = argv.length()
    val t = firstTerm(argv)
    val spelledBefore = argv.indices().filter(j => j < t and spelled(argv[j]))
    val hasNamedCap = caps == 1 or caps == 3
    val hasAllCap = caps == 2 or caps == 3
    val allOk = hasAllCap and spelledBefore.size() == 1 and
      spelledBefore.forall(j => argv[j] == "--all-remotes")
    val namedOk = hasNamedCap and spelledBefore.size() == 1 and
      spelledBefore.forall(j =>
        (argv[j] == "--remote=prod" and remote == "prod") or
        (argv[j] == "--remote" and j + 1 < t and argv[j + 1] == remote))
    val rangeOk = argIndex >= 0 and argIndex < n and
      ((option >= -4 and option <= -1) or (option >= 0 and option <= 2))
    and {
      // T1 shape
      (outcome == "dispatch") == (target != "none"),
      (outcome == "reject") == (code != "None"),
      (outcome == "dispatch") or (remote == "" and items.length() == 0 and rest.length() == 0 and not(hasTerminator)),
      (target == "named") == (remote != ""),
      (target != "named") or SAFE_NAMES.contains(remote),
      // T2 terminator
      (outcome != "dispatch") or (hasTerminator == (t < n)),
      (outcome != "dispatch") or (rest == argv.slice(if (t < n) t + 1 else n, n)),
      (outcome != "dispatch") or items.indices().forall(k => items[k].argIndex < t),
      // T4 local is exact
      (target != "local") or (spelledBefore.size() == 0),
      // T5 all is exact
      (target != "all") or allOk,
      // T6 named is exact
      (target != "named") or namedOk,
      // T9 diagnostic range
      (outcome != "reject") or rangeOk,
      // item bound and ordering (T10)
      items.length() <= BUF,
      items.indices().forall(k => k == 0 or items[k - 1].argIndex < items[k].argIndex),
    }
  }

  // ---------------------------------------------------------------------
  // Named cases
  // ---------------------------------------------------------------------

  run local_run =
    initWith(3).then(pushArg("--output=json")).then(pushArg("file"))
      .expect(outcome == "dispatch" and target == "local" and remote == "" and
        items.length() == 2 and not(hasTerminator) and rest.length() == 0 and
        items[0].kind == "Value" and items[0].value == "json" and items[0].argIndex == 0 and
        items[1].kind == "Positional" and items[1].value == "file" and items[1].argIndex == 1)

  run named_attached_run =
    initWith(3).then(pushArg("--remote=prod"))
      .expect(outcome == "dispatch" and target == "named" and remote == "prod")

  run named_separate_run =
    initWith(3).then(pushArg("--remote")).then(pushArg("prod"))
      .expect(outcome == "dispatch" and target == "named" and remote == "prod" and
        items.length() == 0)

  run all_run =
    initWith(3).then(pushArg("--all-remotes"))
      .expect(outcome == "dispatch" and target == "all" and remote == "")

  run duplicate_remote_run =
    initWith(3).then(pushArg("--remote=prod")).then(pushArg("--remote=prod"))
      .expect(outcome == "reject" and code == "Duplicate_Remote" and argIndex == 1 and option == -2)
      .then(resetWith(3)).then(pushArg("--remote")).then(pushArg("prod")).then(pushArg("--remote"))
      .expect(outcome == "reject" and code == "Duplicate_Remote" and argIndex == 2 and option == -2)

  run duplicate_all_run =
    initWith(3).then(pushArg("--all-remotes")).then(pushArg("--all-remotes"))
      .expect(outcome == "reject" and code == "Duplicate_All_Remotes" and argIndex == 1 and option == -3)

  run conflict_run =
    initWith(3).then(pushArg("--remote=prod")).then(pushArg("--all-remotes"))
      .expect(outcome == "reject" and code == "Remote_Conflict" and argIndex == 1 and option == -3)
      .then(resetWith(3)).then(pushArg("--all-remotes")).then(pushArg("--remote=prod"))
      .expect(outcome == "reject" and code == "Remote_Conflict" and argIndex == 1 and option == -2)

  run missing_value_run =
    initWith(3).then(pushArg("--remote"))
      .expect(outcome == "reject" and code == "Missing_Value" and argIndex == 0 and option == -2)
      .then(resetWith(3)).then(pushArg("--output"))
      .expect(outcome == "reject" and code == "Missing_Value" and argIndex == 0 and option == 0)

  run flag_like_value_run =
    initWith(3).then(pushArg("--remote")).then(pushArg("--"))
      .expect(outcome == "reject" and code == "Flag_Like_Value" and argIndex == 1 and option == -2)
      .then(resetWith(3)).then(pushArg("--remote")).then(pushArg("--all-remotes"))
      .expect(outcome == "reject" and code == "Flag_Like_Value" and argIndex == 1 and option == -2)
      .then(resetWith(3)).then(pushArg("--output")).then(pushArg("--remote=prod"))
      .expect(outcome == "reject" and code == "Flag_Like_Value" and argIndex == 1 and option == 0)

  run bad_name_run =
    initWith(3).then(pushArg("--remote="))
      .expect(outcome == "reject" and code == "Remote_Name_Empty" and argIndex == 0 and option == -2)
      .then(resetWith(3)).then(pushArg("--remote=*"))
      .expect(outcome == "reject" and code == "Remote_Name_Wildcard" and argIndex == 0)
      .then(resetWith(3)).then(pushArg("--remote")).then(pushArg("*"))
      .expect(outcome == "reject" and code == "Remote_Name_Wildcard" and argIndex == 1)
      .then(resetWith(3)).then(pushArg("--remote=../x"))
      .expect(outcome == "reject" and code == "Remote_Name_Unsafe" and argIndex == 0)
      .then(resetWith(3)).then(pushArg("--remote")).then(pushArg("-"))
      .expect(outcome == "reject" and code == "Remote_Name_Unsafe" and argIndex == 1)

  run unsupported_run =
    initWith(0).then(pushArg("--remote=prod"))
      .expect(outcome == "reject" and code == "Remote_Unsupported" and argIndex == 0 and option == -2)
      .then(resetWith(0)).then(pushArg("--all-remotes"))
      .expect(outcome == "reject" and code == "Remote_Unsupported" and argIndex == 0 and option == -3)
      .then(resetWith(2)).then(pushArg("--remote=prod"))
      .expect(outcome == "reject" and code == "Remote_Unsupported" and option == -2)
      .then(resetWith(1)).then(pushArg("--all-remotes"))
      .expect(outcome == "reject" and code == "Remote_Unsupported" and option == -3)

  run terminator_run =
    initWith(3).then(pushArg("--")).then(pushArg("--remote=*")).then(pushArg("--all-remotes"))
      .expect(outcome == "dispatch" and target == "local" and hasTerminator and
        rest == List("--remote=*", "--all-remotes") and items.length() == 0)
      .then(resetWith(3)).then(pushArg("--remote=prod")).then(pushArg("--")).then(pushArg("--all-remotes"))
      .expect(outcome == "dispatch" and target == "named" and remote == "prod" and hasTerminator and
        rest == List("--all-remotes"))

  run help_run =
    initWith(3).then(pushArg("--help"))
      .expect(outcome == "help" and target == "none" and code == "None")
      .then(resetWith(3)).then(pushArg("-h"))
      .expect(outcome == "help" and target == "none")
      .then(resetWith(3)).then(pushArg("--")).then(pushArg("--help"))
      .expect(outcome == "dispatch" and target == "local" and rest == List("--help"))

  run help_after_error_run =
    initWith(3).then(pushArg("--bogus")).then(pushArg("--help"))
      .expect(outcome == "reject" and code == "Unknown_Option" and argIndex == 0)
      .then(resetWith(3)).then(pushArg("--help")).then(pushArg("--bogus"))
      .expect(outcome == "reject" and code == "Unknown_Option" and argIndex == 1)

  run unknown_run =
    initWith(3).then(pushArg("--bogus"))
      .expect(outcome == "reject" and code == "Unknown_Option" and argIndex == 0 and option == -1)
      .then(resetWith(3)).then(pushArg("-vv"))
      .expect(outcome == "reject" and code == "Unknown_Option" and argIndex == 0)
      .then(resetWith(3)).then(pushArg("--=x"))
      .expect(outcome == "reject" and code == "Unknown_Option" and argIndex == 0)

  run too_many_items_run =
    initWith(3)
      .then(pushArg("-v")).then(pushArg("-v")).then(pushArg("-v")).then(pushArg("-v"))
      .then(pushArg("-v")).then(pushArg("-v")).then(pushArg("-v")).then(pushArg("-v"))
      .expect(outcome == "dispatch" and items.length() == 8)
      .then(pushArg("-v"))
      .expect(outcome == "reject" and code == "Too_Many_Items" and argIndex == 8 and option == 2)
}
