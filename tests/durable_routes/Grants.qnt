// Durable protocol grants: selection, exact grant equality, budget and volatile rights.
//
// The model is stated independently of the Odin code. A grant token stands for the
// complete tuple (route, model, executable digest, workdir and private root). A
// start needs the sealed token of the chosen slot to equal the freshly validated
// token, a remaining budget and one volatile right. A restart clears every right.
module Grants {
  type Row = { anchor: int, target: int }
  type Last = { slot: int, d: int, sealed: str, fresh: str }
  type State = {
    dflt: int,
    rows: List[Row],
    sealed: List[str],
    fresh: List[str],
    budget: int,
    rights: int,
    starts: int,
    probe: int,
    last: Last
  }

  var st: State
  var op: str

  pure val TOKENS = Set(
    "pi-rpc:m1", "pi-rpc:m2", "cursor-acp:m1", "cursor-acp:m2", "kiro-acp:m1", "kiro-acp:m2",
    "opencode-acp:m1", "opencode-acp:m2", "muse-acp:m1", "muse-acp:m2"
  )
  pure val LIMIT = 3

  // The Profile_ID order of the route. A sealed catalog is sorted and has distinct routes.
  pure def rank(t: str): int =
    if (t == "pi-rpc:m1" or t == "pi-rpc:m2") 4
    else if (t == "cursor-acp:m1" or t == "cursor-acp:m2") 5
    else if (t == "kiro-acp:m1" or t == "kiro-acp:m2") 6
    else if (t == "opencode-acp:m1" or t == "opencode-acp:m2") 7
    else 8

  // The last row anchored strictly before d, otherwise the sealed default.
  pure def chosen(dflt: int, rows: List[Row], d: int): int =
    rows.foldl(dflt, (acc, r) => if (r.anchor < d) r.target else acc)

  action boot(a: str, b: str, c: str, dflt: int): bool = all {
    rank(a) < rank(b),
    rank(b) < rank(c),
    st' = {
      dflt: dflt, rows: [], sealed: [a, b, c], fresh: [a, b, c], budget: LIMIT, rights: 0, starts: 0, probe: 0,
      last: { slot: -1, d: 0, sealed: "", fresh: "" }
    },
    op' = "init"
  }

  action init = {
    nondet a = TOKENS.oneOf()
    nondet b = TOKENS.oneOf()
    nondet c = TOKENS.oneOf()
    nondet dflt = 0.to(2).oneOf()
    boot(a, b, c, dflt)
  }

  // A fresh admission of the owner grants one right.
  action admit_right = all {
    st.rights == 0,
    st' = { ...st, rights: 1 },
    op' = "admit"
  }

  action switch_rows(anchor: int, target: int): bool = all {
    st.rows.length() < 4,
    // A request that changes nothing is a refused no-op in production.
    target != chosen(st.dflt, st.rows, 1000),
    if (st.rows.length() == 0) true else anchor >= st.rows.nth(st.rows.length() - 1).anchor,
    st' = { ...st, rows: st.rows.append({ anchor: anchor, target: target }) },
    op' = "switch"
  }

  // A changed grant: executable, model, workdir or root drifted in one slot.
  action drift(slot: int, token: str): bool = all {
    token != st.sealed.nth(slot),
    st' = { ...st, fresh: st.fresh.replaceAt(slot, token) },
    op' = "drift"
  }

  action heal = all {
    st' = { ...st, fresh: st.sealed },
    op' = "heal"
  }

  action start(d: int): bool = {
    val slot = chosen(st.dflt, st.rows, d)
    all {
      st.rights > 0,
      st.budget > 0,
      st.sealed.nth(slot) == st.fresh.nth(slot),
      st' = {
        ...st, budget: st.budget - 1, rights: st.rights - 1, starts: st.starts + 1,
        last: { slot: slot, d: d, sealed: st.sealed.nth(slot), fresh: st.fresh.nth(slot) }
      },
      op' = "start"
    }
  }

  // A start that must be refused. Nothing but the probed revision changes.
  action refuse_start(d: int): bool = {
    val slot = chosen(st.dflt, st.rows, d)
    all {
      not(st.rights > 0 and st.budget > 0 and st.sealed.nth(slot) == st.fresh.nth(slot)),
      st' = { ...st, probe: d },
      op' = "refuse"
    }
  }

  // Crash: every volatile right is gone.
  action restart = all {
    st' = { ...st, rights: 0 },
    op' = "restart"
  }

  action step = {
    nondet slot = 0.to(2).oneOf()
    nondet token = TOKENS.oneOf()
    nondet d = 0.to(6).oneOf()
    nondet target = 0.to(2).oneOf()
    any {
      admit_right,
      switch_rows(d, target),
      drift(slot, token),
      heal,
      start(d),
      restart,
      refuse_start(d)
    }
  }

  val start_is_exact = op != "start" or (
    st.last.slot == chosen(st.dflt, st.rows, st.last.d) and
    st.last.sealed == st.last.fresh and
    st.sealed.nth(st.last.slot) == st.last.sealed
  )
  val budget_conserved = st.starts + st.budget == LIMIT and st.budget >= 0
  val one_right = st.rights >= 0 and st.rights <= 1
  val restart_clears = op != "restart" or st.rights == 0
  val safe = start_is_exact and budget_conserved and one_right and restart_clears

  // Each route starts on its own sealed token and never on a drifted one.
  run pi_run = boot("pi-rpc:m1", "cursor-acp:m1", "kiro-acp:m1", 0).then(admit_right).then(start(1))
    .then(all { assert(st.last.sealed == "pi-rpc:m1" and st.starts == 1), st' = st, op' = "check" })
  run cursor_run = boot("pi-rpc:m1", "cursor-acp:m2", "kiro-acp:m1", 1).then(admit_right).then(start(1))
    .then(all { assert(st.last.sealed == "cursor-acp:m2"), st' = st, op' = "check" })
  run kiro_run = boot("pi-rpc:m1", "cursor-acp:m1", "kiro-acp:m2", 2).then(admit_right).then(start(1))
    .then(all { assert(st.last.sealed == "kiro-acp:m2"), st' = st, op' = "check" })
  run opencode_run = boot("pi-rpc:m1", "kiro-acp:m1", "opencode-acp:m1", 2).then(admit_right).then(start(1))
    .then(all { assert(st.last.sealed == "opencode-acp:m1"), st' = st, op' = "check" })
  run muse_run = boot("pi-rpc:m1", "opencode-acp:m1", "muse-acp:m2", 2).then(admit_right).then(start(1))
    .then(all { assert(st.last.sealed == "muse-acp:m2"), st' = st, op' = "check" })

  // A switch anchored at the Dispatch revision is excluded; an earlier one applies.
  run equal_anchor_run = boot("pi-rpc:m1", "cursor-acp:m1", "kiro-acp:m1", 0).then(switch_rows(3, 1))
    .then(admit_right).then(start(3))
    .then(all { assert(st.last.slot == 0), st' = st, op' = "check" })
  run earlier_anchor_run = boot("pi-rpc:m1", "cursor-acp:m1", "kiro-acp:m1", 0).then(switch_rows(3, 1))
    .then(admit_right).then(start(4))
    .then(all { assert(st.last.slot == 1 and st.last.sealed == "cursor-acp:m1"), st' = st, op' = "check" })

  // Changed grant, exhausted budget, missing right and restart each refuse a start.
  run drift_run = boot("pi-rpc:m1", "cursor-acp:m1", "kiro-acp:m1", 0).then(drift(0, "pi-rpc:m2"))
    .then(admit_right).then(refuse_start(1))
  run drift_unused_run = boot("pi-rpc:m1", "cursor-acp:m1", "kiro-acp:m1", 0).then(drift(2, "muse-acp:m1"))
    .then(admit_right).then(start(1))
  run no_right_run = boot("pi-rpc:m1", "cursor-acp:m1", "kiro-acp:m1", 0).then(refuse_start(1))
  run restart_run = boot("pi-rpc:m1", "cursor-acp:m1", "kiro-acp:m1", 0).then(admit_right).then(restart)
    .then(refuse_start(1))
  run reopen_run = boot("pi-rpc:m1", "cursor-acp:m1", "kiro-acp:m1", 0).then(admit_right).then(start(1))
    .then(restart).then(admit_right).then(start(2))
    .then(all { assert(st.starts == 2 and st.budget == 1), st' = st, op' = "check" })
  run exhausted_run = boot("pi-rpc:m1", "cursor-acp:m1", "kiro-acp:m1", 0)
    .then(admit_right).then(start(1)).then(admit_right).then(start(1)).then(admit_right).then(start(1))
    .then(admit_right).then(refuse_start(1))
}
