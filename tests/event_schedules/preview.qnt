module preview {
  type Input = { op: str, id: str, available: bool, flags: List[List[str]] }
  type Result = { code: int, output: str, dispatched: bool, paused: Set[str] }
  var input: Input
  var result: Result
  var prior: Set[str]

  pure val ids = Set("a", "b", "p")
  pure val initial = Set("p")
  pure val blank: List[List[str]] = [[], [], []]
  pure val dry = "--dry-run"
  pure val readOnly = "--read-only"
  pure def previewRequested(flags: List[List[str]]): bool =
    flags.indices().exists(p => flags[p].indices().exists(j => flags[p][j] == dry or flags[p][j] == readOnly))

  pure def answer(i: Input, paused: Set[str]): Result = {
    val output =
      if (i.op == "help") "help"
      else if (i.op == "cancel" and previewRequested(i.flags)) "usage"
      else if (not(i.available)) "root"
      else if (i.op == "list") "list"
      else if (not(ids.contains(i.id))) "missing"
      else "row"
    {
      code: if (output == "usage") 2 else if (output == "root" or output == "missing") 1 else 0,
      output: output,
      dispatched: output != "help" and output != "usage" and output != "root",
      paused: if (i.op == "cancel" and output == "row") paused.union(Set(i.id)) else paused,
    }
  }

  action init = all {
    input' = { op: "init", id: "", available: true, flags: blank },
    prior' = initial,
    result' = { code: 0, output: "init", dispatched: false, paused: initial },
  }

  action invoke(op: str, id: str, available: bool, flags: List[List[str]]): bool = {
    val i = { op: op, id: id, available: available, flags: flags }
    all {
      input' = i,
      prior' = result.paused,
      result' = answer(i, result.paused),
    }
  }

  action step = {
    nondet op = Set("cancel", "list", "inspect", "help").oneOf()
    nondet id = ids.union(Set("missing")).oneOf()
    nondet available = Set(true, false).oneOf()
    nondet flags = Set(blank, [[dry], [], []], [[], [readOnly], []], [[], [], [dry]],
                       [[readOnly], [], [dry, readOnly]]).oneOf()
    invoke(op, if (op == "list" or op == "help") "" else id, available, flags)
  }

  val safe = all {
    result.paused.subseteq(ids),
    prior.subseteq(result.paused),
    (input.op == "cancel" and previewRequested(input.flags)) implies
      (result.code == 2 and not(result.dispatched) and result.paused == prior),
    (input.op == "help") implies (result.code == 0 and not(result.dispatched) and result.paused == prior),
    (result.paused != prior) implies
      (input.op == "cancel" and not(previewRequested(input.flags)) and
       result.code == 0 and result.paused == prior.union(Set(input.id))),
  }

  run dry_run = init.then(invoke("cancel", "a", true, [[], [], [dry]]))
  run read_only_run = init.then(invoke("cancel", "a", true, [[readOnly], [], []]))
  run unavailable_run = init.then(invoke("cancel", "a", false, [[], [dry, readOnly], []]))
    .then(invoke("cancel", "a", false, blank))
  run help_run = init.then(invoke("help", "", false, [[dry], [], [readOnly]]))
  run reads_run = init.then(invoke("list", "", true, [[readOnly], [], [dry]]))
    .then(invoke("inspect", "b", true, [[], [dry, dry], []]))
  run plain_run = init.then(invoke("cancel", "a", true, blank))
    .then(invoke("inspect", "b", true, blank))
  run retry_run = init.then(invoke("cancel", "b", true, blank))
    .then(invoke("cancel", "b", true, blank)).then(invoke("cancel", "p", true, blank))
  run missing_run = init.then(invoke("cancel", "missing", true, [[], [readOnly], []]))
    .then(invoke("cancel", "missing", true, blank))
}
