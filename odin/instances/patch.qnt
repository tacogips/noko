// Quint model of one live instance under partial updates
// (docs/migration/noko-instance-console-authority.md). Three environment names,
// where 0 means absent or omitted. odin/instances/patchreplay drives the
// production decisions with only the recorded inputs.
module patch {
  var op: str
  var inExpected: int
  var inEnv: List[int]
  var inLabel: int
  var inSelector: str
  var inSame: bool
  var revNo: int
  var envVals: List[int]
  var labelVal: int
  var selVal: str
  var why: str

  action init: bool = all {
    op' = "init",
    inExpected' = 0,
    inEnv' = [0, 0, 0],
    inLabel' = 0,
    inSelector' = "omitted",
    inSame' = true,
    revNo' = 1,
    envVals' = [0, 0, 0],
    labelVal' = 1,
    selVal' = "auto",
    why' = "none",
  }

  action amendRow(expected: int, vals: List[int], label: int, selector: str, same: bool): bool = {
    val reason =
      if (expected != revNo) "stale"
      else if (not(same) or (selector != "omitted" and selector != selVal)) "rebinding"
      else "none"
    val ok = (reason == "none")
    all {
      op' = "amend",
      inExpected' = expected,
      inEnv' = vals,
      inLabel' = label,
      inSelector' = selector,
      inSame' = same,
      why' = reason,
      revNo' = if (ok) revNo + 1 else revNo,
      envVals' =
        if (ok) [0, 1, 2].foldl(envVals, (acc, i) => if (vals[i] == 0) acc else acc.replaceAt(i, vals[i]))
        else envVals,
      labelVal' = if (ok and label != 0) label else labelVal,
      selVal' = selVal,
    }
  }

  action step: bool = {
    nondet expected = 1.to(4).oneOf()
    nondet first = 0.to(2).oneOf()
    nondet second = 0.to(2).oneOf()
    nondet third = 0.to(2).oneOf()
    nondet label = 0.to(2).oneOf()
    nondet selector = Set("omitted", "auto", "user").oneOf()
    nondet same = Set(true, false).oneOf()
    amendRow(expected, [first, second, third], label, selector, same)
  }

  val safe = all {
    revNo >= 1,
    length(envVals) == 3,
    labelVal > 0,
    selVal == "auto",
  }

  run merge_run = init
    .then(amendRow(1, [1, 2, 0], 0, "omitted", true)).expect(envVals == [1, 2, 0])
    .then(amendRow(2, [0, 1, 2], 0, "auto", true))
    .expect(envVals == [1, 1, 2] and revNo == 3 and safe)

  run label_run = init
    .then(amendRow(1, [0, 0, 0], 2, "omitted", true)).expect(labelVal == 2)
    .then(amendRow(2, [1, 0, 0], 0, "omitted", true))
    .expect(labelVal == 2 and revNo == 3 and safe)

  run rebind_run = init
    .then(amendRow(1, [1, 0, 0], 2, "user", true)).expect(why == "rebinding" and revNo == 1)
    .then(amendRow(1, [1, 0, 0], 2, "omitted", false))
    .expect(why == "rebinding" and envVals == [0, 0, 0] and safe)

  run stale_run = init
    .then(amendRow(2, [1, 0, 0], 2, "omitted", true))
    .expect(why == "stale" and revNo == 1 and labelVal == 1 and safe)
}
