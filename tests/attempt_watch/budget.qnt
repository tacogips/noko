// Two branches compete for the sealed root and restart bounds. This model
// checks accounting after selection. Provider effects are outside this model.
module budget {
  type Input = { op: str, branch: int }
  type Ledger = { issues: int, nudges: int, reruns: int, handovers: int, status: str }
  var inp: Input
  var ledger: Ledger

  pure def used(l: Ledger): int = l.issues + l.nudges + l.reruns + l.handovers

  action init = all {
    inp' = { op: "init", branch: 0 },
    ledger' = { issues: 2, nudges: 0, reruns: 0, handovers: 0, status: "applied" },
  }

  action charge(op: str, branch: int): bool = all {
    inp' = { op: op, branch: branch },
    ledger' =
      if ((op == "rerun" or op == "handover") and ledger.reruns + ledger.handovers >= 1)
        { ...ledger, status: "restart_cap" }
      else if (used(ledger) == 4)
        { ...ledger, status: "root_limit" }
      else
        { issues: ledger.issues + (if (op == "issue") 1 else 0),
          nudges: ledger.nudges + (if (op == "nudge") 1 else 0),
          reruns: ledger.reruns + (if (op == "rerun") 1 else 0),
          handovers: ledger.handovers + (if (op == "handover") 1 else 0),
          status: "applied" },
  }

  action step = {
    nondet branch = oneOf(Set(0, 1))
    any {
      charge("issue", branch),
      charge("nudge", branch),
      charge("rerun", branch),
      charge("handover", branch),
    }
  }

  def safe = used(ledger) <= 4 and ledger.reruns + ledger.handovers <= 1

  run last_unit_run = init.then(charge("nudge", 0)).then(charge("nudge", 1))
    .then(charge("handover", 1))
    .expect(ledger.status == "root_limit" and safe)

  run handover_first_run = init.then(charge("handover", 1)).then(charge("rerun", 0))
    .expect(ledger.status == "restart_cap" and safe)

  run rerun_first_run = init.then(charge("rerun", 0)).then(charge("handover", 1))
    .expect(ledger.status == "restart_cap" and safe)
}
